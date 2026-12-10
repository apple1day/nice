package main

import (
	"bytes"
	"context"
	"errors"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// A context's Done is evaluated when the scheduler enters its select. This
// barrier observes admission attempts without sleeps or throughput assumptions.
type cleanupObservedContext struct {
	context.Context
	observeAt int32
	calls     atomic.Int32
	observed  chan struct{}
	once      sync.Once
}

func (c *cleanupObservedContext) Done() <-chan struct{} {
	if c.calls.Add(1) >= c.observeAt {
		c.once.Do(func() { close(c.observed) })
	}
	return c.Context.Done()
}

func observeCleanupAdmission(ctx context.Context, at int32) (context.Context, <-chan struct{}) {
	observed := &cleanupObservedContext{Context: ctx, observeAt: at, observed: make(chan struct{})}
	return observed, observed.observed
}

func cleanupBarrier() (<-chan struct{}, func()) {
	channel := make(chan struct{})
	var once sync.Once
	return channel, func() { once.Do(func() { close(channel) }) }
}

func awaitCleanup[T any](t *testing.T, channel <-chan T) T {
	t.Helper()
	select {
	case value := <-channel:
		return value
	case <-time.After(10 * time.Second):
		t.Fatal("cleanup operation did not reach its synchronization point")
		var zero T
		return zero
	}
}

func cleanupAsync[T any](t *testing.T, work func() T) <-chan T {
	t.Helper()
	result := make(chan T, 1)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		result <- work()
	}()
	// Test bodies defer cancellation and release of their barriers, so even a
	// failed assertion joins its workers before the global scheduler is restored.
	t.Cleanup(func() { awaitCleanup(t, finished) })
	return result
}

func useCleanupScheduler(t *testing.T, limit int) *videoCleanupScheduler {
	t.Helper()
	previous := videoCleanup
	current := newVideoCleanupScheduler(limit)
	videoCleanup = current
	t.Cleanup(func() { videoCleanup = previous })
	return current
}

func assertCleanupSchedulerEmpty(t *testing.T, scheduler *videoCleanupScheduler) {
	t.Helper()
	scheduler.mu.Lock()
	paths := len(scheduler.paths)
	scheduler.mu.Unlock()
	if paths != 0 || len(scheduler.slots) != 0 {
		t.Fatalf("cleanup admission leaked: %d paths, %d slots", paths, len(scheduler.slots))
	}
}

func TestVideoCleanupConcurrencyConfiguration(t *testing.T) {
	for _, test := range []struct {
		value string
		want  int
		bad   bool
	}{
		{"", 2, false}, {" \t", 2, false}, {"1", 1, false}, {" 2 ", 2, false},
		{"3", 3, false}, {"4", 4, false}, {"0", 2, true}, {"-1", 2, true},
		{"5", 2, true}, {"1.5", 2, true}, {"many", 2, true},
		{"99999999999999999999999999", 2, true},
	} {
		t.Run(test.value, func(t *testing.T) {
			limit, err := parseVideoCleanupConcurrency(test.value)
			if limit != test.want || (err != nil) != test.bad {
				t.Fatalf("parse(%q) = %d, %v; want %d, bad=%v", test.value, limit, err, test.want, test.bad)
			}
		})
	}
}

func TestCanceledVideoCleanupAdmissionPreservesFile(t *testing.T) {
	for _, waitFor := range []string{"pathname", "io-slot"} {
		t.Run(waitFor, func(t *testing.T) {
			root := videoTestRoot(t)
			scheduler := useCleanupScheduler(t, 1)
			version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
			var release func()
			var err error
			observeAt := int32(1)
			if waitFor == "pathname" {
				release, err = scheduler.acquirePath(context.Background(), root, "movie.mp4")
			} else {
				release, err = scheduler.acquireIO(context.Background())
				observeAt = 2 // pathname admitted, then waiting for an I/O slot
			}
			if err != nil {
				t.Fatal(err)
			}
			var releaseOnce sync.Once
			unblock := func() { releaseOnce.Do(release) }
			defer unblock()
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			watched, attempted := observeCleanupAdmission(ctx, observeAt)
			result := cleanupAsync(t, func() error {
				return removeVersionedVideoWithHooks(watched, root, "movie.mp4", version, videoDeleteHooks{})
			})
			awaitCleanup(t, attempted)
			cancel()
			if err := awaitCleanup(t, result); !errors.Is(err, context.Canceled) {
				t.Fatal("queued cleanup did not honor cancellation", err)
			}
			assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
			if current := videoTestVersion(t, root, "movie.mp4"); current != version {
				t.Fatal("waiting or cancellation changed the video generation")
			}
			assertNoVideoRecoveryDirectory(t, root)
			unblock()
			assertCleanupSchedulerEmpty(t, scheduler)
		})
	}
}

