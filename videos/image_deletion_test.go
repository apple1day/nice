package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func imageProofBody(contents []byte) string {
	digest := sha256.Sum256(contents)
	data, _ := json.Marshal(map[string]any{"size": len(contents), "sha256": hex.EncodeToString(digest[:])})
	return string(data)
}

func imageDeleteRequest(path, body string) *http.Request {
	request := httptest.NewRequest(http.MethodDelete, path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	return request
}

func imageDeleteResponse(handler http.Handler, request *http.Request) *httptest.ResponseRecorder {
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	return response
}

func expectImagePreserved(t *testing.T, path string, expected []byte) {
	t.Helper()
	actual, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(actual, expected) {
		t.Fatalf("image was changed: %s, %v", path, err)
	}
}

func TestImageDeletionRoundTripUsesExactDownloadedBytes(t *testing.T) {
	root := t.TempDir()
	contents := bytes.Repeat([]byte("image content\x00\xff"), 10_000)
	names := []string{"照片 +%#?.JPG", "name%2Fpart.png", "家庭👩‍👩‍👧‍👦.webp"}
	for _, name := range append(names, "keep.png", "movie.mp4", "notes.pdf") {
		if err := os.WriteFile(filepath.Join(root, name), contents, 0600); err != nil {
			t.Fatal(err)
		}
	}
	server := httptest.NewServer(withFileDownloads(http.NotFoundHandler(), root))
	defer server.Close()
	client := server.Client()
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		t.Error("image endpoint must not redirect")
		return http.ErrUseLastResponse
	}
	for _, name := range names {
		t.Run(name, func(t *testing.T) {
			response, err := client.Get(server.URL + "/api/file-download/" + url.PathEscape(name))
			if err != nil {
				t.Fatal(err)
			}
			downloaded, err := io.ReadAll(response.Body)
			_ = response.Body.Close()
			if err != nil || response.StatusCode != http.StatusOK || !bytes.Equal(downloaded, contents) {
				t.Fatalf("download failed: %d, %v", response.StatusCode, err)
			}
			request, err := http.NewRequest(http.MethodDelete, server.URL+"/api/images/"+url.PathEscape(name),
				strings.NewReader(imageProofBody(downloaded)))
			if err != nil {
				t.Fatal(err)
			}
			request.Header.Set("Content-Type", "application/json; charset=utf-8")
			response, err = client.Do(request)
			if err != nil {
				t.Fatal(err)
			}
			body, _ := io.ReadAll(response.Body)
			_ = response.Body.Close()
			if response.StatusCode != http.StatusNoContent || len(body) != 0 {
				t.Fatalf("delete returned %d %s", response.StatusCode, body)
			}
			if _, err := os.Lstat(filepath.Join(root, name)); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("selected image still exists: %v", err)
			}
		})
	}
	for _, name := range []string{"keep.png", "movie.mp4", "notes.pdf"} {
		expectImagePreserved(t, filepath.Join(root, name), contents)
	}
}

