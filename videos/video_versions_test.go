package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func videoTestRoot(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	oldVideo, oldData := videoDir, dataDir
	videoDir, dataDir = root, t.TempDir()
	t.Cleanup(func() { videoDir, dataDir = oldVideo, oldData })
	return root
}

func writeVideoTestFile(t *testing.T, root, name, body string) string {
	t.Helper()
	if err := os.WriteFile(filepath.Join(root, name), []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	return videoTestVersion(t, root, name)
}

func videoTestVersion(t *testing.T, root, name string) string {
	t.Helper()
	info, err := os.Lstat(filepath.Join(root, name))
	if err != nil {
		t.Fatal(err)
	}
	version, err := videoVersion(root, name, info)
	if err != nil {
		t.Fatal(err)
	}
	return version
}

func requestVideo(t *testing.T, method, name, version string) *httptest.ResponseRecorder {
	t.Helper()
	route := "/api/download/"
	handler := downloadVideo
	if method == http.MethodDelete {
		route, handler = "/api/videos/", deleteVideo
	}
	request := httptest.NewRequest(method, route+url.PathEscape(name), nil)
	if version != "" {
		request.Header.Set("If-Match", `"`+version+`"`)
	}
	response := httptest.NewRecorder()
	handler(response, request)
	return response
}

func assertVideoContent(t *testing.T, path, expected string) {
	t.Helper()
	content, err := os.ReadFile(path)
	if err != nil || string(content) != expected {
		t.Fatalf("file lost or changed at %s: %q, %v", path, content, err)
	}
}

func TestVideoCatalogVersionDoesNotReadLargeVideo(t *testing.T) {
	root := videoTestRoot(t)
	path := filepath.Join(root, "8GB.mp4")
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	// A sparse fixture keeps this test cheap. Generating a catalog/version must
	// only inspect metadata; reading the whole file would scan eight gigabytes.
	if err := file.Truncate(8 << 30); err != nil {
		file.Close()
		t.Fatal(err)
	}
	file.Close()
	for _, name := range []string{".hidden.mp4", "photo.png", "notes.pdf"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("hidden"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(path, filepath.Join(root, "link.mp4")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "folder.mp4"), 0700); err != nil {
		t.Fatal(err)
	}
	response := httptest.NewRecorder()
	listVideos(response, httptest.NewRequest(http.MethodGet, "/api/videos", nil))
	var catalog struct{ Videos []videoMeta }
	if err := json.Unmarshal(response.Body.Bytes(), &catalog); err != nil {
		t.Fatal(err)
	}
	if response.Code != 200 || len(catalog.Videos) != 1 || catalog.Videos[0].Size != 8<<30 ||
		catalog.Videos[0].Version != videoTestVersion(t, root, "8GB.mp4") ||
		response.Header().Get("X-Nice-Video-Version") != "1" || response.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("unexpected catalog: %d %s", response.Code, response.Body)
	}
	if _, valid := exactImageVersion(`"` + catalog.Videos[0].Version + `"`); !valid {
		t.Fatal("invalid video generation format")
	}
}

func TestVersionedVideoDownloadHeadRangeAndDeletion(t *testing.T) {
	root := videoTestRoot(t)
	const name = "影片 +%#?%2F.MP4"
	const body = "0123456789abcdef"
	version := writeVideoTestFile(t, root, name, body)
	for _, method := range []string{http.MethodGet, http.MethodHead} {
		response := requestVideo(t, method, name, version)
		if response.Code != 200 || response.Header().Get("ETag") != `"`+version+`"` ||
			response.Header().Get("X-Nice-Video-Version") != "1" || response.Header().Get("Content-Length") != "16" {
			t.Fatal(method, response.Code, response.Header(), response.Body)
		}
		if method == http.MethodGet && response.Body.String() != body || method == http.MethodHead && response.Body.Len() != 0 {
			t.Fatal("incorrect video response body", method)
		}
	}
	// Existing readers remain compatible; only destructive requests require a version.
	if response := requestVideo(t, http.MethodGet, name, ""); response.Code != 200 || response.Body.String() != body {
		t.Fatal(response.Code, response.Body)
	}
	request := httptest.NewRequest(http.MethodGet, "/api/download/"+url.PathEscape(name), nil)
	request.Header.Set("If-Match", `"`+version+`"`)
	request.Header.Set("Range", "bytes=2-5")
	response := httptest.NewRecorder()
	downloadVideo(response, request)
	if response.Code != http.StatusPartialContent || response.Body.String() != "2345" {
		t.Fatal(response.Code, response.Body)
	}
	response = requestVideo(t, http.MethodDelete, name, version)
	var receipt map[string]string
	if err := json.Unmarshal(response.Body.Bytes(), &receipt); err != nil || response.Code != 200 ||
		receipt["deleted"] != name || receipt["version"] != version || response.Header().Get("X-Nice-Video-Version") != "1" {
		t.Fatal(response.Code, response.Header(), response.Body, err)
	}
	if _, err := os.Lstat(filepath.Join(root, name)); !os.IsNotExist(err) {
		t.Fatal("requested video not deleted", err)
	}
	if response := requestVideo(t, http.MethodDelete, name, version); response.Code != http.StatusNotFound {
		t.Fatal("missing video acknowledged as deleted", response.Code)
	}
	if entries, err := os.ReadDir(root); err != nil || len(entries) != 0 {
		t.Fatal("completed deletion left staged files", entries, err)
	}
}

func TestVideoReplacementWithSameSizeAndMtimeIsProtected(t *testing.T) {
	for _, atomic := range []bool{false, true} {
		t.Run(map[bool]string{false: "in-place", true: "atomic-replacement"}[atomic], func(t *testing.T) {
			root := videoTestRoot(t)
			const name = "same.mp4"
			version := writeVideoTestFile(t, root, name, "old-video")
			path := filepath.Join(root, name)
			before, err := os.Stat(path)
			if err != nil {
				t.Fatal(err)
			}
			time.Sleep(time.Millisecond)
			replacement := path
			if atomic {
				replacement = filepath.Join(root, ".new-file")
			}
			if err := os.WriteFile(replacement, []byte("new-video"), 0600); err != nil {
				t.Fatal(err)
			}
			if err := os.Chtimes(replacement, before.ModTime(), before.ModTime()); err != nil {
				t.Fatal(err)
			}
			if atomic {
				if err := os.Rename(replacement, path); err != nil {
					t.Fatal(err)
				}
			}
			if version == videoTestVersion(t, root, name) {
				t.Fatal("same-size replacement reused old video generation")
			}
			for _, method := range []string{http.MethodHead, http.MethodGet, http.MethodDelete} {
				response := requestVideo(t, method, name, version)
				if response.Code != http.StatusPreconditionFailed {
					t.Fatal(method, response.Code, response.Body)
				}
				assertVideoContent(t, path, "new-video")
			}
		})
	}
}

func TestVideoDeleteRequiresOneExactVersion(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "movie")
	valid := `"` + version + `"`
	for _, header := range []string{"", "*", "W/" + valid, valid + ", " + valid, version, `"wrong"`, `"` + strings.Repeat("A", 64) + `"`} {
		request := httptest.NewRequest(http.MethodDelete, "/api/videos/movie.mp4", nil)
		if header != "" {
			request.Header.Set("If-Match", header)
		}
		response := httptest.NewRecorder()
		deleteVideo(response, request)
		want := http.StatusPreconditionFailed
		if header == "" {
			want = http.StatusPreconditionRequired
		}
		if response.Code != want {
			t.Fatal(header, response.Code, response.Body)
		}
		assertVideoContent(t, filepath.Join(root, "movie.mp4"), "movie")
	}
	request := httptest.NewRequest(http.MethodDelete, "/api/videos/movie.mp4", nil)
	request.Header.Add("If-Match", valid)
	request.Header.Add("If-Match", valid)
	response := httptest.NewRecorder()
	deleteVideo(response, request)
	if response.Code != http.StatusPreconditionFailed {
		t.Fatal("multiple If-Match headers accepted", response.Code)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "movie")
}