func TestVideoCleanupSameNameWaiterDoesNotConsumeIOSlot(t *testing.T) {
	root := videoTestRoot(t)
	scheduler := useCleanupScheduler(t, 2)
	versionA := writeVideoTestFile(t, root, "a.mp4", "a-video")
	versionB := writeVideoTestFile(t, root, "b.mp4", "b-video")
	versionC := writeVideoTestFile(t, root, "c.mp4", "c-video")
	continueA, releaseA := cleanupBarrier()
	continueB, releaseB := cleanupBarrier()
	defer releaseA()
	defer releaseB()
	stagedA, signalA := cleanupBarrier()
	stagedB, signalB := cleanupBarrier()
	first := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(context.Background(), root, "a.mp4", versionA,
			videoDeleteHooks{afterStage: func() { signalA(); <-continueA }})
	})
	awaitCleanup(t, stagedA)
	duplicateCtx, cancelDuplicate := context.WithCancel(context.Background())
	defer cancelDuplicate()
	duplicateCtx, duplicateWaiting := observeCleanupAdmission(duplicateCtx, 1)
	duplicate := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(duplicateCtx, root, "a.mp4", versionA, videoDeleteHooks{})
	})
	awaitCleanup(t, duplicateWaiting)
	second := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(context.Background(), root, "b.mp4", versionB,
			videoDeleteHooks{afterStage: func() { signalB(); <-continueB }})
	})
	// Both different videos reach staging while the first operation and its
	// same-name duplicate are still pending.
	awaitCleanup(t, stagedB)
	if len(scheduler.slots) != 2 {
		t.Fatal("different videos did not occupy the configured two slots")
	}
	thirdCtx, cancelThird := context.WithCancel(context.Background())
	defer cancelThird()
	thirdCtx, thirdWaiting := observeCleanupAdmission(thirdCtx, 2)
	third := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(thirdCtx, root, "c.mp4", versionC, videoDeleteHooks{})
	})
	awaitCleanup(t, thirdWaiting)
	assertVideoContent(t, filepath.Join(root, "c.mp4"), "c-video")
	cancelThird()
	if err := awaitCleanup(t, third); !errors.Is(err, context.Canceled) {
		t.Fatal("cleanup exceeded the I/O limit or lost cancellation", err)
	}
	cancelDuplicate()
	if err := awaitCleanup(t, duplicate); !errors.Is(err, context.Canceled) {
		t.Fatal("duplicate cleanup escaped its pathname wait", err)
	}
	releaseA()
	releaseB()
	if err := awaitCleanup(t, first); err != nil {
		t.Fatal(err)
	}
	if err := awaitCleanup(t, second); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"a.mp4", "b.mp4"} {
		if _, err := os.Lstat(filepath.Join(root, name)); !os.IsNotExist(err) {
			t.Fatal("admitted cleanup did not remove its video", name, err)
		}
	}
	assertVideoContent(t, filepath.Join(root, "c.mp4"), "c-video")
	assertNoVideoRecoveryDirectory(t, root)
	assertCleanupSchedulerEmpty(t, scheduler)
}

func TestVideoCleanupLimitOneKeepsDifferentFilesSerial(t *testing.T) {
	root := videoTestRoot(t)
	scheduler := useCleanupScheduler(t, 1)
	firstVersion := writeVideoTestFile(t, root, "first.mp4", "first")
	secondVersion := writeVideoTestFile(t, root, "second.mp4", "second")
	continueFirst, releaseFirst := cleanupBarrier()
	defer releaseFirst()
	staged, signalStaged := cleanupBarrier()
	first := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(context.Background(), root, "first.mp4", firstVersion,
			videoDeleteHooks{afterStage: func() { signalStaged(); <-continueFirst }})
	})
	awaitCleanup(t, staged)
	secondCtx, cancelSecond := context.WithCancel(context.Background())
	defer cancelSecond()
	secondCtx, waiting := observeCleanupAdmission(secondCtx, 2)
	second := cleanupAsync(t, func() error {
		return removeVersionedVideoWithHooks(secondCtx, root, "second.mp4", secondVersion, videoDeleteHooks{})
	})
	awaitCleanup(t, waiting)
	assertVideoContent(t, filepath.Join(root, "second.mp4"), "second")
	select {
	case err := <-second:
		t.Fatal("single-slot cleanup overlapped different files", err)
	default:
	}
	releaseFirst()
	if err := awaitCleanup(t, first); err != nil {
		t.Fatal(err)
	}
	if err := awaitCleanup(t, second); err != nil {
		t.Fatal(err)
	}
	assertCleanupSchedulerEmpty(t, scheduler)
}

