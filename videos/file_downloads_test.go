package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"mime"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestFileCatalogAndDownloadRoundTrip(t *testing.T) {
	root := t.TempDir()
	contents := map[string]string{
		"照片 +%#?.JPG": "jpeg test bytes", "说明.pdf": "%PDF-document",
		"archive.zip": "archive", "empty.txt": "", "name%2Fpart.txt": "literal percent",
		"README": "plain file", "drawing.svg": "<svg></svg>", "report:2026.txt": "colon",
		"家庭👩‍👩‍👧‍👦.txt": "Unicode format characters are valid",
	}
	for name, content := range contents {
		if err := os.WriteFile(filepath.Join(root, name), []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"movie.mp4", "movie.MKV", "playlist.m3u8", ".env", ".nice-upload-test.part"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("excluded"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Mkdir(filepath.Join(root, "folder.png"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(root, "archive.zip"), filepath.Join(root, "link.zip")); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, httptest.NewRequest("GET", "/api/files", nil))
	if response.Code != http.StatusOK {
		t.Fatal(response.Code, response.Body)
	}
	var catalog struct {
		Files []downloadableFile `json:"files"`
	}
	if err := json.Unmarshal(response.Body.Bytes(), &catalog); err != nil {
		t.Fatal(err)
	}
	if len(catalog.Files) != len(contents) {
		t.Fatalf("unexpected catalog: %+v", catalog.Files)
	}
	for _, item := range catalog.Files {
		content, ok := contents[item.Name]
		if !ok || item.Size != int64(len(content)) {
			t.Fatalf("unexpected metadata: %+v", item)
		}
		if (item.Kind == "image") != strings.HasSuffix(item.Name, ".JPG") {
			t.Fatalf("unexpected kind: %+v", item)
		}
		if item.Kind == "image" {
			if item.Version != imageDigest(content) {
				t.Fatalf("image catalog did not bind the actual content: %+v", item)
			}
		} else if item.Version != "" {
			t.Fatalf("ordinary file unexpectedly gained an image deletion version: %+v", item)
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest("GET", item.DownloadURL, nil))
		if response.Code != http.StatusOK || response.Body.String() != content {
			t.Fatalf("%s: %d %s", item.Name, response.Code, response.Body)
		}
		mediaType, parameters, err := mime.ParseMediaType(response.Header().Get("Content-Disposition"))
		if err != nil || mediaType != "attachment" || parameters["filename"] != item.Name {
			t.Fatalf("bad download name: %q %v", response.Header().Get("Content-Disposition"), err)
		}
		if response.Header().Get("Content-Type") != item.ContentType || response.Header().Get("X-Content-Type-Options") != "nosniff" {
			t.Fatal("download metadata differs from catalog")
		}
		if item.Kind == "image" && response.Header().Get("ETag") != `"`+item.Version+`"` {
			t.Fatal("image download version differs from the catalog")
		}
	}
}

func TestFileDownloadHeadRangeAndNoUnconditionalDelete(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "sample.bin"), []byte("0123456789"), 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	request := httptest.NewRequest("GET", "/api/file-download/sample.bin", nil)
	request.Header.Set("Range", "bytes=2-5")
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusPartialContent || response.Body.String() != "2345" {
		t.Fatal(response.Code, response.Body)
	}
	response = httptest.NewRecorder()
	handler.ServeHTTP(response, httptest.NewRequest("HEAD", "/api/file-download/sample.bin", nil))
	if response.Code != http.StatusOK || response.Body.Len() != 0 || response.Header().Get("Content-Length") != "10" {
		t.Fatal(response.Code, response.Header(), response.Body)
	}
	for _, path := range []string{"/api/files", "/api/file-download/sample.bin"} {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest("DELETE", path, nil))
		if response.Code != http.StatusMethodNotAllowed {
			t.Fatal(path, response.Code)
		}
	}
	content, err := os.ReadFile(filepath.Join(root, "sample.bin"))
	if err != nil || string(content) != "0123456789" {
		t.Fatal("remote file was changed", err)
	}
}

func imageDigest(content string) string {
	digest := sha256.Sum256([]byte(content))
	return hex.EncodeToString(digest[:])
}

func imageRequest(handler http.Handler, method, name, version string) *httptest.ResponseRecorder {
	path := "/api/files/"
	if method == http.MethodGet || method == http.MethodHead {
		path = "/api/file-download/"
	}
	request := httptest.NewRequest(method, path+url.PathEscape(name), nil)
	if version != "" {
		request.Header.Set("If-Match", `"`+version+`"`)
	}
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	return response
}

func TestConditionalImageDownloadAndDeletePreserveOtherFiles(t *testing.T) {
	root := t.TempDir()
	const name = "照片 +%#?%2F.JPG"
	const content = "original image bytes"
	for filename, data := range map[string]string{name: content, "movie.mp4": "video", "notes.pdf": "document"} {
		if err := os.WriteFile(filepath.Join(root, filename), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	version := imageDigest(content)
	response := imageRequest(handler, http.MethodGet, name, version)
	if response.Code != http.StatusOK || response.Body.String() != content || response.Header().Get("ETag") != `"`+version+`"` {
		t.Fatal(response.Code, response.Header(), response.Body)
	}
	response = imageRequest(handler, http.MethodDelete, name, version)
	var receipt map[string]string
	if err := json.Unmarshal(response.Body.Bytes(), &receipt); err != nil || response.Code != http.StatusOK || receipt["deleted"] != name {
		t.Fatal(response.Code, response.Body, err)
	}
	if _, err := os.Lstat(filepath.Join(root, name)); !os.IsNotExist(err) {
		t.Fatal("image not deleted", err)
	}
	if response := imageRequest(handler, http.MethodDelete, name, version); response.Code != http.StatusNotFound {
		t.Fatal("missing image was incorrectly acknowledged as a successful delete", response.Code)
	}
	for filename, data := range map[string]string{"movie.mp4": "video", "notes.pdf": "document"} {
		if got, err := os.ReadFile(filepath.Join(root, filename)); err != nil || string(got) != data {
			t.Fatal("unrelated file changed", filename, err)
		}
	}
	entries, err := os.ReadDir(root)
	if err != nil || len(entries) != 2 {
		t.Fatal("completed deletion left a staged payload", entries, err)
	}
}

func TestSameSizeReplacementCannotBeDownloadedOrDeletedWithOldVersion(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.png")
	if err := os.WriteFile(path, []byte("first image"), 0600); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	// Deliberately preserve size AND mtime. A stat-only version must fail this test.
	if err := os.WriteFile(path, []byte("other image"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(path, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	for _, method := range []string{http.MethodGet, http.MethodDelete} {
		response := imageRequest(handler, method, "photo.png", imageDigest("first image"))
		if response.Code != http.StatusPreconditionFailed {
			t.Fatal(method, response.Code, response.Body)
		}
		got, err := os.ReadFile(path)
		if err != nil || string(got) != "other image" {
			t.Fatal("replacement was lost", err)
		}
	}
	if response := imageRequest(handler, http.MethodGet, "photo.png", imageDigest("other image")); response.Code != http.StatusOK || response.Body.String() != "other image" {
		t.Fatal(response.Code, response.Body)
	}
}

func TestImageDeleteRequiresOneExactStrongVersion(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.jpg")
	if err := os.WriteFile(path, []byte("image"), 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	valid := `"` + imageDigest("image") + `"`
	for _, header := range []string{"", "*", "W/" + valid, valid + ", " + valid, imageDigest("image"), `"wrong"`, `"` + strings.Repeat("A", 64) + `"`} {
		request := httptest.NewRequest(http.MethodDelete, "/api/files/photo.jpg", nil)
		if header != "" {
			request.Header.Set("If-Match", header)
		}
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		want := http.StatusPreconditionFailed
		if header == "" {
			want = http.StatusPreconditionRequired
		}
		if response.Code != want {
			t.Fatalf("%q got %d want %d", header, response.Code, want)
		}
	}
	request := httptest.NewRequest(http.MethodDelete, "/api/files/photo.jpg", nil)
	request.Header.Add("If-Match", valid)
	request.Header.Add("If-Match", valid)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusPreconditionFailed {
		t.Fatal("multiple If-Match fields accepted", response.Code)
	}
	if got, err := os.ReadFile(path); err != nil || string(got) != "image" {
		t.Fatal("unconditional or malformed deletion changed the image", err)
	}
}

func TestImageDeleteRejectsUnsafeNamesOtherKindsAndLinks(t *testing.T) {
	root := t.TempDir()
	outside := filepath.Join(t.TempDir(), "outside.jpg")
	if err := os.WriteFile(outside, []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "link.jpg")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "folder.jpg"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".secret.jpg", "movie.mp4", "notes.txt", "drawing.svg", "photo.jpg"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("private"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	for _, name := range []string{"", "..", "../outside.jpg", `a\outside.jpg`, ".secret.jpg", "movie.mp4", "notes.txt", "drawing.svg", "link.jpg", "folder.jpg", "bad\nname.jpg"} {
		response := imageRequest(handler, http.MethodDelete, name, imageDigest("private"))
		if response.Code != http.StatusBadRequest && response.Code != http.StatusNotFound {
			t.Fatalf("%q was not rejected: %d %s", name, response.Code, response.Body)
		}
	}
	request := httptest.NewRequest(http.MethodDelete, "/api/files/photo.jpg?all=true", nil)
	request.Header.Set("If-Match", `"`+imageDigest("private")+`"`)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	if response.Code != http.StatusBadRequest {
		t.Fatal("ambiguous delete query accepted", response.Code)
	}
	for _, path := range []string{outside, filepath.Join(root, "photo.jpg"), filepath.Join(root, "notes.txt")} {
		if got, err := os.ReadFile(path); err != nil || string(got) != "private" {
			t.Fatal("rejected request changed a file", path, err)
		}
	}
}

func TestConcurrentImageDeletesAcknowledgeOnlyOneDeletion(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "photo.jpg"), []byte("image"), 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	results := make(chan int, 2)
	var workers sync.WaitGroup
	for i := 0; i < 2; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			results <- imageRequest(handler, http.MethodDelete, "photo.jpg", imageDigest("image")).Code
		}()
	}
	workers.Wait()
	close(results)
	statuses := map[int]int{}
	for status := range results {
		statuses[status]++
	}
	if statuses[http.StatusOK] != 1 || statuses[http.StatusNotFound] != 1 {
		t.Fatal(statuses)
	}
}

func TestInterruptedImageDeletionRestoresWithoutOverwritingReplacement(t *testing.T) {
	for _, replacement := range []bool{false, true} {
		root := t.TempDir()
		directory, err := os.MkdirTemp(root, imageDeleteStagePrefix)
		if err != nil {
			t.Fatal(err)
		}
		staged := filepath.Join(directory, "photo.jpg")
		if err := os.WriteFile(staged, []byte("original"), 0600); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(root, "photo.jpg")
		if replacement {
			if err := os.WriteFile(path, []byte("new image"), 0600); err != nil {
				t.Fatal(err)
			}
		}
		_ = withFileDownloads(http.NotFoundHandler(), root)
		got, err := os.ReadFile(path)
		want := "original"
		if replacement {
			want = "new image"
		}
		if err != nil || string(got) != want {
			t.Fatal("recovery overwrote or lost image", replacement, string(got), err)
		}
		if replacement {
			if got, err := os.ReadFile(staged); err != nil || string(got) != "original" {
				t.Fatal("conflicting original not preserved", err)
			}
		} else if _, err := os.Lstat(directory); !os.IsNotExist(err) {
			t.Fatal("recovered stage was not cleaned", err)
		}
	}
}

func TestImageVersionRejectsChangedOpenedFile(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.jpg")
	if err := os.WriteFile(path, []byte("image"), 0600); err != nil {
		t.Fatal(err)
	}
	file, info, err := openDownloadableFile(root, "photo.jpg")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	changed := info.ModTime().Add(time.Second)
	if err := os.Chtimes(path, changed, changed); err != nil {
		t.Fatal(err)
	}
	if _, err := imageVersion(file, info); err != errImageChanged {
		t.Fatal("changed file was assigned a stable version", err)
	}
}

func TestFileDownloadRejectsUnsafePathsAndSymlinks(t *testing.T) {
	root := t.TempDir()
	outside := filepath.Join(t.TempDir(), "outside.txt")
	if err := os.WriteFile(outside, []byte("private"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(root, "link.txt")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "folder.txt"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".env", "movie.mp4"} {
		if err := os.WriteFile(filepath.Join(root, name), []byte("private"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	for _, name := range []string{"", "..", "../outside.txt", `a\outside.txt`, ".env", "link.txt", "folder.txt", "movie.mp4", "bad\nname.txt"} {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest("GET", "/api/file-download/"+url.PathEscape(name), nil))
		if response.Code != http.StatusNotFound {
			t.Fatalf("%q returned %d", name, response.Code)
		}
	}
}

func TestFileCatalogAndDownloadReportPermissionFailures(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass filesystem permission bits")
	}
	for _, directoryFailure := range []bool{false, true} {
		name := "unreadable_file"
		if directoryFailure {
			name = "unsearchable_directory"
		}
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			filePath := filepath.Join(root, "photo.png")
			if err := os.WriteFile(filePath, []byte("image"), 0600); err != nil {
				t.Fatal(err)
			}
			if directoryFailure {
				if err := os.Chmod(root, 0400); err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { _ = os.Chmod(root, 0700) })
			} else if err := os.Chmod(filePath, 0000); err != nil {
				t.Fatal(err)
			}
			handler := withFileDownloads(http.NotFoundHandler(), root)
			for _, path := range []string{"/api/files", "/api/file-download/photo.png"} {
				response := httptest.NewRecorder()
				handler.ServeHTTP(response, httptest.NewRequest("GET", path, nil))
				if response.Code != http.StatusInternalServerError {
					t.Fatalf("%s: expected permission failure, got %d %s", path, response.Code, response.Body)
				}
				if strings.Contains(response.Body.String(), root) {
					t.Fatal("filesystem path leaked in error response")
				}
			}
		})
	}
}

func TestEmptyFileCatalogIsArrayAndLegacyRoutingIsPreserved(t *testing.T) {
	root := t.TempDir()
	paths := []string{}
	next := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.URL.Path)
		w.WriteHeader(http.StatusAccepted)
	})
	handler := withFileDownloads(next, root)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, httptest.NewRequest("GET", "/api/files", nil))
	if response.Code != http.StatusOK || strings.TrimSpace(response.Body.String()) != `{"files":[]}` {
		t.Fatal(response.Code, response.Body)
	}
	legacy := []string{"/api/videos", "/api/download/movie.mp4", "/api/upload-file", "/api/stream/movie.mp4"}
	for _, path := range legacy {
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, httptest.NewRequest("GET", path, nil))
		if response.Code != http.StatusAccepted {
			t.Fatal(path, response.Code)
		}
	}
	if !reflect.DeepEqual(paths, legacy) {
		t.Fatal(paths)
	}
}
