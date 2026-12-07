package com.anxiong.nicevideos;

import android.app.DownloadManager;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.database.Cursor;
import android.media.MediaExtractor;
import android.media.MediaFormat;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.os.ParcelFileDescriptor;
import android.provider.MediaStore;
import android.provider.DocumentsContract;
import android.system.OsConstants;
import android.system.ErrnoException;
import android.system.Os;
import android.system.StructStat;
import org.json.JSONObject;
import org.json.JSONException;
import java.io.File;
import java.io.IOException;
import java.io.FileNotFoundException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Set;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;

/** Stores small catalog records; the system manages transfers outside the activity's lifecycle. */
final class VideoLibrary {
    static final String READY = "ready", TRANSFER = "transfer", FAILED = "failed";
    static final String PUBLIC_FOLDER = "NiceVideos";
    // Shared by all activities/library instances in this process. A stopped UI
    // does not end an already-sent DELETE, so its copy stays protected until the
    // worker actually receives a response or fails.
    private static final Map<String, RemoteDeletionLease> remoteDeletionLeases = new HashMap<>();
    final Context context;
    final SharedPreferences prefs;

    static final class RemoteDeletionLease implements AutoCloseable {
        private final String id;
        private RemoteDeletionLease(String id) { this.id = id; }
        @Override public void close() {
            synchronized (VideoLibrary.class) {
                // An old/duplicate close must never release a newer operation.
                if (remoteDeletionLeases.get(id) == this) remoteDeletionLeases.remove(id);
            }
        }
    }

    RemoteDeletionLease protectRemoteDeletion(String id) throws IOException {
        synchronized (VideoLibrary.class) {
            requireLocalMutationAllowed(id);
            if (find(id) == null) throw new IOException("本机下载记录已更改，远端文件已保留。");
            RemoteDeletionLease lease = new RemoteDeletionLease(id);
            remoteDeletionLeases.put(id, lease);
            return lease;
        }
    }

    void requireLocalMutationAllowed(String id) throws IOException {
        synchronized (VideoLibrary.class) {
            if (remoteDeletionLeases.containsKey(id))
                throw new IOException("正在核验并清理这部影片的服务器原片，请等待处理完成后再更改本机副本。");
        }
    }

    static final class Entry {
        final String id;
        String name = "", document = "", source = "", disk = "", state = READY, error = "";
        long bytes = -1, time, job = -1;
        boolean favorite, publicDownload, restoredPrivate, direct;
        String publicUri = "";
        // The immutable version supplied in this DownloadManager job's If-Match.
        // This and the first observed stat are not content proof: public bytes
        // must match the original server generation's digest before every cleanup.
        // Legacy records intentionally have no authority to delete a server file.
        String remoteVersion = "";
        String localIdentity = "";
        Entry(String id) { this.id = id; }
        boolean downloaded() { return !disk.isEmpty(); }
    }

    VideoLibrary(Context c) {
        context = c.getApplicationContext();
        prefs = c.getSharedPreferences("video_library", Context.MODE_PRIVATE);
    }

    String serverAddress() {
        String saved = prefs.getString("server", "");
        return saved.isEmpty() ? ServerVideos.DEFAULT_ADDRESS : saved;
    }

    // Version-aware identity keeps an old same-size copy separate from a replacement.
    // Direct links have no catalogue version; preserve their original URL identity.
    static String downloadKey(String url, boolean direct, long bytes) {
        return downloadKey(url, direct, bytes, "");
    }

    static String downloadKey(String url, boolean direct, long bytes, String version) {
        return (direct ? "link" : bytes + ":" + (ServerVideos.validVersion(version) ? version : "")) + " " + url;
    }

    static boolean sameDownload(ServerVideos.Movie movie, Entry entry) {
        return entry != null && entry.source.equals(movie.url) && entry.direct == movie.direct
                && (movie.direct || (entry.bytes == movie.bytes && entry.remoteVersion.equals(movie.version)));
    }