func TestVideoDeleteRejectsUnsafePathsAndOtherFileTypes(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "movie")
	if err := os.Symlink(filepath.Join(root, "movie.mp4"), filepath.Join(root, "link.mp4")); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"notes.pdf", ".hidden.mp4"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("keep"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, path := range []string{"../movie.mp4", "..%2Fmovie.mp4", "folder/movie.mp4", "movie.mp4?extra=1", "notes.pdf", ".hidden.mp4", "link.mp4"} {
		request := httptest.NewRequest(http.MethodDelete, "/api/videos/"+path, nil)
		request.Header.Set("If-Match", `"`+version+`"`)
		response := httptest.NewRecorder()
		deleteVideo(response, request)
		if response.Code != http.StatusBadRequest && response.Code != http.StatusNotFound {
			t.Fatal(path, response.Code, response.Body)
		}
		assertVideoContent(t, filepath.Join(root, "movie.mp4"), "movie")
	}
}

func TestVideoDeleteRestoresReplacementDuringStaging(t *testing.T) {
	for _, atomic := range []bool{false, true} {
		t.Run(map[bool]string{false: "in-place-mtime-restored", true: "new-inode"}[atomic], func(t *testing.T) {
			root := videoTestRoot(t)
			const name = "movie.mp4"
			version := writeVideoTestFile(t, root, name, "old-video")
			path := filepath.Join(root, name)
			before, _ := os.Stat(path)
			err := removeVersionedVideoWithHooks(context.Background(), root, name, version, videoDeleteHooks{beforeStage: func() {
				target := path
				if atomic {
					target = filepath.Join(root, ".incoming")
				}
				if err := os.WriteFile(target, []byte("new-video"), 0600); err != nil {
					t.Fatal(err)
				}
				if err := os.Chtimes(target, before.ModTime(), before.ModTime()); err != nil {
					t.Fatal(err)
				}
				if atomic {
					if err := os.Rename(target, path); err != nil {
						t.Fatal(err)
					}
				}
			}})
			if !errors.Is(err, errVideoChanged) {
				t.Fatal("staging replacement was not rejected", err)
			}
			assertVideoContent(t, path, "new-video")
		})
	}
}

