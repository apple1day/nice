package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"log"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"
)

// File downloads have their own catalog so older video-only clients never try
// to play pictures, documents or archives. Both catalogs use VIDEO_DIR.
type downloadableFile struct {
	Name        string `json:"name"`
	Size        int64  `json:"size"`
	ContentType string `json:"contentType"`
	DownloadURL string `json:"downloadUrl"`
	Kind        string `json:"kind"`
	// An optional strong content version. Only images may be deleted remotely;
	// ordinary downloads do not need a full-file hash during catalog refresh.
	Version string `json:"version,omitempty"`
}

var errImageChanged = errors.New("image changed while being inspected")

// A strong ETag protects against replacing an image with another of the same
// name and size. Never include atime in this check: reading the file changes it.
func imageVersion(file *os.File, before fs.FileInfo) (string, error) {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	hash := sha256.New()
	count, err := io.Copy(hash, file)
	if err != nil {
		return "", err
	}
	after, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !sameImageSnapshot(before, after) || count != before.Size() {
		return "", errImageChanged
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

func sameImageSnapshot(before, after fs.FileInfo) bool {
	return before.Mode().IsRegular() && after.Mode().IsRegular() &&
		os.SameFile(before, after) && before.Size() == after.Size() &&
		before.ModTime().Equal(after.ModTime())
}

func imageStillAtPath(root, name string, info fs.FileInfo) error {
	current, err := os.Lstat(filepath.Join(root, name))
	if err != nil {
		return err
	}
	if !sameImageSnapshot(info, current) {
		return errImageChanged
	}
	return nil
}

// Only one exact, strong SHA-256 validator is accepted for destructive requests.
// Wildcards, weak ETags, multiple validators and unquoted values are rejected.
func exactImageVersion(header string) (string, bool) {
	if len(header) != 66 || header[0] != '"' || header[65] != '"' {
		return "", false
	}
	version := header[1:65]
	for _, c := range version {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {
			return "", false
		}
	}
	return version, true
}

var imageFileTypes = map[string]string{
	".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
	".gif": "image/gif", ".webp": "image/webp", ".heic": "image/heic",
	".heif": "image/heif", ".bmp": "image/bmp", ".tif": "image/tiff",
	".tiff": "image/tiff", ".avif": "image/avif",
}

func downloadableName(name string) bool {
	if name == "" || len(name) > 255 || !utf8.ValidString(name) || strings.HasPrefix(name, ".") ||
		strings.ContainsAny(name, `/\\`) || filepath.Base(name) != name ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 {
		return false
	}
	_, video := videoExts[strings.ToLower(filepath.Ext(name))]
	return !video
}

func fileKindAndType(name string) (string, string) {
	ext := strings.ToLower(filepath.Ext(name))
	if value, ok := imageFileTypes[ext]; ok {
		return "image", value
	}
	contentType := mime.TypeByExtension(ext)
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	return "file", contentType
}

// Lstat refuses symlinks and special files before Open; SameFile checks the
// opened descriptor still identifies the regular file that was inspected.
func openDownloadableFile(root, name string) (*os.File, fs.FileInfo, error) {
	if !downloadableName(name) {
		return nil, nil, fs.ErrNotExist
	}
	path := filepath.Join(root, name)
	before, err := os.Lstat(path)
	if err != nil {
		return nil, nil, err
	}
	if !before.Mode().IsRegular() {
		return nil, nil, fs.ErrNotExist
	}
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	after, err := file.Stat()
	if err != nil {
		_ = file.Close()
		return nil, nil, err
	}
	if !after.Mode().IsRegular() || !os.SameFile(before, after) {
		_ = file.Close()
		return nil, nil, fs.ErrNotExist
	}
	return file, after, nil
}

func fileCatalog(root string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.Header().Set("Allow", "GET")
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		entries, err := os.ReadDir(root)
		if err != nil {
			writeJSONErr(w, "无法读取文件目录", http.StatusInternalServerError)
			return
		}
		files := make([]downloadableFile, 0)
		for _, entry := range entries {
			name := entry.Name()
			if !downloadableName(name) || !entry.Type().IsRegular() {
				continue
			}
			file, info, err := openDownloadableFile(root, name)
			if err != nil {
				if errors.Is(err, fs.ErrNotExist) {
					continue
				}
				writeJSONErr(w, "无法读取文件，请检查服务端目录和文件权限", http.StatusInternalServerError)
				return
			}
			kind, contentType := fileKindAndType(name)
			version := ""
			if kind == "image" {
				version, err = imageVersion(file, info)
				if err == nil {
					err = imageStillAtPath(root, name, info)
				}
			}
			_ = file.Close()
			if err != nil {
				if errors.Is(err, fs.ErrNotExist) || errors.Is(err, errImageChanged) {
					continue
				}
				writeJSONErr(w, "无法核验图片版本，请检查服务端文件权限", http.StatusInternalServerError)
				return
			}
			files = append(files, downloadableFile{
				Name: name, Size: info.Size(), ContentType: contentType,
				DownloadURL: "/api/file-download/" + url.PathEscape(name), Kind: kind, Version: version,
			})
		}
		sort.Slice(files, func(i, j int) bool { return files[i].Name < files[j].Name })
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(struct {
			Files []downloadableFile `json:"files"`
		}{files})
	})
}