    private Entry parse(String value) {
        if (value == null) return null;
        try {
            JSONObject o = new JSONObject(value);
            Entry e = new Entry(o.getString("id"));
            e.name = o.getString("name"); e.document = o.optString("document");
            e.source = o.optString("source"); e.disk = o.optString("disk");
            e.state = o.optString("state", READY); e.error = o.optString("error");
            e.bytes = o.optLong("bytes", -1); e.time = o.optLong("time"); e.job = o.optLong("job", -1);
            e.favorite = o.optBoolean("favorite");
            e.publicDownload = o.optBoolean("publicDownload");
            e.direct = o.optBoolean("direct");
            e.restoredPrivate = o.optBoolean("restoredPrivate");
            e.publicUri = o.optString("publicUri");
            String version = o.optString("remoteVersion");
            e.remoteVersion = ServerVideos.validVersion(version) ? version : "";
            e.localIdentity = o.optString("localIdentity");
            return e;
        } catch (JSONException ex) { return null; }
    }

    List<Entry> all() {
        ArrayList<Entry> result = new ArrayList<>();
        for (Map.Entry<String, ?> record : prefs.getAll().entrySet()) {
            if (!record.getKey().startsWith("movie.") || !(record.getValue() instanceof String)) continue;
            Entry e = parse((String) record.getValue());
            if (e != null) result.add(e);
        }
        result.sort(Comparator.comparingLong((Entry e) -> e.time).reversed());
        return result;
    }

    Entry find(String id) { return parse(prefs.getString("movie." + id, null)); }

    private SharedPreferences.Editor edit(Entry e) {
        JSONObject o = new JSONObject();
        try {
            o.put("id", e.id).put("name", e.name).put("document", e.document).put("source", e.source)
                .put("disk", e.disk).put("state", e.state).put("error", e.error).put("bytes", e.bytes)
                .put("time", e.time).put("job", e.job).put("favorite", e.favorite)
                .put("publicDownload", e.publicDownload).put("publicUri", e.publicUri).put("direct", e.direct)
                .put("restoredPrivate", e.restoredPrivate).put("remoteVersion", e.remoteVersion)
                .put("localIdentity", e.localIdentity);
        } catch (JSONException ex) { throw new IllegalStateException(ex); }
        return prefs.edit().putString("movie." + e.id, o.toString());
    }

    void save(Entry e) { edit(e).apply(); }
    boolean saveCommitted(Entry e) { return edit(e).commit(); }

    Entry touch(String id) {
        synchronized (VideoLibrary.class) {
            Entry e = find(id);
            if (e != null) {
                e.time = System.currentTimeMillis();
                save(e);
            }
            return e;
        }
    }

    void toggleFavorite(String id) {
        synchronized (VideoLibrary.class) {
            Entry e = find(id);
            if (e != null) { e.favorite = !e.favorite; save(e); }
        }
    }

    void remember(Uri uri, String name, long bytes) {
        String document = uri.toString();
        Entry e = null;
        for (Entry candidate : all()) if (document.equals(candidate.document)) { e = candidate; break; }
        if (e == null) e = new Entry(UUID.randomUUID().toString());
        e.document = document; e.name = name; e.bytes = bytes; e.time = System.currentTimeMillis();
        save(e);
    }

    DownloadManager manager() { return (DownloadManager) context.getSystemService(Context.DOWNLOAD_SERVICE); }

    File file(Entry e) throws IOException {
        File root = e.restoredPrivate ? new File(context.getFilesDir(), "legacy_download_restore")
                : context.getExternalFilesDir(Environment.DIRECTORY_MOVIES);
        if (e.publicDownload || root == null || !e.disk.matches("[a-f0-9-]{36}\\.[a-z0-9]{1,10}"))
            throw new IOException("本机视频目录不可用。");
        return new File(root, e.disk);
    }

    Uri uri(Entry e) {
        return e.downloaded() ? new Uri.Builder().scheme("content").authority(context.getPackageName() + ".offline")
                .appendPath(e.id).build() : Uri.parse(e.document);
    }