func TestImageDeletionMissingOrMismatchedContentKeepsOriginal(t *testing.T) {
	root := t.TempDir()
	contents := []byte("original image")
	path := filepath.Join(root, "photo.png")
	if err := os.WriteFile(path, contents, 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	for _, body := range []string{imageProofBody([]byte("short")), imageProofBody([]byte("replaced image"))} {
		response := imageDeleteResponse(handler, imageDeleteRequest("/api/images/photo.png", body))
		if response.Code != http.StatusPreconditionFailed {
			t.Fatalf("expected mismatch refusal, got %d %s", response.Code, response.Body)
		}
		expectImagePreserved(t, path, contents)
	}
	response := imageDeleteResponse(handler, imageDeleteRequest("/api/images/missing.png", imageProofBody(contents)))
	if response.Code != http.StatusNotFound {
		t.Fatal(response.Code, response.Body)
	}
	// A replacement with the same name and byte count still needs its new hash.
	replacement := []byte("replaced image")
	if len(replacement) != len(contents) {
		t.Fatal("fixture must preserve size")
	}
	if err := os.WriteFile(path, replacement, 0600); err != nil {
		t.Fatal(err)
	}
	response = imageDeleteResponse(handler, imageDeleteRequest("/api/images/photo.png", imageProofBody(contents)))
	if response.Code != http.StatusPreconditionFailed {
		t.Fatal(response.Code, response.Body)
	}
	expectImagePreserved(t, path, replacement)
}

func TestImageDeletionRejectsMalformedOrAmbiguousProof(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.png")
	contents := []byte("image")
	if err := os.WriteFile(path, contents, 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	hex := strings.Repeat("a", 64)
	bodies := []string{
		"", "null", "[]", "{}", `{"size":5}`, `{"sha256":"` + hex + `"}`,
		`{"size":null,"sha256":"` + hex + `"}`,
		`{"size":-1,"sha256":"` + hex + `"}`,
		`{"size":"5","sha256":"` + hex + `"}`,
		`{"size":5.0,"sha256":"` + hex + `"}`,
		`{"size":9223372036854775808,"sha256":"` + hex + `"}`,
		`{"size":5,"sha256":null}`,
		`{"size":5,"sha256":"` + strings.ToUpper(hex) + `"}`,
		`{"size":5,"sha256":"` + strings.Repeat("g", 64) + `"}`,
		`{"size":5,"sha256":"abcd"}`,
		`{"size":5,"sha256":"` + hex + `","extra":true}`,
		`{"size":5,"size":5,"sha256":"` + hex + `"}`,
		`{"size":5,"sha256":"` + hex + `","sha256":"` + hex + `"}`,
		`{"Size":5,"sha256":"` + hex + `"}`,
		`{"size":5,"sha256":"` + hex + `"`,
		imageProofBody(contents) + " {}", imageProofBody(contents) + " trailing",
	}
	for _, body := range bodies {
		t.Run(body, func(t *testing.T) {
			response := imageDeleteResponse(handler, imageDeleteRequest("/api/images/photo.png", body))
			if response.Code != http.StatusBadRequest {
				t.Fatalf("expected malformed proof refusal, got %d %s", response.Code, response.Body)
			}
			expectImagePreserved(t, path, contents)
		})
	}
	for _, unknownLength := range []bool{false, true} {
		request := imageDeleteRequest("/api/images/photo.png", imageProofBody(contents)+strings.Repeat(" ", int(imageDeletionBodyLimit)))
		if unknownLength {
			request.ContentLength = -1
		}
		response := imageDeleteResponse(handler, request)
		if response.Code != http.StatusRequestEntityTooLarge {
			t.Fatal(response.Code, response.Body)
		}
		expectImagePreserved(t, path, contents)
	}
}

type interruptedImageBody struct{ sent bool }

func (body *interruptedImageBody) Read(data []byte) (int, error) {
	if body.sent {
		return 0, io.ErrUnexpectedEOF
	}
	body.sent = true
	return copy(data, `{"size":5,"sha256":"`), nil
}

func (*interruptedImageBody) Close() error { return nil }

func TestImageDeletionTruncatedBodyAndCancellationKeepOriginal(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.png")
	contents := []byte("image")
	if err := os.WriteFile(path, contents, 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	request := imageDeleteRequest("/api/images/photo.png", "")
	request.Body = &interruptedImageBody{}
	request.ContentLength = 95
	response := imageDeleteResponse(handler, request)
	if response.Code != http.StatusBadRequest {
		t.Fatal(response.Code, response.Body)
	}
	expectImagePreserved(t, path, contents)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	request = imageDeleteRequest("/api/images/photo.png", imageProofBody(contents)).WithContext(ctx)
	response = imageDeleteResponse(handler, request)
	if response.Code != http.StatusRequestTimeout {
		t.Fatal(response.Code, response.Body)
	}
	expectImagePreserved(t, path, contents)
}

func TestImageDeletionRejectsMethodMediaTypeAndQuery(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.png")
	contents := []byte("image")
	if err := os.WriteFile(path, contents, 0600); err != nil {
		t.Fatal(err)
	}
	handler := withFileDownloads(http.NotFoundHandler(), root)
	for _, method := range []string{http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut} {
		request := imageDeleteRequest("/api/images/photo.png", imageProofBody(contents))
		request.Method = method
		response := imageDeleteResponse(handler, request)
		if response.Code != http.StatusMethodNotAllowed || response.Header().Get("Allow") != "DELETE" {
			t.Fatal(response.Code, response.Header(), response.Body)
		}
	}
	for _, contentType := range []string{"", "text/plain", "application/octet-stream"} {
		request := imageDeleteRequest("/api/images/photo.png", imageProofBody(contents))
		request.Header.Set("Content-Type", contentType)
		response := imageDeleteResponse(handler, request)
		if response.Code != http.StatusUnsupportedMediaType {
			t.Fatal(response.Code, response.Body)
		}
	}
	request := imageDeleteRequest("/api/images/photo.png", imageProofBody(contents))
	request.Header.Set("Content-Encoding", "gzip")
	if response := imageDeleteResponse(handler, request); response.Code != http.StatusUnsupportedMediaType {
		t.Fatal(response.Code, response.Body)
	}
	for _, suffix := range []string{"?", "?name=other.png"} {
		response := imageDeleteResponse(handler, imageDeleteRequest("/api/images/photo.png"+suffix, imageProofBody(contents)))
		if response.Code != http.StatusBadRequest {
			t.Fatal(response.Code, response.Body)
		}
	}
	expectImagePreserved(t, path, contents)
}

func TestImageDeletionRejectsOtherKindsUnsafePathsAndSymlinksWithoutRedirect(t *testing.T) {
	root := t.TempDir()
	outside := filepath.Join(t.TempDir(), "outside.png")
	contents := []byte("private image")
	if err := os.WriteFile(outside, contents, 0600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{".hidden.png", "movie.mp4", "notes.pdf", "drawing.svg"} {
		if err := os.WriteFile(filepath.Join(root, name), contents, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(outside, filepath.Join(root, "link.png")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(root, "folder.png"), 0700); err != nil {
		t.Fatal(err)
	}
	// The production wrapper must reject the request before ServeMux can
	// canonicalize dot/duplicate-slash paths and redirect a deletion request.
	handler := withFileDownloads(http.NewServeMux(), root)
	for _, name := range []string{"", "..", "../outside.png", "nested/photo.png", `a\outside.png`,
		".hidden.png", "movie.mp4", "notes.pdf", "drawing.svg", "link.png", "folder.png", "bad\nname.png"} {
		response := imageDeleteResponse(handler, imageDeleteRequest("/api/images/"+url.PathEscape(name), imageProofBody(contents)))
		if response.Code != http.StatusNotFound || response.Header().Get("Location") != "" {
			t.Fatalf("%q: %d %v %s", name, response.Code, response.Header(), response.Body)
		}
	}
	for _, path := range []string{"/api/images", "/api/images//outside.png", "/api/images/../outside.png"} {
		response := imageDeleteResponse(handler, imageDeleteRequest(path, imageProofBody(contents)))
		if response.Code != http.StatusNotFound || response.Header().Get("Location") != "" {
			t.Fatal(path, response.Code, response.Header())
		}
	}
	for _, name := range []string{".hidden.png", "movie.mp4", "notes.pdf", "drawing.svg"} {
		expectImagePreserved(t, filepath.Join(root, name), contents)
	}
	expectImagePreserved(t, outside, contents)
	if info, err := os.Lstat(filepath.Join(root, "link.png")); err != nil || info.Mode()&os.ModeSymlink == 0 {
		t.Fatal("symlink was removed or modified", err)
	}
}

func TestImageSnapshotDetectsSameSizeReplacementAndMetadataChanges(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "photo.png")
	if err := os.WriteFile(path, []byte("image"), 0600); err != nil {
		t.Fatal(err)
	}
	before, err := os.Lstat(path)
	if err != nil {
		t.Fatal(err)
	}
	changedTime := before.ModTime().Add(time.Second)
	if err := os.Chtimes(path, changedTime, changedTime); err != nil {
		t.Fatal(err)
	}
	current, _ := os.Lstat(path)
	if sameImageSnapshot(before, current) {
		t.Fatal("changed metadata was accepted")
	}
	temporary := filepath.Join(root, "replacement.png")
	if err := os.WriteFile(temporary, []byte("other"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(temporary, path); err != nil {
		t.Fatal(err)
	}
	current, _ = os.Lstat(path)
	if sameImageSnapshot(before, current) {
		t.Fatal("same-sized replacement was accepted")
	}
}

func TestImageDigestRejectsShrinkingOrGrowingInput(t *testing.T) {
	for _, length := range []int64{2, 4} {
		if _, err := imageDigest(context.Background(), strings.NewReader("abc"), length); !errors.Is(err, errImageChanged) {
			t.Fatalf("size %d: %v", length, err)
		}
	}
}
