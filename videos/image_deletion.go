package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

const imageDeletionBodyLimit int64 = 1024

var errImageChanged = errors.New("image changed while being checked")

type imageDeletionProof struct {
	Size   int64
	SHA256 string
}

func imageDeletionName(name string) bool {
	if !downloadableName(name) {
		return false
	}
	_, image := imageFileTypes[strings.ToLower(filepath.Ext(name))]
	return image
}

// Decode exact, required keys. json.Unmarshal into a struct would silently
// accept duplicate keys, null numeric values and case-insensitive field names.
func decodeImageDeletionProof(data []byte) (imageDeletionProof, error) {
	var proof imageDeletionProof
	decoder := json.NewDecoder(bytes.NewReader(data))
	start, err := decoder.Token()
	if err != nil || start != json.Delim('{') {
		return proof, errors.New("expected an object")
	}
	seen := make(map[string]bool, 2)
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			return proof, err
		}
		key, ok := token.(string)
		if !ok || seen[key] {
			return proof, errors.New("duplicate or invalid field")
		}
		seen[key] = true
		switch key {
		case "size":
			var value *int64
			if err := decoder.Decode(&value); err != nil || value == nil || *value < 0 {
				return proof, errors.New("size must be a nonnegative int64")
			}
			proof.Size = *value
		case "sha256":
			var value *string
			if err := decoder.Decode(&value); err != nil || value == nil || len(*value) != 64 {
				return proof, errors.New("sha256 must contain 64 lowercase hex digits")
			}
			for _, char := range *value {
				if !(char >= '0' && char <= '9' || char >= 'a' && char <= 'f') {
					return proof, errors.New("sha256 must contain 64 lowercase hex digits")
				}
			}
			proof.SHA256 = *value
		default:
			return proof, errors.New("unknown field")
		}
	}
	end, err := decoder.Token()
	if err != nil || end != json.Delim('}') || !seen["size"] || !seen["sha256"] {
		return proof, errors.New("size and sha256 are required")
	}
	var trailing any
	if err := decoder.Decode(&trailing); err != io.EOF {
		return proof, errors.New("unexpected content after object")
	}
	return proof, nil
}

func sameImageSnapshot(first, current fs.FileInfo) bool {
	return first != nil && current != nil && first.Mode().IsRegular() && current.Mode().IsRegular() &&
		os.SameFile(first, current) && first.Size() == current.Size() &&
		first.ModTime().Equal(current.ModTime()) && first.Mode() == current.Mode()
}