func TestVideoDeleteKeepsReplacementCreatedAfterStaging(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	err := removeVersionedVideoWithHooks(context.Background(), root, "movie.mp4", version, videoDeleteHooks{afterStage: func() {
		if err := os.WriteFile(filepath.Join(root, "movie.mp4"), []byte("new-video"), 0600); err != nil {
			t.Fatal(err)
		}
	}})
	if err != nil {
		t.Fatal("authorized old inode could not be deleted", err)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
}

func TestVideoDeletePreservesStagedRewriteAndSameNameConflict(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	var staged string
	err := removeVersionedVideoWithHooks(context.Background(), root, "movie.mp4", version, videoDeleteHooks{afterStage: func() {
		entries, err := os.ReadDir(root)
		if err != nil {
			t.Fatal(err)
		}
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), videoDeleteStagePrefix) {
				staged = filepath.Join(root, entry.Name(), "movie.mp4")
			}
		}
		before, err := os.Stat(staged)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(staged, []byte("new-video"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(staged, before.ModTime(), before.ModTime()); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "movie.mp4"), []byte("other-file"), 0600); err != nil {
			t.Fatal(err)
		}
	}})
	if !errors.Is(err, errVideoChanged) || staged == "" {
		t.Fatal("staged rewrite was not protected", err)
	}
	assertVideoContent(t, staged, "new-video")
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "other-file")
	recoverStagedVideoDeletes(root)
	assertVideoContent(t, staged, "new-video")
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "other-file")
	if err := os.Remove(filepath.Join(root, "movie.mp4")); err != nil {
		t.Fatal(err)
	}
	recoverStagedVideoDeletes(root)
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
	if _, err := os.Stat(staged); !os.IsNotExist(err) {
		t.Fatal("recovered staged copy remained", err)
	}
}

func TestCanceledVideoDeletionPreservesFile(t *testing.T) {
	for _, duringStage := range []bool{false, true} {
		root := videoTestRoot(t)
		version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
		ctx, cancel := context.WithCancel(context.Background())
		hooks := videoDeleteHooks{}
		if duringStage {
			hooks.afterStage = cancel
		} else {
			cancel()
		}
		err := removeVersionedVideoWithHooks(ctx, root, "movie.mp4", version, hooks)
		cancel()
		if !errors.Is(err, context.Canceled) {
			t.Fatal("cancellation ignored", err)
		}
		assertVideoContent(t, filepath.Join(root, "movie.mp4"), "old-video")
	}
}

func TestBrowserUploadPublishesNewGenerationWithoutMutatingOpenDownload(t *testing.T) {
	root := videoTestRoot(t)
	version := writeVideoTestFile(t, root, "movie.mp4", "old-video")
	openDownload, err := os.Open(filepath.Join(root, "movie.mp4"))
	if err != nil {
		t.Fatal(err)
	}
	defer openDownload.Close()
	var body bytes.Buffer
	writer := multipart.NewWriter(&body)
	part, err := writer.CreateFormFile("file", "movie.mp4")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(part, "new-video"); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodPost, "/api/upload", &body)
	request.Header.Set("Content-Type", writer.FormDataContentType())
	response := httptest.NewRecorder()
	uploadVideo(response, request)
	if response.Code != 200 {
		t.Fatal(response.Code, response.Body)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
	downloaded, err := io.ReadAll(openDownload)
	if err != nil || string(downloaded) != "old-video" {
		t.Fatal("upload modified an in-flight download inode", string(downloaded), err)
	}
	if videoTestVersion(t, root, "movie.mp4") == version {
		t.Fatal("browser upload reused an old generation")
	}
	if response := requestVideo(t, http.MethodDelete, "movie.mp4", version); response.Code != http.StatusPreconditionFailed {
		t.Fatal("old download could delete replacement upload", response.Code, response.Body)
	}
	assertVideoContent(t, filepath.Join(root, "movie.mp4"), "new-video")
}