func fileDownload(root string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		// URL.Path has already been decoded once by net/http. Decoding it again
		// would corrupt legitimate names containing literal percent escapes.
		name := strings.TrimPrefix(r.URL.Path, "/api/file-download/")
		file, info, err := openDownloadableFile(root, name)
		if err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				http.Error(w, "文件不存在或不可下载", http.StatusNotFound)
			} else {
				http.Error(w, "无法读取文件，请检查服务端目录和文件权限", http.StatusInternalServerError)
			}
			return
		}
		defer file.Close()
		kind, contentType := fileKindAndType(name)
		if kind == "image" {
			version, err := imageVersion(file, info)
			if err == nil {
				err = imageStillAtPath(root, name, info)
			}
			if err != nil {
				writeJSONErr(w, "图片已变化，请刷新列表后重新下载", http.StatusPreconditionFailed)
				return
			}
			w.Header().Set("ETag", `"`+version+`"`)
			if match := r.Header.Get("If-Match"); match != "" {
				expected, valid := exactImageVersion(match)
				if len(r.Header.Values("If-Match")) != 1 || !valid || expected != version {
					writeJSONErr(w, "图片已变化，请刷新列表后重新下载", http.StatusPreconditionFailed)
					return
				}
			}
		}
		w.Header().Set("Content-Type", contentType)
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cache-Control", "no-cache")
		http.ServeContent(w, r, name, info.ModTime(), file)
	})
}

const imageDeleteStagePrefix = ".nice-image-delete-"

// Link publishes a restored file exclusively. A concurrent replacement at the
// original name is never overwritten; in that case the staged original remains
// available for manual recovery and the deletion reports failure.
func restoreStagedImage(root, directory, name string) error {
	staged := filepath.Join(directory, name)
	if err := os.Link(staged, filepath.Join(root, name)); err != nil {
		return err
	}
	if err := os.Remove(staged); err != nil {
		return err
	}
	return os.Remove(directory)
}

// A crash between staging and unlinking must never silently discard a file.
// Restore interrupted deletions at startup when the original name is available.
func recoverStagedImageDeletes(root string) {
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasPrefix(entry.Name(), imageDeleteStagePrefix) {
			continue
		}
		directory := filepath.Join(root, entry.Name())
		files, err := os.ReadDir(directory)
		if err != nil {
			continue
		}
		if len(files) == 0 {
			_ = os.Remove(directory)
			continue
		}
		if len(files) != 1 || !files[0].Type().IsRegular() || !downloadableName(files[0].Name()) {
			log.Printf("[IMAGE DELETE] 保留异常删除暂存目录: %s", directory)
			continue
		}
		name := files[0].Name()
		if kind, _ := fileKindAndType(name); kind != "image" {
			continue
		}
		if err := restoreStagedImage(root, directory, name); err != nil {
			log.Printf("[IMAGE DELETE] 已保留待恢复图片: %s (%v)", filepath.Join(directory, name), err)
		}
	}
}

