package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const interruptedVideoProcess = "simulated video process interruption"

func interruptVideoProcess() { panic(interruptedVideoProcess) }

func interruptVideoDelete(t *testing.T, root, version string, hooks videoDeleteHooks) {
	t.Helper()
	defer func() {
		if value := recover(); value != interruptedVideoProcess {
			t.Fatalf("unexpected simulated interruption: %v", value)
		}
	}()
	_ = removeVersionedVideoWithHooks(context.Background(), root, "movie.mp4", version, hooks)
	t.Fatal("deletion did not reach the interruption point")
}

func oneVideoRecoveryDirectory(t *testing.T, root string) string {
	t.Helper()
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	var directory string
	for _, entry := range entries {
		if entry.IsDir() && strings.HasPrefix(entry.Name(), videoDeleteStagePrefix) {
			if directory != "" {
				t.Fatal("unexpected extra recovery directory")
			}
			directory = filepath.Join(root, entry.Name())
		}
	}
	if directory == "" {
		t.Fatal("recovery journal was lost")
	}
	return directory
}

func assertNoVideoRecoveryDirectory(t *testing.T, root string) {
	t.Helper()
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), videoDeleteStagePrefix) {
			t.Fatal("completed recovery left a pending journal", entry.Name())
		}
	}
}

func assertOriginalVideoVersionUsable(t *testing.T, root, version string) {
	t.Helper()
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
	if current := videoTestVersion(t, root, "movie.mp4"); current != version {
		t.Fatal("restored original version was lost", current, version)
	}
	response := httptest.NewRecorder()
	listVideos(response, httptest.NewRequest(http.MethodGet, "/api/videos", nil))
	var catalog struct{ Videos []videoMeta }
	if err := json.Unmarshal(response.Body.Bytes(), &catalog); err != nil || len(catalog.Videos) != 1 || catalog.Videos[0].Version != version {
		t.Fatal("catalog makes a verified local copy appear out of date", response.Body, err)
	}
	for _, method := range []string{http.MethodGet, http.MethodHead} {
		response := requestVideo(t, method, "movie.mp4", version)
		if response.Code != http.StatusOK || response.Header().Get("ETag") != `"`+version+`"` ||
			response.Header().Get("X-Nice-Video-Version") != "1" {
			t.Fatal("original download receipt was rejected", method, response.Code, response.Header())
		}
	}
	// Android verifies the existing public local copy against this conditional
	// full-file proof before sending DELETE. It must work after server restart.
	request := httptest.NewRequest(http.MethodHead, "/api/download/movie.mp4", nil)
	request.Header.Set("If-Match", `"`+version+`"`)
	request.Header.Set("X-Nice-Video-Verify", "sha256")
	response = httptest.NewRecorder()
	downloadVideo(response, request)
	if response.Code != http.StatusOK || response.Header().Get("ETag") != `"`+version+`"` ||
		response.Header().Get("X-Nice-Video-SHA256") != imageDigest("old-video") ||
		response.Header().Get("Content-Length") != "9" || response.Header().Get("X-Nice-Video-Version") != "1" {
		t.Fatal("recovered version cannot verify an existing Android download", response.Code, response.Header())
	}
}

func TestVideoRecoverySurvivesEveryPublicationInterruption(t *testing.T) {
	for _, phase := range []string{"before-stage", "staged", "linked", "unlinked", "verified", "aliased"} {
		t.Run(phase, func(t *testing.T) {
			root := videoTestRoot(t)
			version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			hooks := videoDeleteHooks{afterStage: cancel}
			switch phase {
			case "before-stage":
				hooks.beforeStage = interruptVideoProcess
			case "staged":
				hooks.afterStage = interruptVideoProcess
			case "linked":
				hooks.recovery.afterLink = interruptVideoProcess
			case "unlinked":
				hooks.recovery.afterUnlink = interruptVideoProcess
			case "verified":
				hooks.recovery.afterVerified = interruptVideoProcess
			case "aliased":
				hooks.recovery.afterAlias = interruptVideoProcess
			}
			func() {
				defer func() {
					if value := recover(); value != interruptedVideoProcess {
						t.Fatalf("wrong interruption result: %v", value)
					}
				}()
				_ = removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, hooks)
				t.Fatal("did not reach crash point")
			}()
			_ = oneVideoRecoveryDirectory(t, root)
			recoverStagedVideoDeletes(root)
			assertNoVideoRecoveryDirectory(t, root)
			assertOriginalVideoVersionUsable(t, root, version)
			// All state is on disk; repeated startup must remain idempotent.
			recoverStagedVideoDeletes(root)
			assertOriginalVideoVersionUsable(t, root, version)
			response := requestVideo(t, http.MethodDelete, "movie.mp4", version)
			if response.Code != http.StatusOK {
				t.Fatal("retry required a new download", response.Code, response.Body)
			}
			if _, err := os.Lstat(filepath.Join(root, "movie.mp4")); !os.IsNotExist(err) {
				t.Fatal("retry did not delete the original generation", err)
			}
			assertNoVideoRecoveryDirectory(t, root)
		})
	}
}

