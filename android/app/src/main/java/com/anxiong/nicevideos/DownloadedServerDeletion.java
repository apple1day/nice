package com.anxiong.nicevideos;

import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import java.io.IOException;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.BooleanSupplier;

/** Deletes server originals only when this installation still has the corresponding offline copy. */
final class DownloadedServerDeletion {
    private static final class Candidate {
        final ServerVideos.Movie movie;
        final String id, disk, publicUri, localIdentity;
        final boolean publicDownload, restoredPrivate;
        final long job;

        Candidate(ServerVideos.Movie movie, VideoLibrary.Entry record) {
            this.movie = movie;
            id = record.id;
            job = record.job;
            disk = record.disk;
            publicUri = record.publicUri;
            localIdentity = record.localIdentity;
            publicDownload = record.publicDownload;
            restoredPrivate = record.restoredPrivate;
        }

        boolean sameAttempt(VideoLibrary.Entry record) {
            return matches(movie, record) && record.job == job && record.disk.equals(disk)
                    && record.publicUri.equals(publicUri) && record.publicDownload == publicDownload
                    && record.restoredPrivate == restoredPrivate && record.localIdentity.equals(localIdentity);
        }
    }

    static final class Plan {
        final String server;
        private final List<Candidate> candidates = new ArrayList<>();
        Plan(String server) { this.server = server; }
        int size() { return candidates.size(); }
    }

    static final class Result {
        int deleted, skipped, failed;
        private String reason = "";

        String reason() { return reason; }

        String summary() {
            return "已删除服务器视频 " + deleted + " 部，跳过 " + skipped + " 部，失败 " + failed
                    + " 部。本机下载保留。" + (reason.isEmpty() ? "" : "\n" + reason);
        }
    }

    private static boolean matches(ServerVideos.Movie movie, VideoLibrary.Entry record) {
        return movie != null && !movie.direct && movie.supportsOffline() && movie.hasVersion()
                && DownloadedVideoDeletion.eligible(record) && !record.direct
                && !record.localIdentity.isEmpty() && VideoLibrary.sameDownload(movie, record)
                && movie.name.equals(record.name);
    }

    // Computing the button state is metadata-only. Open files only after the user starts a batch.
    static Plan plan(String base, List<ServerVideos.Movie> catalog, List<VideoLibrary.Entry> records) {
        String server;
        try { server = ServerVideos.address(base); }
        catch (IOException ex) { return new Plan(""); }
        Plan plan = new Plan(server);
        Map<String, ServerVideos.Movie> bySource = new HashMap<>();
        for (ServerVideos.Movie movie : catalog) {
            if (movie.url.equals(ServerVideos.downloadEndpoint(server, movie.name))) bySource.put(movie.url, movie);
        }
        for (VideoLibrary.Entry record : records) {
            ServerVideos.Movie movie = bySource.get(record.source);
            if (matches(movie, record)) {
                plan.candidates.add(new Candidate(movie, record));
                bySource.remove(movie.url); // At most one DELETE per server filename.
            }
        }
        return plan;
    }

    private static boolean hasVerifiedLocalCopy(VideoLibrary library, Candidate item,
                                                String expectedDigest, BooleanSupplier stillCurrent) {
        try {
            VideoLibrary.Entry current = library.find(item.id);
            if (!item.sameAttempt(current) || !library.atRecordedLocation(current)) return false;
            try (ParcelFileDescriptor fd = library.openRemoteDeletionCopy(current)) {
                if (!OsConstants.S_ISREG(Os.fstat(fd.getFileDescriptor()).st_mode)
                        || !item.localIdentity.equals(VideoLibrary.localIdentity(fd))
                        || fd.getStatSize() != item.movie.bytes
                        || VideoLibrary.invalidVideoPayload(fd, item.movie.contentType)) return false;
                // DownloadManager publishes before the app observes completion. A
                // first poll can see an externally edited same-size file, so its
                // stable stat is only a snapshot, never proof of downloaded bytes.
                if (!expectedDigest.equals(contentDigest(fd, item.movie.bytes, stillCurrent))
                        || !item.localIdentity.equals(VideoLibrary.localIdentity(fd))) return false;
                VideoLibrary.Entry latest = library.find(item.id);
                if (!active(stillCurrent) || !item.sameAttempt(latest) || !library.atRecordedLocation(latest)) return false;
                // A multi-GB read may overlap a move/unlink. Reopen the recorded
                // job so an unlinked-but-still-open descriptor cannot authorize DELETE.
                try (ParcelFileDescriptor published = library.openRemoteDeletionCopy(latest)) {
                    return item.localIdentity.equals(VideoLibrary.localIdentity(published))
                            && item.sameAttempt(library.find(item.id)) && active(stillCurrent);
                }
            }
        } catch (IOException | ErrnoException | RuntimeException ex) {
            return false;
        }
    }