// The caller holds the delete-handler mutex, so two API deletions cannot race.
// External writers may still replace the pathname: stage it atomically, then
// verify the exact staged file before unlinking, rather than check-then-Remove.
func removeVersionedImage(root, name, expected string) error {
	file, info, err := openDownloadableFile(root, name)
	if err != nil {
		return err
	}
	defer file.Close()
	version, err := imageVersion(file, info)
	if err != nil {
		return err
	}
	if version != expected {
		return errImageChanged
	}
	if err := imageStillAtPath(root, name, info); err != nil {
		return err
	}
	directory, err := os.MkdirTemp(root, imageDeleteStagePrefix)
	if err != nil {
		return err
	}
	staged := filepath.Join(directory, name)
	if err := os.Rename(filepath.Join(root, name), staged); err != nil {
		_ = os.Remove(directory)
		return err
	}
	restore := func(cause error) error {
		if err := restoreStagedImage(root, directory, name); err != nil {
			log.Printf("[IMAGE DELETE] 删除中止，已保留原图片: %s (%v)", staged, err)
			return errors.New("图片在删除时变化，已保留在服务端 .nice-image-delete-* 暂存目录，请核对并恢复")
		}
		return cause
	}
	current, err := os.Lstat(staged)
	if err != nil {
		return restore(err)
	}
	if !sameImageSnapshot(info, current) {
		return restore(errImageChanged)
	}
	// Verify content again after the rename. The open descriptor and staged path
	// still identify the authorized payload, including same-size replacements.
	version, err = imageVersion(file, info)
	if err != nil {
		return restore(err)
	}
	if version != expected {
		return restore(errImageChanged)
	}
	if err := os.Remove(staged); err != nil {
		return restore(err)
	}
	_ = os.Remove(directory)
	return nil
}

func imageDelete(root string) http.Handler {
	var mu sync.Mutex
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if r.Method != http.MethodDelete {
			w.Header().Set("Allow", "DELETE")
			writeJSONErr(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		name := strings.TrimPrefix(r.URL.Path, "/api/files/")
		kind, _ := fileKindAndType(name)
		if !downloadableName(name) || kind != "image" || r.URL.RawQuery != "" {
			writeJSONErr(w, "仅支持按名称删除已下载的图片", http.StatusBadRequest)
			return
		}
		if r.Header.Get("If-Match") == "" {
			writeJSONErr(w, "删除图片需要已下载版本，请更新 App 并重新下载图片", http.StatusPreconditionRequired)
			return
		}
		expected, valid := exactImageVersion(r.Header.Get("If-Match"))
		if len(r.Header.Values("If-Match")) != 1 || !valid {
			writeJSONErr(w, "图片版本无效，请刷新列表并重新下载", http.StatusPreconditionFailed)
			return
		}
		mu.Lock()
		err := removeVersionedImage(root, name, expected)
		mu.Unlock()
		if err != nil {
			switch {
			case errors.Is(err, fs.ErrNotExist):
				writeJSONErr(w, "图片不存在", http.StatusNotFound)
			case errors.Is(err, errImageChanged):
				writeJSONErr(w, "远程图片已变化，未删除；请刷新列表并重新下载", http.StatusPreconditionFailed)
			default:
				log.Printf("[IMAGE DELETE] 删除失败 %q: %v", name, err)
				writeJSONErr(w, "图片删除失败，文件已保留；请检查服务端权限及 .nice-image-delete-* 暂存目录", http.StatusInternalServerError)
			}
			return
		}
		writeJSON(w, map[string]string{"deleted": name})
	})
}

func withFileDownloads(next http.Handler, root string) http.Handler {
	recoverStagedImageDeletes(root)
	catalog, download, deleteImage := fileCatalog(root), fileDownload(root), imageDelete(root)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/api/files":
			catalog.ServeHTTP(w, r)
		case strings.HasPrefix(r.URL.Path, "/api/files/"):
			deleteImage.ServeHTTP(w, r)
		case strings.HasPrefix(r.URL.Path, "/api/file-download/"):
			download.ServeHTTP(w, r)
		default:
			next.ServeHTTP(w, r)
		}
	})
}