    static File publicDirectory() {
        return new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), PUBLIC_FOLDER);
    }

    static String safePublicName(String original) {
        String name = original.replaceAll("[\\p{Cntrl}\\\\/:*?\"<>|]", "_").trim()
                .replaceAll("^[. ]+|[. ]+$", "");
        if (name.isEmpty()) name = "video";
        if (name.getBytes(StandardCharsets.UTF_8).length <= 240) return name;
        int dot = name.lastIndexOf('.');
        String suffix = dot > 0 && name.length() - dot <= 16 ? name.substring(dot) : "";
        String stem = name.substring(0, name.length() - suffix.length());
        int remaining = 240 - suffix.getBytes(StandardCharsets.UTF_8).length;
        int end = 0;
        while (end < stem.length()) {
            int cp = stem.codePointAt(end);
            int width = cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4;
            if (remaining < width) break;
            remaining -= width;
            end += Character.charCount(cp);
        }
        return stem.substring(0, end) + suffix;
    }

    String nextDownloadName(String original) {
        String name = safePublicName(original);
        Set<String> reserved = new HashSet<>();
        for (Entry row : all()) {
            if (row.publicDownload) reserved.add(row.disk.toLowerCase(Locale.ROOT));
        }
        File directory = publicDirectory();
        int dot = name.lastIndexOf('.');
        String stem = dot > 0 ? name.substring(0, dot) : name;
        String suffix = dot > 0 ? name.substring(dot) : "";
        String candidate = name;
        for (int i = 1; reserved.contains(candidate.toLowerCase(Locale.ROOT)) || new File(directory, candidate).exists(); i++) {
            candidate = stem + " (" + i + ")" + suffix;
        }
        return candidate;
    }

    private File publicFile(Uri uri) throws IOException {
        if (uri.getPath() == null) throw new IOException("下载文件位置无效。");
        File file = new File(uri.getPath()).getCanonicalFile();
        if (!publicDirectory().getCanonicalFile().equals(file.getParentFile())) throw new IOException("下载文件位置无效。");
        return file;
    }

    // A MediaStore URI follows renames. Bulk deletion only applies to the recorded destination.
    boolean atRecordedLocation(Entry e) throws IOException {
        if (!e.publicDownload) return true;
        if (!e.publicUri.isEmpty()) {
            Uri location = Uri.parse(e.publicUri);
            if ("file".equals(location.getScheme())) return e.disk.equals(publicFile(location).getName());
            if (!MediaStore.AUTHORITY.equals(location.getAuthority())) return false;
            String column = Build.VERSION.SDK_INT >= 29 ? MediaStore.MediaColumns.RELATIVE_PATH : MediaStore.MediaColumns.DATA;
            try (Cursor c = context.getContentResolver().query(location,
                    new String[]{MediaStore.MediaColumns.DISPLAY_NAME, column}, null, null, null)) {
                if (c == null) throw new IOException("无法核对公共目录。");
                if (!c.moveToFirst() || !e.disk.equals(c.getString(0))) return false;
                String path = c.getString(1);
                if (Build.VERSION.SDK_INT >= 29)
                    return (Environment.DIRECTORY_DOWNLOADS + "/" + PUBLIC_FOLDER + "/").equals(path);
                return path != null && publicFile(Uri.fromFile(new File(path))).getName().equals(e.disk);
            }
        }
        if (e.job < 0) return false;
        try (Cursor c = manager().query(new DownloadManager.Query().setFilterById(e.job))) {
            if (c == null) throw new IOException("无法核对下载记录。");
            if (!c.moveToFirst() || c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
                    != DownloadManager.STATUS_SUCCESSFUL) return false;
            String path = c.getString(c.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI));
            if (path == null) return false;
            Uri location = Uri.parse(path);
            return "file".equals(location.getScheme()) && e.disk.equals(publicFile(location).getName());
        }
    }

    private ParcelFileDescriptor openDownload(Entry e) throws IOException {
        if (!e.publicDownload) return ParcelFileDescriptor.open(file(e), ParcelFileDescriptor.MODE_READ_ONLY);
        if (!e.publicUri.isEmpty()) {
            Uri location = Uri.parse(e.publicUri);
            if ("file".equals(location.getScheme()))
                return ParcelFileDescriptor.open(publicFile(location), ParcelFileDescriptor.MODE_READ_ONLY);
            try {
                ParcelFileDescriptor descriptor = context.getContentResolver().openFileDescriptor(location, "r");
                if (descriptor == null) throw new IOException("系统存储暂时不可用。");
                return descriptor;
            } catch (SecurityException ex) {
                // Some releases grant the caller access only via its DownloadManager job.
                if (e.job < 0) throw ex;
            }
        }
        if (e.job < 0) throw new FileNotFoundException("下载文件已移除。");
        return manager().openDownloadedFile(e.job);
    }

    ParcelFileDescriptor openMovie(Entry e) throws IOException {
        ParcelFileDescriptor fd = openDownload(e);
        long size = fd.getStatSize();
        if (size > 0 && (e.bytes < 0 || size == e.bytes)) return fd;
        fd.close();
        throw new IOException("本机副本大小不符或文件已移除。");
    }

    ParcelFileDescriptor openRemoteDeletionCopy(Entry e) throws IOException {
        if (!e.publicDownload) return openMovie(e);
        if (e.job < 0) throw new IOException("原系统下载任务已移除，无法核验远程清理凭据。");
        // The proof was captured from this job's descriptor. MediaStore may expose
        // the same file through a different FUSE device/inode, so switching to its
        // URI would compare unrelated filesystem identities. Playback can still
        // use MediaStore to follow renames; source cleanup keeps the original job.
        return manager().openDownloadedFile(e.job);
    }

    boolean missingPublicFile(Entry e) {
        String storage = Environment.getExternalStorageState();
        if (!e.publicDownload || !READY.equals(e.state)
                || !(Environment.MEDIA_MOUNTED.equals(storage) || Environment.MEDIA_MOUNTED_READ_ONLY.equals(storage))) return false;
        try (ParcelFileDescriptor ignored = openDownload(e)) {
            return false;
        } catch (FileNotFoundException ex) {
            return true;
        } catch (IOException | RuntimeException ex) {
            return false;
        }
    }

    void forget(Entry e) throws IOException {
        synchronized (VideoLibrary.class) {
            requireLocalMutationAllowed(e.id);
            prefs.edit().remove("movie." + e.id).apply();
        }
    }

    // A missing download record is not sufficient proof that the underlying file is gone.
    private static boolean absentOnDisk(File file) {
        try { Os.stat(file.getAbsolutePath()); return false; }
        catch (ErrnoException ex) { return ex.errno == OsConstants.ENOENT; }
        catch (RuntimeException ex) { return false; }
    }

    private boolean missingLocalFile(Entry e) {
        if (!READY.equals(e.state)) return false;
        String storage = Environment.getExternalStorageState();
        boolean mounted = Environment.MEDIA_MOUNTED.equals(storage) || Environment.MEDIA_MOUNTED_READ_ONLY.equals(storage);
        try {
            if (e.downloaded()) {
                if (!e.publicDownload) {
                    return (e.restoredPrivate || mounted) && absentOnDisk(file(e));
                }
                if (!mounted || !missingPublicFile(e)) return false;
                File recorded = publicFile(Uri.fromFile(new File(publicDirectory(), e.disk)));
                if (!absentOnDisk(recorded)) return false;
                if (e.publicUri.isEmpty()) {
                    // An untracked or renamed DownloadManager file is not automatically removed.
                    if (e.job < 0) return false;
                    try (Cursor c = manager().query(new DownloadManager.Query().setFilterById(e.job))) {
                        if (c == null) return false;
                        if (!c.moveToFirst()) return true;
                        String path = c.getString(c.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI));
                        return path != null && "file".equals(Uri.parse(path).getScheme())
                                && recorded.equals(publicFile(Uri.parse(path)));
                    }
                }
                Uri uri = Uri.parse(e.publicUri);
                if ("file".equals(uri.getScheme())) return recorded.equals(publicFile(uri));
                if (!MediaStore.AUTHORITY.equals(uri.getAuthority())) return false;
                try (Cursor c = context.getContentResolver().query(uri,
                        new String[]{MediaStore.MediaColumns.DATA}, null, null, null)) {
                    if (c == null) return false;
                    if (!c.moveToFirst()) return true;
                    String path = c.getString(0);
                    // A MediaStore URI may follow a moved file; preserve uncertain locations.
                    return path != null && recorded.equals(new File(path).getCanonicalFile());
                }
            }
            // Only primary-volume documents with a retained read grant can be
            // positively classified. Revoked permissions, USB/SD/cloud files are retained.
            if (!mounted || e.document.isEmpty()) return false;
            Uri uri = Uri.parse(e.document);
            if (!"com.android.externalstorage.documents".equals(uri.getAuthority())
                    || !DocumentsContract.isDocumentUri(context, uri)) return false;
            boolean grant = context.getContentResolver().getPersistedUriPermissions().stream()
                    .anyMatch(p -> p.isReadPermission() && uri.equals(p.getUri()));
            if (!grant) return false;
            String id = DocumentsContract.getDocumentId(uri);
            if (!id.startsWith("primary:") || id.length() <= 8) return false;
            File root = Environment.getExternalStorageDirectory().getCanonicalFile();
            File document = new File(root, id.substring(8)).getCanonicalFile();
            if (!document.getPath().startsWith(root.getPath() + File.separator)) return false;
            try (ParcelFileDescriptor fd = context.getContentResolver().openFileDescriptor(uri, "r")) {
                return false;
            } catch (FileNotFoundException ex) {
                return absentOnDisk(document);
            }
        } catch (IOException | RuntimeException ex) {
            return false;
        }
    }

    boolean forgetIfMissing(String id) {
        synchronized (VideoLibrary.class) {
            if (remoteDeletionLeases.containsKey(id)) return false;
            Entry current = find(id);
            if (current == null || !missingLocalFile(current)) return false;
            return prefs.edit().remove("movie." + id).commit();
        }
    }

    void remove(Entry entry) throws IOException {
        synchronized (VideoLibrary.class) {
            requireLocalMutationAllowed(entry.id);
            Entry e = find(entry.id);
            if (e == null) return;
            if (e.downloaded()) {
                removeTransfer(e);
            } else {
                try { context.getContentResolver().releasePersistableUriPermission(Uri.parse(e.document), Intent.FLAG_GRANT_READ_URI_PERMISSION); }
                catch (SecurityException ignored) { /* File or grant was removed by the user. */ }
            }
            forget(e);
        }
    }

    private void removeTransfer(Entry e) throws IOException {
        int removedJobs = e.job >= 0 ? manager().remove(e.job) : 0;
        if (e.publicDownload) {
            // The system removes a DownloadManager-owned file together with its job.
            // A completed file may outlive its job. Only use a recorded destination as a fallback.
            if (removedJobs == 0 && e.publicUri.isEmpty() && READY.equals(e.state)) {
                File recorded = publicFile(Uri.fromFile(new File(publicDirectory(), e.disk)));
                if (recorded.exists()) throw new IOException("系统未删除这部影片，下载记录已保留。");
            }
            if (removedJobs == 0 && !e.publicUri.isEmpty()) {
                if (e.job >= 0 && !atRecordedLocation(e) && !missingPublicFile(e))
                    throw new IOException("下载文件的位置已更改，已保留。");
                Uri location = Uri.parse(e.publicUri);
                if ("file".equals(location.getScheme())) {
                    File f = publicFile(location);
                    if (f.exists() && !f.delete()) throw new IOException("无法删除公共目录中的影片。");
                } else {
                    int removed = context.getContentResolver().delete(location, null, null);
                    if (removed == 0 && !missingPublicFile(e)) throw new IOException("无法删除公共目录中的影片。");
                }
            }
            return;
        }
        File f = file(e);
        if (!f.delete() && f.exists()) throw new IOException("无法清理本机副本。");
    }

    boolean enqueue(ServerVideos.Movie movie, Entry prior) throws IOException {
        synchronized (VideoLibrary.class) {
            // Activity recreation can leave a list row referring to an old record.
            for (Entry current : all()) {
                if (sameDownload(movie, current)) { prior = current; break; }
            }
            if (prior != null) prior = find(prior.id);
            if (prior != null && !sameDownload(movie, prior)) prior = null;
            if (prior != null) requireLocalMutationAllowed(prior.id);
            if (prior != null && !FAILED.equals(prior.state) && !missingPublicFile(prior)) return false;
            if (prior != null && !prior.publicDownload) removeTransfer(prior);
            Entry e = prior == null ? new Entry(UUID.randomUUID().toString()) : prior;
            e.disk = nextDownloadName(movie.name);
            e.direct = movie.direct || e.direct;
            e.name = movie.name; e.source = movie.url; e.bytes = e.direct ? -1 : movie.bytes;
            e.publicDownload = true; e.publicUri = ""; e.restoredPrivate = false;
            e.remoteVersion = movie.version;
            e.localIdentity = "";
            long space = Environment.getExternalStorageDirectory().getUsableSpace();
            if (e.bytes > 0 && space > 0 && space < e.bytes) throw new IOException("本机剩余空间不足。");
            // DownloadManager appends the subpath as an encoded URI path. Encode the filename
            // so that a literal #, +, or % on the server also reaches the filesystem unchanged.
            String subPath = PUBLIC_FOLDER + "/" + Uri.encode(e.disk);
            DownloadManager.Request req = new DownloadManager.Request(Uri.parse(e.source)).setTitle(e.name)
                    .addRequestHeader("Accept-Encoding", "identity")
                    .setDescription("Nice 视频 · Download/" + PUBLIC_FOLDER)
                    .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                    .setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, subPath);
            if (movie.hasVersion()) req.addRequestHeader("If-Match", ServerVideos.versionHeader(movie.version));
            req.allowScanningByMediaScanner();
            e.job = manager().enqueue(req);
            e.state = TRANSFER; e.error = ""; e.time = System.currentTimeMillis();
            if (!saveCommitted(e)) {
                manager().remove(e.job);
                throw new IOException("无法保存下载记录。");
            }
            return true;
        }
    }

    static final class Transfer {
        String state = TRANSFER, label = "等待下载", publicUri = "", disk = "";
        String localIdentity = "";
        long bytes, total;
    }

    static String localIdentity(ParcelFileDescriptor fd) throws IOException {
        // Android 8.0 exposes only second-resolution times. It can still download
        // and play, but lacks sufficient local generation evidence for source cleanup.
        if (Build.VERSION.SDK_INT < 27) return "";
        try {
            StructStat stat = Os.fstat(fd.getFileDescriptor());
            if (!OsConstants.S_ISREG(stat.st_mode) || stat.st_size <= 0) return "";
            return stat.st_dev + ":" + stat.st_ino + ":" + stat.st_size + ":"
                    + stat.st_mtim.tv_sec + ":" + stat.st_mtim.tv_nsec + ":"
                    + stat.st_ctim.tv_sec + ":" + stat.st_ctim.tv_nsec;
        } catch (ErrnoException ex) { throw new IOException("无法核验本机副本版本。", ex); }
    }

    static boolean invalidVideoPayload(ParcelFileDescriptor fd, String contentType) throws IOException {
        String mime = contentType == null ? "" : contentType.toLowerCase(Locale.ROOT);
        if (mime.startsWith("text/") || mime.contains("json") || mime.contains("mpegurl")
                || mime.contains("dash+xml") || mime.contains("xhtml")) return true;
        byte[] prefix = new byte[512];
        try {
            int n = Os.pread(fd.getFileDescriptor(), prefix, 0, prefix.length, 0);
            if (n <= 0) return true;
            String text = new String(prefix, 0, n, StandardCharsets.UTF_8).trim();
            if (text.startsWith("\uFEFF")) text = text.substring(1).trim();
            text = text.toLowerCase(Locale.ROOT);
            return text.startsWith("#extm3u") || text.startsWith("[") || text.startsWith("{")
                    || text.startsWith("<?xml") || text.startsWith("<mpd") || text.startsWith("<asx")
                    || text.startsWith("<html") || text.startsWith("<!doctype");
        } catch (ErrnoException ex) { throw new IOException("无法核对已下载的文件。", ex); }
    }

    private boolean containsVideo(ParcelFileDescriptor fd) {
        MediaExtractor extractor = new MediaExtractor();
        try {
            extractor.setDataSource(fd.getFileDescriptor());
            for (int i = 0; i < extractor.getTrackCount(); i++) {
                String type = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME);
                if (type != null && type.startsWith("video/")) return true;
            }
            return false;
        } catch (IOException | RuntimeException unreadable) {
            return false;
        } finally { extractor.release(); }
    }

    Transfer check(Entry e) throws IOException {
        Transfer t = new Transfer();
        try (Cursor c = manager().query(new DownloadManager.Query().setFilterById(e.job))) {
            if (c == null) throw new IOException("系统下载服务不可用。");
            if (!c.moveToFirst()) { t.state = FAILED; t.label = "下载任务已移除"; return t; }
            int status = c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
            t.bytes = c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR));
            t.total = c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES));
            if (status == DownloadManager.STATUS_RUNNING) t.label = "下载中";
            if (status == DownloadManager.STATUS_PAUSED) t.label = "等待网络或稍后重试";
            if (status == DownloadManager.STATUS_FAILED) {
                int why = c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON));
                t.state = FAILED;
                t.label = why == DownloadManager.ERROR_INSUFFICIENT_SPACE ? "本机空间不足" : "下载失败（" + why + "）";
            }
            if (status == DownloadManager.STATUS_SUCCESSFUL) {
                long expected = e.bytes >= 0 ? e.bytes : t.total;
                if (e.publicDownload) {
                    String local = c.getString(c.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI));
                    Uri location = local == null ? null : Uri.parse(local);
                    if (location != null && "file".equals(location.getScheme()) && location.getLastPathSegment() != null)
                        t.disk = location.getLastPathSegment(); // DownloadManager may have resolved a name collision.
                }
                int media = c.getColumnIndex(DownloadManager.COLUMN_MEDIAPROVIDER_URI);
                if (e.publicDownload && media >= 0 && !c.isNull(media)) {
                    // Prefer a MediaStore row that follows renames, but keep the job as the
                    // locator on devices where only DownloadManager can open this download.
                    String location = c.getString(media);
                    try (ParcelFileDescriptor fd = context.getContentResolver().openFileDescriptor(Uri.parse(location), "r")) {
                        if (fd != null && fd.getStatSize() > 0) t.publicUri = location;
                    } catch (IOException | SecurityException ignored) {}
                }
                try (ParcelFileDescriptor fd = ServerVideos.validVersion(e.remoteVersion)
                        ? openRemoteDeletionCopy(e) : openDownload(e)) {
                    String before = localIdentity(fd);
                    long size = fd.getStatSize();
                    String mime = c.getString(c.getColumnIndexOrThrow(DownloadManager.COLUMN_MEDIA_TYPE));
                    if (invalidVideoPayload(fd, mime) || (e.direct && !containsVideo(fd))) {
                        t.state = FAILED; t.label = "链接未返回可识别的视频文件";
                        // A public file may have been edited since DownloadManager
                        // completed, even before this app first observes completion.
                        // A failed validation cannot authorize deleting those bytes.
                        if (e.publicDownload) t.label += "，公共文件已保留供核对";
                        else synchronized (VideoLibrary.class) {
                            requireLocalMutationAllowed(e.id);
                            manager().remove(e.job);
                        }
                    } else if (size > 0 && (expected < 0 || size == expected)) {
                        t.state = READY;
                        t.bytes = size;
                        if (ServerVideos.validVersion(e.remoteVersion) && before.equals(localIdentity(fd)))
                            t.localIdentity = before;
                    } else { t.state = FAILED; t.label = "文件不完整或已移除"; }
                } catch (FileNotFoundException ex) { t.state = FAILED; t.label = "下载文件已移除"; }
            }
        }
        return t;
    }
}
