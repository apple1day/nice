package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"unicode"
	"unicode/utf8"
)

var errVideoChanged = errors.New("video changed while being inspected")

// A video version identifies a filesystem generation, not a content digest.
// Including inode and ctime detects atomic replacement and in-place rewrites
// even if a writer preserves the filename, byte count and mtime. Listing a
// directory must not read many gigabytes of video content to produce validators.
func videoVersion(root, name string, info fs.FileInfo) (string, error) {
	lock := videoVersionLock(root, name)
	lock.RLock()
	defer lock.RUnlock()
	generation, err := rawVideoVersion(root, name, info)
	if err != nil {
		return "", err
	}
	if version := videoRecoveryAlias(root, name, generation); version != "" {
		return version, nil
	}
	return generation, nil
}

func rawVideoVersion(root, name string, info fs.FileInfo) (string, error) {
	identity, err := videoFileIdentity(info)
	if err != nil {
		return "", err
	}
	absolute, err := filepath.Abs(root)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256([]byte(fmt.Sprintf("nice-video-generation-v1\n%s\n%s\n%s\n%d\n%d\n",
		absolute, name, identity, info.Size(), info.ModTime().UnixNano())))
	return hex.EncodeToString(digest[:]), nil
}

func validVideoName(name string) bool {
	if name == "" || len(name) > 255 || !utf8.ValidString(name) || strings.HasPrefix(name, ".") ||
		strings.ContainsAny(name, `/\\`) || filepath.Base(name) != name ||
		strings.IndexFunc(name, unicode.IsControl) >= 0 {
		return false
	}
	_, ok := videoExts[strings.ToLower(filepath.Ext(name))]
	return ok
}

func sameVideoSnapshot(before, after fs.FileInfo) bool {
	if !sameImageSnapshot(before, after) {
		return false
	}
	a, errA := videoFileIdentity(before)
	b, errB := videoFileIdentity(after)
	return errA == nil && errB == nil && a == b
}

