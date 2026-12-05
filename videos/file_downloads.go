package main

import (
	"encoding/json"
	"errors"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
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
}

var imageFileTypes = map[string]string{
	".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png",
	".gif": "image/gif", ".webp": "image/webp", ".heic": "image/heic",
	".heif": "image/heif", ".bmp": "image/bmp", ".tif": "image/tiff",
	".tiff": "image/tiff", ".avif": "image/avif",
}

func downloadableName(name string) bool {
	if name == "" || !utf8.ValidString(name) || strings.HasPrefix(name, ".") ||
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
			_ = file.Close()
			kind, contentType := fileKindAndType(name)
			files = append(files, downloadableFile{
				Name: name, Size: info.Size(), ContentType: contentType,
				DownloadURL: "/api/file-download/" + url.PathEscape(name), Kind: kind,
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
		_, contentType := fileKindAndType(name)
		w.Header().Set("Content-Type", contentType)
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cache-Control", "no-cache")
		http.ServeContent(w, r, name, info.ModTime(), file)
	})
}

func withFileDownloads(next http.Handler, root string) http.Handler {
	catalog, download := fileCatalog(root), fileDownload(root)
	deleteImage := imageDeletion(root)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/api/files":
			catalog.ServeHTTP(w, r)
		case strings.HasPrefix(r.URL.Path, "/api/file-download/"):
			download.ServeHTTP(w, r)
		case r.URL.Path == "/api/images" || strings.HasPrefix(r.URL.Path, "/api/images/"):
			// Handle these paths before ServeMux can clean or redirect them.
			deleteImage.ServeHTTP(w, r)
		default:
			next.ServeHTTP(w, r)
		}
	})
}