func TestRepeatedCanceledVideoDeletionKeepsFirstVersion(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	for range 3 {
		ctx, cancel := context.WithCancel(context.Background())
		err := removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, videoDeleteHooks{afterStage: cancel})
		cancel()
		if !errors.Is(err, context.Canceled) {
			t.Fatal("cancellation not reported", err)
		}
		assertOriginalVideoVersionUsable(t, root, version)
		assertNoVideoRecoveryDirectory(t, root)
	}
}

func TestVideoRecoveryKeepsSameNameConflictUntilItIsResolved(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	interruptVideoDelete(t, root, version, videoDeleteHooks{afterStage: func() {
		if err := os.WriteFile(filepath.Join(root, "movie.mp4"), []byte("new-video"), 0600); err != nil {
			t.Fatal(err)
		}
		interruptVideoProcess()
	}})
	directory := oneVideoRecoveryDirectory(t, root)
	recoverStagedVideoDeletes(root)
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
	assertVideoContent(t, filepath.Join(directory, "movie.mp4"), "old-video")
	if response := requestVideo(t, http.MethodDelete, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
		t.Fatal("old receipt authorized the replacement", response.Code)
	}
	if err := os.Remove(filepath.Join(root, "movie.mp4")); err != nil {
		t.Fatal(err)
	}
	recoverStagedVideoDeletes(root)
	assertOriginalVideoVersionUsable(t, root, version)
	assertNoVideoRecoveryDirectory(t, root)
}

func TestVideoRecoveryRejectsLaterRewritesAndStaleVerifiedJournals(t *testing.T) {
	for _, phase := range []string{"unlinked", "verified", "aliased", "completed"} {
		for _, replacement := range []string{"rewrite", "same-bytes-new-inode", "same-bytes-rewrite"} {
			t.Run(phase+"/"+replacement, func(t *testing.T) {
				root := videoTestRoot(t)
				version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
				ctx, cancel := context.WithCancel(context.Background())
				defer cancel()
				hooks := videoDeleteHooks{afterStage: cancel}
				switch phase {
				case "unlinked":
					hooks.recovery.afterUnlink = interruptVideoProcess
				case "verified":
					hooks.recovery.afterVerified = interruptVideoProcess
				case "aliased":
					hooks.recovery.afterAlias = interruptVideoProcess
				}
				func() {
					defer func() {
						if phase != "completed" && recover() != interruptedVideoProcess {
							t.Fatal("crash point not reached")
						}
					}()
					err := removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, hooks)
					if phase == "completed" && !errors.Is(err, context.Canceled) {
						t.Fatal(err)
					}
				}()
				path := filepath.Join(root, "movie.mp4")
				before, err := os.Stat(path)
				if err != nil {
					t.Fatal(err)
				}
				time.Sleep(time.Millisecond)
				target, body := path, "old-video"
				if replacement == "rewrite" {
					body = "new-video"
				}
				if replacement == "same-bytes-new-inode" {
					target = filepath.Join(root, ".replacement")
				}
				if err := os.WriteFile(target, []byte(body), 0600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(target, before.ModTime(), before.ModTime()); err != nil {
					t.Fatal(err)
				}
				if target != path {
					if err := os.Rename(target, path); err != nil {
						t.Fatal(err)
					}
				}
				recoverStagedVideoDeletes(root)
				assertVideoContent(t, path, body)
				// Before a verified checkpoint, only the unchanged original inode
				// and a full digest can bridge our unlink's ctime change. Once
				// verified, even identical later rewrites invalidate the journal.
				if phase == "unlinked" && replacement == "same-bytes-rewrite" {
					return
				}
				if response := requestVideo(t, http.MethodDelete, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
					t.Fatal("stale recovery evidence authorized a later filesystem generation", response.Code, response.Body)
				}
				assertVideoContent(t, path, body)
			})
		}
	}
}