func openVersionedVideo(root, name string) (*os.File, fs.FileInfo, error) {
	if !validVideoName(name) {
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
	if err != nil || !sameVideoSnapshot(before, after) {
		_ = file.Close()
		if err != nil {
			return nil, nil, err
		}
		return nil, nil, errVideoChanged
	}
	return file, after, nil
}

func videoStillAtPath(root, name string, info fs.FileInfo) error {
	current, err := os.Lstat(filepath.Join(root, name))
	if err != nil {
		return err
	}
	if !sameVideoSnapshot(info, current) {
		return errVideoChanged
	}
	return nil
}

func serveVersionedVideoDownload(w http.ResponseWriter, r *http.Request, root string) {
	w.Header().Set("X-Nice-Video-Version", "1")
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		writeJSONErr(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	verifyHeaders, verifyRequested := r.Header["X-Nice-Video-Verify"]
	if verifyRequested && (len(verifyHeaders) != 1 || verifyHeaders[0] != "sha256" || r.Method != http.MethodHead ||
		len(r.Header.Values("Range")) != 0 || len(r.Header.Values("If-Range")) != 0) {
		writeJSONErr(w, "完整视频摘要仅支持不带 Range 的 HEAD sha256 核验", http.StatusBadRequest)
		return
	}
	if verifyRequested && r.Header.Get("If-Match") == "" {
		writeJSONErr(w, "核验视频内容需要明确的已下载版本", http.StatusPreconditionRequired)
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/api/download/")
	file, info, err := openVersionedVideo(root, name)
	if err != nil {
		writeVideoVersionError(w, name, err)
		return
	}
	defer file.Close()
	version, err := videoVersion(root, name, info)
	if err == nil {
		err = videoStillAtPath(root, name, info)
	}
	if err != nil {
		writeVideoVersionError(w, name, err)
		return
	}
	w.Header().Set("ETag", `"`+version+`"`)
	if headers, present := r.Header["If-Match"]; present {
		expected, valid := exactImageVersion(r.Header.Get("If-Match"))
		if len(headers) != 1 || !valid || expected != version {
			writeJSONErr(w, "远程视频已变化，请刷新列表后重新下载", http.StatusPreconditionFailed)
			return
		}
	}
	if verifyRequested {
		digest, err := videoContentProof(r.Context(), root, name, file, info, version, nil)
		if err != nil {
			writeVideoVersionError(w, name, err)
			return
		}
		w.Header().Set("X-Nice-Video-SHA256", digest)
	}
	w.Header().Set("Content-Type", contentTypeOf(name))
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-cache")
	if r.Method == http.MethodGet {
		markDownloaded(name)
	}
	http.ServeContent(w, r, name, info.ModTime(), file)
}

// The optional full-file proof is for clients whose public download directory
// cannot prove provenance from a post-download stat alone. Ordinary listing,
// GET and HEAD remain metadata-only. The hook permits deterministic race tests.
func videoContentProof(ctx context.Context, root, name string, file *os.File, before fs.FileInfo,
	expected string, afterDigest func()) (string, error) {
	version, err := videoVersion(root, name, before)
	if err != nil {
		return "", err
	}
	if version != expected {
		return "", errVideoChanged
	}
	digest, err := videoContentDigest(ctx, file, before)
	if err != nil {
		return "", err
	}
	if afterDigest != nil {
		afterDigest()
	}
	after, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !sameVideoSnapshot(before, after) {
		return "", errVideoChanged
	}
	if err := videoStillAtPath(root, name, before); err != nil {
		return "", err
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	return digest, nil
}

// Full content hashes are restricted to explicit cleanup verification. A generation check
// brackets each read so a rewrite with a restored mtime cannot be authorized.
func videoContentDigest(ctx context.Context, file *os.File, before fs.FileInfo) (string, error) {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	hash := sha256.New()
	count, err := io.CopyBuffer(hash, videoDigestReader{ctx, file}, make([]byte, 256*1024))
	if err != nil {
		return "", err
	}
	after, err := file.Stat()
	if err != nil {
		return "", err
	}
	if count != before.Size() || !sameVideoSnapshot(before, after) {
		return "", errVideoChanged
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

type videoDigestReader struct {
	ctx  context.Context
	file *os.File
}

func (r videoDigestReader) Read(bytes []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.file.Read(bytes)
}

const videoDeleteStagePrefix = ".nice-video-delete-"

type videoDeleteHooks struct {
	beforeStage func()
	afterStage  func()
	recovery    videoRecoveryHooks
}

func removeVersionedVideo(root, name, expected string) error {
	return removeVersionedVideoWithHooks(context.Background(), root, name, expected, videoDeleteHooks{})
}

// Stage before unlinking so a pathname replacement is never deleted by a
// check-then-Remove race. Rename itself changes ctime: compare the exact inode
// and content before and after it, and preserve any unverified staged payload.
func removeVersionedVideoWithHooks(ctx context.Context, root, name, expected string, hooks videoDeleteHooks) error {
	file, info, err := openVersionedVideo(root, name)
	if err != nil {
		return err
	}
	defer file.Close()
	version, err := videoVersion(root, name, info)
	if err != nil {
		return err
	}
	if version != expected {
		return errVideoChanged
	}
	digest, err := videoContentDigest(ctx, file, info)
	if err != nil {
		return err
	}
	if err := videoStillAtPath(root, name, info); err != nil {
		return err
	}
	directory, err := os.MkdirTemp(root, videoDeleteStagePrefix)
	if err != nil {
		return err
	}
	recovery, err := newVideoDeleteRecovery(root, name, expected, digest, info)
	if err == nil {
		err = writeVideoState(filepath.Join(directory, videoRecoveryFile), recovery)
	}
	if err == nil {
		err = syncVideoDirectory(root)
	}
	if err != nil {
		_ = removeVideoDeleteJournal(directory)
		return err
	}
	staged := filepath.Join(directory, name)
	if hooks.beforeStage != nil {
		hooks.beforeStage()
	}
	if err := ctx.Err(); err != nil {
		_ = removeVideoDeleteJournal(directory)
		return err
	}
	if err := os.Rename(filepath.Join(root, name), staged); err != nil {
		_ = removeVideoDeleteJournal(directory)
		return err
	}
	restore := func(cause error) error {
		if err := restoreStagedVideo(root, directory, name, &recovery, hooks.recovery); err != nil {
			log.Printf("[VIDEO DELETE] 删除中止，视频或恢复记录已保留；请检查 %s 及 %s，修复存储问题后重启恢复 (%v)", filepath.Join(root, name), directory, err)
			return fmt.Errorf("%w: 视频或恢复记录已保留，请检查原文件及服务端 %s，修复存储问题后重启恢复", cause, directory)
		}
		return cause
	}
	if hooks.afterStage != nil {
		hooks.afterStage()
	}
	if err := syncVideoDirectory(directory); err != nil {
		return restore(err)
	}
	if err := syncVideoDirectory(root); err != nil {
		return restore(err)
	}
	current, err := os.Lstat(staged)
	if err != nil {
		return restore(err)
	}
	if !sameImageSnapshot(info, current) {
		return restore(errVideoChanged)
	}
	stagedDigest, err := videoContentDigest(ctx, file, current)
	if err != nil {
		return restore(err)
	}
	if stagedDigest != digest {
		return restore(errVideoChanged)
	}
	if err := videoStillAtPath(directory, name, current); err != nil {
		return restore(err)
	}
	if err := ctx.Err(); err != nil {
		return restore(err)
	}
	if err := os.Remove(staged); err != nil {
		return restore(err)
	}
	if err := removeVideoDeleteJournal(directory); err != nil {
		log.Printf("[VIDEO DELETE] 视频已删除，恢复日志待清理: %s (%v)", directory, err)
	}
	return nil
}

func recoverStagedVideoDeletes(root string) {
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasPrefix(entry.Name(), videoDeleteStagePrefix) {
			continue
		}
		directory := filepath.Join(root, entry.Name())
		if err := recoverVideoDeleteDirectory(root, directory); err != nil {
			log.Printf("[VIDEO DELETE] 已保留待恢复视频或日志: %s (%v)", directory, err)
		}
	}
}

func writeVideoVersionError(w http.ResponseWriter, name string, err error) {
	switch {
	case errors.Is(err, fs.ErrNotExist):
		writeJSONErr(w, "视频不存在或不是普通视频文件", http.StatusNotFound)
	case errors.Is(err, errVideoChanged):
		writeJSONErr(w, "远程视频已变化，未删除；请刷新列表并重新下载。若有同名冲突，请检查服务端 .nice-video-delete-* 暂存目录", http.StatusPreconditionFailed)
	default:
		log.Printf("[VIDEO VERSION] %q: %v", name, err)
		writeJSONErr(w, "视频版本校验失败，文件已保留；请检查权限和 .nice-video-delete-* 暂存目录", http.StatusInternalServerError)
	}
}

var videoDeleteMu sync.Mutex

func serveVersionedVideoDelete(w http.ResponseWriter, r *http.Request, root string) {
	w.Header().Set("X-Nice-Video-Version", "1")
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodDelete {
		w.Header().Set("Allow", "DELETE")
		writeJSONErr(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/api/videos/")
	if !validVideoName(name) || r.URL.RawQuery != "" {
		writeJSONErr(w, "非法视频文件名或查询参数", http.StatusBadRequest)
		return
	}
	if r.Header.Get("If-Match") == "" {
		writeJSONErr(w, "删除视频需要已确认版本，请更新 App 和服务器并重新下载", http.StatusPreconditionRequired)
		return
	}
	expected, valid := exactImageVersion(r.Header.Get("If-Match"))
	if len(r.Header.Values("If-Match")) != 1 || !valid {
		writeJSONErr(w, "视频版本无效，请刷新列表后重试", http.StatusPreconditionFailed)
		return
	}
	videoDeleteMu.Lock()
	err := removeVersionedVideoWithHooks(r.Context(), root, name, expected, videoDeleteHooks{})
	videoDeleteMu.Unlock()
	if err != nil {
		writeVideoVersionError(w, name, err)
		return
	}
	writeJSON(w, map[string]string{"deleted": name, "version": expected})
}