// Read the already-open file in bounded chunks. Stop after an unexpected extra
// chunk rather than following a file that another process keeps extending.
func imageDigest(ctx context.Context, file io.Reader, expectedSize int64) (string, error) {
	hash := sha256.New()
	buffer := make([]byte, 64*1024)
	var count int64
	for {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		n, err := file.Read(buffer)
		if int64(n) > expectedSize-count {
			return "", errImageChanged
		}
		count += int64(n)
		_, _ = hash.Write(buffer[:n])
		if err == io.EOF {
			break
		}
		if err != nil {
			return "", err
		}
	}
	if count != expectedSize {
		return "", errImageChanged
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

func imageDeletion(root string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if r.Method != http.MethodDelete {
			w.Header().Set("Allow", "DELETE")
			writeJSONErr(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		// net/http has decoded URL.Path exactly once. In particular, a filename
		// containing literal %2F must not be decoded again into a path separator.
		name := strings.TrimPrefix(r.URL.Path, "/api/images/")
		if !strings.HasPrefix(r.URL.Path, "/api/images/") || !imageDeletionName(name) {
			writeJSONErr(w, "图片不存在或不可删除", http.StatusNotFound)
			return
		}
		if r.URL.RawQuery != "" || r.URL.ForceQuery {
			writeJSONErr(w, "图片删除地址不能包含查询参数，请编码完整文件名", http.StatusBadRequest)
			return
		}
		mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if err != nil || mediaType != "application/json" || r.Header.Get("Content-Encoding") != "" {
			writeJSONErr(w, "请使用未压缩的 application/json 请求体", http.StatusUnsupportedMediaType)
			return
		}
		if r.ContentLength > imageDeletionBodyLimit {
			writeJSONErr(w, "图片删除请求体过大", http.StatusRequestEntityTooLarge)
			return
		}
		if r.Body == nil {
			writeJSONErr(w, "缺少图片大小和 SHA-256 校验信息", http.StatusBadRequest)
			return
		}
		body := http.MaxBytesReader(w, r.Body, imageDeletionBodyLimit)
		defer body.Close()
		data, err := io.ReadAll(body)
		if err != nil {
			var tooLarge *http.MaxBytesError
			if errors.As(err, &tooLarge) {
				writeJSONErr(w, "图片删除请求体过大", http.StatusRequestEntityTooLarge)
			} else {
				writeJSONErr(w, "图片删除请求不完整，未删除文件", http.StatusBadRequest)
			}
			return
		}
		proof, err := decodeImageDeletionProof(data)
		if err != nil {
			writeJSONErr(w, "请提供 size 和小写 SHA-256，且只发送一个完整 JSON 对象", http.StatusBadRequest)
			return
		}

		// Pin the configured directory while inspecting and removing its entry.
		// Root also prevents a raced symlink from escaping that directory tree.
		directory, err := os.OpenRoot(root)
		if err != nil {
			writeJSONErr(w, "无法读取图片目录", http.StatusInternalServerError)
			return
		}
		defer directory.Close()
		before, err := directory.Lstat(name)
		if err != nil {
			imageDeletionReadError(w, err)
			return
		}
		if !before.Mode().IsRegular() {
			writeJSONErr(w, "图片不存在或不可删除", http.StatusNotFound)
			return
		}
		file, err := directory.Open(name)
		if err != nil {
			imageDeletionReadError(w, err)
			return
		}
		defer file.Close()
		opened, err := file.Stat()
		if err != nil {
			imageDeletionReadError(w, err)
			return
		}
		current, pathErr := directory.Lstat(name)
		if pathErr != nil || !sameImageSnapshot(before, opened) || !sameImageSnapshot(opened, current) {
			writeJSONErr(w, "服务器图片已变化，请重新下载后再试", http.StatusConflict)
			return
		}
		if opened.Size() != proof.Size {
			writeJSONErr(w, "服务器图片大小与本地副本不一致，未删除", http.StatusPreconditionFailed)
			return
		}
		digest, err := imageDigest(r.Context(), file, proof.Size)
		if err != nil {
			switch {
			case errors.Is(err, errImageChanged):
				writeJSONErr(w, "服务器图片在校验时发生变化，未删除", http.StatusConflict)
			case r.Context().Err() != nil:
				writeJSONErr(w, "请求已取消或超时，未删除图片", http.StatusRequestTimeout)
			default:
				writeJSONErr(w, "读取服务器图片失败，未删除", http.StatusInternalServerError)
			}
			return
		}
		after, statErr := file.Stat()
		current, pathErr = directory.Lstat(name)
		if statErr != nil || pathErr != nil || !sameImageSnapshot(opened, after) || !sameImageSnapshot(after, current) {
			writeJSONErr(w, "服务器图片在校验时发生变化，未删除", http.StatusConflict)
			return
		}
		if digest != proof.SHA256 {
			writeJSONErr(w, "服务器图片内容与本地副本不一致，未删除", http.StatusPreconditionFailed)
			return
		}
		if r.Context().Err() != nil {
			writeJSONErr(w, "请求已取消或超时，未删除图片", http.StatusRequestTimeout)
			return
		}
		// Check the path again immediately before removing it. This catches normal
		// replacements, but cannot lock out a hostile external writer between
		// this final Lstat and Remove. The service assumes a trusted VIDEO_DIR.
		current, err = directory.Lstat(name)
		if err != nil || !sameImageSnapshot(after, current) {
			writeJSONErr(w, "服务器图片已变化，未删除", http.StatusConflict)
			return
		}
		if err = directory.Remove(name); err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				writeJSONErr(w, "服务器图片已变化，未删除", http.StatusConflict)
			} else {
				writeJSONErr(w, "无法删除服务器图片，请检查文件权限", http.StatusInternalServerError)
			}
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
}

func imageDeletionReadError(w http.ResponseWriter, err error) {
	if errors.Is(err, fs.ErrNotExist) {
		writeJSONErr(w, "图片不存在或不可删除", http.StatusNotFound)
	} else {
		writeJSONErr(w, "无法读取服务器图片，请检查文件权限", http.StatusInternalServerError)
	}
}