func TestStagingReplacementCannotAcquireOriginalRecoveryVersion(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	before, err := os.Stat(filepath.Join(root, "movie.mp4"))
	if err != nil {
		t.Fatal(err)
	}
	err = removeVersionedVideoWithHooks(context.Background(), root, "movie.mp4", version, videoDeleteHooks{beforeStage: func() {
		path := filepath.Join(root, ".incoming")
		if err := os.WriteFile(path, []byte("old-video"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, before.ModTime(), before.ModTime()); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(path, filepath.Join(root, "movie.mp4")); err != nil {
			t.Fatal(err)
		}
	}})
	if !errors.Is(err, errVideoChanged) {
		t.Fatal("replacement was not rejected", err)
	}
	recoverStagedVideoDeletes(root)
	if response := requestVideo(t, http.MethodHead, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
		t.Fatal("a new inode inherited the old version merely because its bytes match", response.Code)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
}

func TestMissingOrCorruptRecoveryEvidenceOnlyRestoresBytes(t *testing.T) {
	for _, state := range []string{"missing", "corrupt", "wrong-root", "wrong-name"} {
		t.Run(state, func(t *testing.T) {
			root := videoTestRoot(t)
			version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
			interruptVideoDelete(t, root, version, videoDeleteHooks{afterStage: interruptVideoProcess})
			directory := oneVideoRecoveryDirectory(t, root)
			path := filepath.Join(directory, videoRecoveryFile)
			switch state {
			case "missing":
				if err := os.Remove(path); err != nil {
					t.Fatal(err)
				}
			case "corrupt":
				if err := os.WriteFile(path, []byte("{broken"), 0600); err != nil {
					t.Fatal(err)
				}
			default:
				recovery := loadVideoDeleteRecovery(root, directory, "movie.mp4")
				if recovery == nil {
					t.Fatal("missing valid original journal")
				}
				if state == "wrong-root" {
					recovery.Root = t.TempDir()
				} else {
					recovery.Name = "other.mp4"
				}
				if err := writeVideoState(path, recovery); err != nil {
					t.Fatal(err)
				}
			}
			recoverStagedVideoDeletes(root)
			assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
			assertNoVideoRecoveryDirectory(t, root)
			if response := requestVideo(t, http.MethodHead, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
				t.Fatal("invalid recovery evidence reauthorized the old download", response.Code)
			}
		})
	}
}

func TestVideoRecoveryRetriesAliasPersistenceFailure(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	blocker := filepath.Join(root, videoVersionDirectory)
	if err := os.WriteFile(blocker, []byte("not a directory"), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	err := removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, videoDeleteHooks{afterStage: cancel})
	cancel()
	if !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation lost", err)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
	directory := oneVideoRecoveryDirectory(t, root)
	recovery := loadVideoDeleteRecovery(root, directory, "movie.mp4")
	if recovery == nil || recovery.Phase != "verified" {
		t.Fatal("durable recovery checkpoint was lost", recovery)
	}
	if response := requestVideo(t, http.MethodHead, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
		t.Fatal("undurable alias was accepted", response.Code)
	}
	if err := os.Remove(blocker); err != nil {
		t.Fatal(err)
	}
	recoverStagedVideoDeletes(root)
	assertOriginalVideoVersionUsable(t, root, version)
	assertNoVideoRecoveryDirectory(t, root)
}

func TestVideoRecoveryAliasIsBoundToRootNameAndPhysicalGeneration(t *testing.T) {
	for _, state := range []string{"corrupt", "wrong-root", "wrong-name", "wrong-generation"} {
		t.Run(state, func(t *testing.T) {
			root := videoTestRoot(t)
			version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
			ctx, cancel := context.WithCancel(context.Background())
			err := removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, videoDeleteHooks{afterStage: cancel})
			cancel()
			if !errors.Is(err, context.Canceled) {
				t.Fatal(err)
			}
			path := videoAliasPath(root, "movie.mp4")
			var alias videoVersionAlias
			if err := readVideoState(path, &alias); err != nil {
				t.Fatal(err)
			}
			switch state {
			case "wrong-root":
				alias.Root = t.TempDir()
			case "wrong-name":
				alias.Name = "other.mp4"
			case "wrong-generation":
				alias.Generation = strings.Repeat("0", 64)
			}
			if state == "corrupt" {
				if err := os.WriteFile(path, []byte("{broken"), 0600); err != nil {
					t.Fatal(err)
				}
			} else if err := writeVideoState(path, alias); err != nil {
				t.Fatal(err)
			}
			if response := requestVideo(t, http.MethodHead, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
				t.Fatal("invalid persisted alias authorized the old version", response.Code)
			}
			assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
		})
	}
}

func TestRestorationDoesNotExposeTemporaryVersion(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	linked, finish := make(chan struct{}), make(chan struct{})
	deleted := make(chan error, 1)
	go func() {
		deleted <- removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, videoDeleteHooks{
			afterStage: cancel, recovery: videoRecoveryHooks{afterLink: func() { close(linked); <-finish }},
		})
	}()
	<-linked
	response := make(chan *httptest.ResponseRecorder, 1)
	go func() { response <- requestVideo(t, http.MethodHead, "movie.mp4", "") }()
	select {
	case early := <-response:
		close(finish)
		<-deleted
		t.Fatal("restoration exposed an uncommitted version", early.Code, early.Header())
	case <-time.After(30 * time.Millisecond):
	}
	close(finish)
	if err := <-deleted; !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	result := <-response
	if tag := result.Header().Get("ETag"); tag != "" && tag != `"`+version+`"` {
		t.Fatal("reader observed a temporary filesystem generation", result.Code, result.Header())
	}
	assertOriginalVideoVersionUsable(t, root, version)
}