    private static String contentDigest(ParcelFileDescriptor fd, long size, BooleanSupplier stillCurrent)
            throws IOException, ErrnoException {
        MessageDigest digest;
        try { digest = MessageDigest.getInstance("SHA-256"); }
        catch (NoSuchAlgorithmException ex) { throw new IOException("无法进行视频内容校验，已保留远端文件。", ex); }
        byte[] buffer = new byte[256 * 1024];
        long offset = 0;
        while (offset < size) {
            if (!active(stillCurrent)) return null;
            int read = Os.pread(fd.getFileDescriptor(), buffer, 0, (int)Math.min(buffer.length, size - offset), offset);
            if (read <= 0) return null;
            digest.update(buffer, 0, read);
            offset += read;
        }
        if (fd.getStatSize() != size) return null;
        StringBuilder result = new StringBuilder(64);
        for (byte value : digest.digest()) result.append(String.format(java.util.Locale.ROOT, "%02x", value));
        return result.toString();
    }

    private static boolean active(BooleanSupplier stillCurrent) {
        return !Thread.currentThread().isInterrupted() && stillCurrent.getAsBoolean();
    }

    /** Run on a worker thread. No library lock is held while waiting on the server. */
    static Result run(Plan plan, VideoLibrary library, BooleanSupplier stillCurrent) {
        Result result = new Result();
        if (plan.size() == 0 || !active(stillCurrent)) {
            result.skipped = plan.size();
            return result;
        }
        Map<String, ServerVideos.Movie> currentCatalog = new HashMap<>();
        try {
            for (ServerVideos.Movie movie : ServerVideos.list(plan.server)) currentCatalog.put(movie.url, movie);
        } catch (IOException | RuntimeException ex) {
            result.failed = plan.size();
            result.reason = "无法核对当前服务器片单：" + ex.getLocalizedMessage();
            return result;
        }
        for (int i = 0; i < plan.size(); i++) {
            Candidate item = plan.candidates.get(i);
            if (!active(stillCurrent)) {
                result.skipped += plan.size() - i;
                break;
            }
            ServerVideos.Movie remote = currentCatalog.get(item.movie.url);
            if (remote == null || !remote.supportsOffline() || remote.bytes != item.movie.bytes
                    || !item.movie.version.equals(remote.version)
                    || !active(stillCurrent)) {
                result.skipped++;
                continue;
            }
            try (VideoLibrary.RemoteDeletionLease lease = library.protectRemoteDeletion(item.id)) {
                // Fetch a fresh content proof of the original generation on every
                // cleanup. Catalogs and ordinary downloads need no full-file hash.
                String expectedDigest = ServerVideos.verifiedContentDigest(plan.server, item.movie);
                if (!hasVerifiedLocalCopy(library, item, expectedDigest, stillCurrent) || !active(stillCurrent)) {
                    result.skipped++;
                    if (active(stillCurrent) && result.reason.isEmpty()) result.reason = item.movie.name + "：本地副本的内容或版本无法核验，远端文件已保留。";
                    continue;
                }
                // Never exchange the confirmed/downloaded version for a freshly listed one.
                // If the file changes after the list request, If-Match still rejects it.
                ServerVideos.delete(plan.server, item.movie);
                result.deleted++;
            } catch (IOException | RuntimeException ex) {
                result.failed++;
                if (result.reason.isEmpty()) result.reason = remote.name + "：" + ex.getLocalizedMessage();
            }
        }
        return result;
    }
}
