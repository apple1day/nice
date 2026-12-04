package main

import (
	"encoding/json"
	"mime"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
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
	}
}

func TestFileDownloadHeadRangeAndNoRemoteDelete(t *testing.T) {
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