func TestQueuedVideoProofRechecksGenerationAfterAdmission(t *testing.T) {
	root := videoTestRoot(t)
	scheduler := useCleanupScheduler(t, 1)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	release, err := scheduler.acquireIO(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var once sync.Once
	unblock := func() { once.Do(release) }
	defer unblock()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ctx, waiting := observeCleanupAdmission(ctx, 1)
	request := httptest.NewRequest(http.MethodHead, "/api/download/movie.mp4", nil).WithContext(ctx)
	request.Header.Set("If-Match", `"`+version+`"`)
	request.Header.Set("X-Nice-Video-Verify", "sha256")
	proof := cleanupAsync(t, func() *httptest.ResponseRecorder {
		response := httptest.NewRecorder()
		serveVersionedVideoDownload(response, request, root)
		return response
	})
	awaitCleanup(t, waiting)
	// An ordinary conditional HEAD remains metadata-only even with all full-file
	// verification slots occupied.
	plain := awaitCleanup(t, cleanupAsync(t, func() *httptest.ResponseRecorder {
		return requestVideo(t, http.MethodHead, "movie.mp4", version)
	}))
	if plain.Code != http.StatusOK || plain.Header().Get("X-Nice-Video-SHA256") != "" {
		t.Fatal("ordinary HEAD was no longer metadata-only", plain.Code, plain.Header())
	}
	replacement := filepath.Join(root, ".incoming")
	if err := os.WriteFile(replacement, []byte("new-video"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(replacement, filepath.Join(root, "movie.mp4")); err != nil {
		t.Fatal(err)
	}
	unblock()
	response := awaitCleanup(t, proof)
	if response.Code != http.StatusPreconditionFailed || response.Header().Get("X-Nice-Video-SHA256") != "" {
		t.Fatal("queued proof accepted a replaced generation", response.Code, response.Header())
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
	assertCleanupSchedulerEmpty(t, scheduler)
}

func TestCanceledQueuedVideoProofReleasesAdmission(t *testing.T) {
	root := videoTestRoot(t)
	scheduler := useCleanupScheduler(t, 1)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	release, err := scheduler.acquireIO(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var once sync.Once
	unblock := func() { once.Do(release) }
	defer unblock()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ctx, waiting := observeCleanupAdmission(ctx, 1)
	request := httptest.NewRequest(http.MethodHead, "/api/download/movie.mp4", nil).WithContext(ctx)
	request.Header.Set("If-Match", `"`+version+`"`)
	request.Header.Set("X-Nice-Video-Verify", "sha256")
	proof := cleanupAsync(t, func() *httptest.ResponseRecorder {
		response := httptest.NewRecorder()
		serveVersionedVideoDownload(response, request, root)
		return response
	})
	awaitCleanup(t, waiting)
	cancel()
	response := awaitCleanup(t, proof)
	if response.Code != http.StatusRequestTimeout || response.Header().Get("X-Nice-Video-SHA256") != "" {
		t.Fatal("cancelled queued proof returned content evidence", response.Code, response.Header())
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
	if current := videoTestVersion(t, root, "movie.mp4"); current != version {
		t.Fatal("cancelled proof changed the video generation")
	}
	unblock()
	assertCleanupSchedulerEmpty(t, scheduler)
}

func browserCleanupUploadRequest(t *testing.T, name, body string) *http.Request {
	t.Helper()
	var data bytes.Buffer
	writer := multipart.NewWriter(&data)
	part, err := writer.CreateFormFile("file", name)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := part.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPost, "/api/upload", &data)
	request.Header.Set("Content-Type", writer.FormDataContentType())
	return request
}

func TestCanceledVideoUploadPublicationPreservesDestination(t *testing.T) {
	for _, uploadKind := range []string{"browser", "native"} {
		t.Run(uploadKind, func(t *testing.T) {
			root := videoTestRoot(t)
			scheduler := useCleanupScheduler(t, 1)
			release, err := scheduler.acquirePath(context.Background(), root, "movie.mp4")
			if err != nil {
				t.Fatal(err)
			}
			var once sync.Once
			unblock := func() { once.Do(release) }
			defer unblock()
			var handler http.Handler = http.HandlerFunc(uploadVideo)
			request := browserCleanupUploadRequest(t, "movie.mp4", "new-video")
			if uploadKind == "native" {
				handler = newNativeUploadHandler(root, 1024)
				request = uploadRequest("movie.mp4", []byte("new-video"))
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			ctx, waiting := observeCleanupAdmission(ctx, 1)
			request = request.WithContext(ctx)
			publication := cleanupAsync(t, func() *httptest.ResponseRecorder {
				return performUpload(handler, request)
			})
			// Both handlers have finished writing their private temporary file;
			// cancellation here must stop final Rename/Link publication.
			awaitCleanup(t, waiting)
			cancel()
			response := awaitCleanup(t, publication)
			if response.Code != http.StatusRequestTimeout {
				t.Fatal("cancelled publication did not return 408", response.Code, response.Body)
			}
			if _, err := os.Lstat(filepath.Join(root, "movie.mp4")); !os.IsNotExist(err) {
				t.Fatal("cancelled upload published a destination", err)
			}
			entries, err := os.ReadDir(root)
			if err != nil || len(entries) != 0 {
				t.Fatal("cancelled upload leaked temporary files", entries, err)
			}
			unblock()
			assertCleanupSchedulerEmpty(t, scheduler)
		})
	}
}

func TestVideoCleanupRetainsAdmissionThroughRollbackAndUploadPublication(t *testing.T) {
	for _, uploadKind := range []string{"browser", "native"} {
		t.Run(uploadKind, func(t *testing.T) {
			root := videoTestRoot(t)
			scheduler := useCleanupScheduler(t, 1)
			version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			staged, signalStaged := cleanupBarrier()
			rollback, beginRollback := cleanupBarrier()
			aliased, signalAliased := cleanupBarrier()
			finish, finishRollback := cleanupBarrier()
			defer beginRollback()
			defer finishRollback()
			deletion := cleanupAsync(t, func() error {
				return removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, videoDeleteHooks{
					afterStage: func() { signalStaged(); <-rollback; cancel() },
					recovery:   videoRecoveryHooks{afterAlias: func() { signalAliased(); <-finish }},
				})
			})
			awaitCleanup(t, staged)
			var handler http.Handler = http.HandlerFunc(uploadVideo)
			makeRequest := func(name, body string) *http.Request { return browserCleanupUploadRequest(t, name, body) }
			if uploadKind == "native" {
				handler = newNativeUploadHandler(root, 1024)
				makeRequest = func(name, body string) *http.Request { return uploadRequest(name, []byte(body)) }
			}
			uploadCtx, cancelUpload := context.WithCancel(context.Background())
			defer cancelUpload()
			uploadCtx, waiting := observeCleanupAdmission(uploadCtx, 1)
			// Native upload's initial existence check happens while the original is
			// staged, so only its final publication lease can protect restoration.
			sameRequest := makeRequest("movie.mp4", "new-video").WithContext(uploadCtx)
			sameName := cleanupAsync(t, func() *httptest.ResponseRecorder { return performUpload(handler, sameRequest) })
			awaitCleanup(t, waiting)
			otherRequest := makeRequest("other.mp4", "other-video")
			unrelated := cleanupAsync(t, func() *httptest.ResponseRecorder { return performUpload(handler, otherRequest) })
			other := awaitCleanup(t, unrelated)
			wantSuccess := http.StatusOK
			if uploadKind == "native" {
				wantSuccess = http.StatusCreated
			}
			if other.Code != wantSuccess {
				t.Fatal("unrelated upload was blocked by video cleanup", other.Code, other.Body)
			}
			assertVideoContent(t, filepath.Join(root, "other.mp4"), "other-video")
			beginRollback()
			awaitCleanup(t, aliased)
			assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
			var alias videoVersionAlias
			if err := readVideoState(videoAliasPath(root, "movie.mp4"), &alias); err != nil || alias.Version != version {
				t.Fatal("rollback did not durably restore the original version", alias, err)
			}
			if len(scheduler.slots) != 1 {
				t.Fatal("rollback released its I/O slot before completion")
			}
			select {
			case response := <-sameName:
				t.Fatal("same-name upload published before rollback completed", response.Code, response.Body)
			default:
			}
			finishRollback()
			if err := awaitCleanup(t, deletion); !errors.Is(err, context.Canceled) {
				t.Fatal("original cancellation was lost", err)
			}
			response := awaitCleanup(t, sameName)
			if uploadKind == "native" {
				if response.Code != http.StatusConflict {
					t.Fatal("create-only upload overwrote a restored video", response.Code, response.Body)
				}
				assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
				if current := videoTestVersion(t, root, "movie.mp4"); current != version {
					t.Fatal("native upload invalidated the restored original version")
				}
			} else {
				if response.Code != http.StatusOK {
					t.Fatal("browser upload could not publish after rollback", response.Code, response.Body)
				}
				assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
				if old := requestVideo(t, http.MethodHead, "movie.mp4", version); old.Code != http.StatusPreconditionFailed {
					t.Fatal("replacement inherited the restored original's deletion version", old.Code, old.Header())
				}
			}
			assertNoVideoRecoveryDirectory(t, root)
			assertNoUploadParts(t, root)
			parts, err := filepath.Glob(filepath.Join(root, ".nice-web-upload-*.part"))
			if err != nil || len(parts) != 0 {
				t.Fatal("browser publication leaked temporary files", parts, err)
			}
			assertCleanupSchedulerEmpty(t, scheduler)
		})
	}
}
