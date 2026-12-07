package com.anxiong.nicevideos;

import android.app.DownloadManager;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.os.SystemClock;
import android.view.View;
import android.view.ViewGroup;
import android.widget.TextView;
import androidx.test.core.app.ActivityScenario;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.filters.SdkSuppress;
import androidx.test.platform.app.InstrumentationRegistry;
import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.HashMap;
import java.util.Map;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BooleanSupplier;
import java.util.function.Supplier;
import static org.junit.Assert.*;

@RunWith(AndroidJUnit4.class)
public final class ServerDownloadTest {

    /** The Go list, delete and download routes, on the emulator's own loopback interface. */
    private static final class LocalServer implements Closeable {
        // DownloadProvider cleanup and MediaStore indexing outlive an individual
        // test. Keep filenames stable across generations here, unique across servers.
        private final String testId = UUID.randomUUID().toString();
        final String name = "样片 #+ 1% " + testId + ".mp4";
        final String remoteOnly = "尚未下载 " + testId + ".mp4";
        final ServerSocket socket;
        final Thread worker;
        final byte[] media;
        final List<String> deletes = new CopyOnWriteArrayList<>();
        final List<String> transferEvents = new CopyOnWriteArrayList<>();
        final List<String> deleteValidators = new CopyOnWriteArrayList<>();
        final List<String> downloadValidators = new CopyOnWriteArrayList<>();
        final List<String> digestValidators = new CopyOnWriteArrayList<>();
        final CountDownLatch digestReached = new CountDownLatch(1), deleteReached = new CountDownLatch(1);
        volatile CountDownLatch digestGate, deleteGate;
        volatile int listedSize;
        volatile int revision;
        volatile int deleteStatus = 200;
        volatile String digestOverride;
        volatile Exception failure;
        volatile boolean downloaded, rejectDeletion, removed, truncateFirst, replaceOnDelete, omitVersion, omitCapability, omitDigest;
        LocalServer() throws Exception {
            try (InputStream input = InstrumentationRegistry.getInstrumentation().getContext()
                    .getAssets().open("moving-sbs.mp4"); ByteArrayOutputStream buffer = new ByteArrayOutputStream()) {
                byte[] chunk = new byte[8192];
                for (int n; (n = input.read(chunk)) != -1; ) buffer.write(chunk, 0, n);
                // Both file versions are playable: the newer one appends an empty MP4 free-space box.
                buffer.write(new byte[]{0, 0, 0, 8, 'f', 'r', 'e', 'e'});
                media = buffer.toByteArray();
            }
            listedSize = media.length;
            socket = new ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"));
            worker = new Thread(this::serve, "NiceTestHttp");
            worker.setDaemon(true);
            worker.start();
        }
        String address() { return "http://127.0.0.1:" + socket.getLocalPort(); }
        String version(String name) throws Exception {
            byte[] identity = (name + ":" + (this.name.equals(name) ? listedSize : media.length) + ":" + revision)
                    .getBytes(StandardCharsets.UTF_8);
            return digest(identity);
        }
        private String digest(byte[] bytes) throws Exception {
            StringBuilder token = new StringBuilder();
            for (byte b : MessageDigest.getInstance("SHA-256").digest(bytes)) token.append(String.format("%02x", b));
            return token.toString();
        }
        private JSONObject row(String name, int size) throws Exception {
            JSONObject result = new JSONObject().put("name", name).put("size", size)
                    .put("contentType", "video/mp4").put("downloadUrl", "/api/download/" + Uri.encode(name));
            if (!omitVersion) result.put("version", version(name));
            return result;
        }
        private byte[] index() throws Exception {
            JSONArray videos = new JSONArray();
            if (!removed) videos.put(row(this.name, listedSize));
            videos.put(row(this.remoteOnly, media.length));
            return new JSONObject().put("videos", videos).toString().getBytes(StandardCharsets.UTF_8);
        }
        private void serve() {
            try {
                while (!socket.isClosed()) {
                    try (Socket connection = socket.accept()) {
                        connection.setSoTimeout(5000);
                        BufferedReader in = new BufferedReader(new InputStreamReader(
                                connection.getInputStream(), StandardCharsets.US_ASCII));
                        String line = in.readLine();
                        if (line == null) continue;
                        String[] request = line.split(" ", 3);
                        String path = new URI(request[1]).getPath();
                        Map<String, String> requestHeaders = new HashMap<>();
                        while ((line = in.readLine()) != null && !line.isEmpty()) {
                            int separator = line.indexOf(':');
                            if (separator > 0) requestHeaders.put(line.substring(0, separator).toLowerCase(java.util.Locale.ROOT),
                                    line.substring(separator + 1).trim());
                        }
                        boolean list = "GET".equals(request[0]) && "/api/videos".equals(path);
                        boolean movie = ("/api/download/" + this.name).equals(path)
                                || ("/api/download/" + this.remoteOnly).equals(path);
                        boolean delete = "DELETE".equals(request[0]) && path.startsWith("/api/videos/");
                        String target = delete ? path.substring("/api/videos/".length())
                                : movie ? path.substring("/api/download/".length()) : "";
                        if (delete && replaceOnDelete) { revision++; replaceOnDelete = false; }
                        String validator = "\"" + version(target) + "\"";
                        String ifMatch = requestHeaders.get("if-match");
                        boolean mismatch = ifMatch != null && !ifMatch.equals(validator);
                        boolean verifyDigest = movie && "HEAD".equals(request[0])
                                && "sha256".equals(requestHeaders.get("x-nice-video-verify"));
                        if (verifyDigest) {
                            digestValidators.add(ifMatch == null ? "" : ifMatch);
                            awaitGate(digestGate, digestReached);
                        }
                        if (delete) {
                            deletes.add(target);
                            deleteValidators.add(ifMatch == null ? "" : ifMatch);
                            transferEvents.add("DELETE " + target);
                            awaitGate(deleteGate, deleteReached);
                            if (!rejectDeletion && deleteStatus == 200 && ifMatch != null && !mismatch && this.name.equals(target)) removed = true;
                        }
                        if (movie && "GET".equals(request[0])) downloadValidators.add(ifMatch == null ? "" : ifMatch);
                        byte[] response = list ? index() : movie ? (path.endsWith(this.name)
                                ? Arrays.copyOf(media, truncateFirst ? listedSize - 8 : listedSize) : media) : new byte[0];
                        if (delete) response = new JSONObject().put("deleted", target).put("version", version(target))
                                .toString().getBytes(StandardCharsets.UTF_8);
                        String status = list || movie || delete ? "200 OK" : "404 Not Found";
                        if (delete) status = deleteStatus + " Test";
                        if (delete && rejectDeletion) status = "500 Internal Server Error";
                        if ((delete || verifyDigest) && ifMatch == null) status = "428 Precondition Required";
                        if ((delete || movie) && mismatch) { status = "412 Precondition Failed"; response = new byte[0]; }
                        if (delete && deleteStatus == 204) response = new byte[0];
                        String headers = "HTTP/1.1 " + status
                                + "\r\nContent-Type: " + (movie ? "video/mp4" : "application/json")
                                + (movie ? "\r\nETag: " + validator : "")
                                + (!omitCapability ? "\r\nX-Nice-Video-Version: 1" : "")
                                + (verifyDigest && !omitDigest ? "\r\nX-Nice-Video-SHA256: "
                                        + (digestOverride == null ? digest(response) : digestOverride) : "")
                                + "\r\nContent-Length: " + response.length + "\r\nConnection: close\r\n\r\n";
                        OutputStream out = connection.getOutputStream();
                        out.write(headers.getBytes(StandardCharsets.US_ASCII));
                        if (!"HEAD".equals(request[0])) out.write(response);
                        out.flush();
                        if (movie && "GET".equals(request[0])) {
                            downloaded = true;
                            transferEvents.add("GET " + path.substring("/api/download/".length()));
                        }
                    }
                }
            } catch (Exception ex) { if (!socket.isClosed()) failure = ex; }
        }
        private static void awaitGate(CountDownLatch gate, CountDownLatch reached) throws Exception {
            if (gate == null) return;
            reached.countDown();
            if (!gate.await(20, TimeUnit.SECONDS)) throw new IOException("Test response was not released");
        }
        @Override public void close() throws IOException {
            if (digestGate != null) digestGate.countDown();
            if (deleteGate != null) deleteGate.countDown();
            socket.close();
        }
    }

    private static TextView label(View v, String text) {
        if (v instanceof TextView && (text.contentEquals(((TextView)v).getText())
                || text.equals(v.getContentDescription()))) return (TextView)v;
        if (v instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)v;
            for (int i = 0; i < group.getChildCount(); i++) {
                TextView found = label(group.getChildAt(i), text);
                if (found != null) return found;
            }
        }
        return null;
    }

    private static void click(ActivityScenario<MainActivity> app, String label) throws Exception {
        long deadline = SystemClock.elapsedRealtime() + 10_000;
        AtomicBoolean clicked = new AtomicBoolean();
        do {
            app.onActivity(a -> {
                TextView v = label(a.getWindow().getDecorView(), label);
                if (v != null && v.isShown() && v.isEnabled()) clicked.set(v.performClick());
            });
            if (clicked.get()) return;
            SystemClock.sleep(100);
        } while (SystemClock.elapsedRealtime() < deadline);
        fail("No clickable control: " + label);
    }

    private static void await(String reason, int seconds, BooleanSupplier condition) {
        await(reason, seconds, condition, () -> "");
    }

    private static void await(String reason, int seconds, BooleanSupplier condition, Supplier<String> diagnostics) {
        long deadline = SystemClock.elapsedRealtime() + seconds * 1000L;
        while (!condition.getAsBoolean()) {
            if (SystemClock.elapsedRealtime() >= deadline) fail(reason + diagnostics.get());
            SystemClock.sleep(100);
        }
    }

    private static String visibleText(View view) {
        StringBuilder result = new StringBuilder();
        if (view instanceof TextView) result.append(((TextView)view).getText()).append('\n');
        if (view instanceof ViewGroup) {
            ViewGroup group = (ViewGroup)view;
            for (int i = 0; i < group.getChildCount(); i++) result.append(visibleText(group.getChildAt(i)));
        }
        return result.toString();
    }

    private static String transferDiagnostics(ActivityScenario<MainActivity> app, VideoLibrary library, LocalServer server) {
        StringBuilder details = new StringBuilder("\nHTTP events: ").append(server.transferEvents)
                .append("\nHTTP failure: ").append(server.failure);
        for (VideoLibrary.Entry entry : library.all()) {
            if (!entry.source.startsWith(server.address() + "/")) continue;
            details.append("\n").append(entry.name).append(" state=").append(entry.state)
                    .append(" error=").append(entry.error).append(" proof=").append(entry.localIdentity)
                    .append(" job=").append(entry.job).append(" disk=").append(entry.disk)
                    .append(" publicUri=").append(entry.publicUri);
            try (Cursor row = library.manager().query(new DownloadManager.Query().setFilterById(entry.job))) {
                if (row == null || !row.moveToFirst()) details.append(" DM record missing");
                else details.append(" DM status=").append(row.getInt(row.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)))
                        .append(" reason=").append(row.getInt(row.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON)))
                        .append(" bytes=").append(row.getLong(row.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)))
                        .append('/').append(row.getLong(row.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)))
                        .append(" uri=").append(row.getString(row.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI)));
            } catch (RuntimeException ex) { details.append(" DM error=").append(ex.getMessage()); }
            try (android.os.ParcelFileDescriptor fd = library.openRemoteDeletionCopy(entry)) {
                details.append(" current=").append(VideoLibrary.localIdentity(fd))
                        .append(" locationMatches=").append(library.atRecordedLocation(entry));
            } catch (IOException | RuntimeException ex) { details.append(" openError=").append(ex.getMessage()); }
        }
        AtomicReference<String> visible = new AtomicReference<>("");
        app.onActivity(activity -> visible.set(visibleText(activity.getWindow().getDecorView())));
        return details.append("\nUI: ").append(visible.get()).toString();
    }

    @Test public void defaultAddressAndPreviouslySavedAddressSurviveReopening() {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        String previous = library.prefs.getString("server", null);
        try {
            assertTrue(library.prefs.edit().remove("server").commit());
            assertEquals("http://192.168.168.2:8106", new VideoLibrary(context).serverAddress());
            String custom = "http://127.0.0.1:38106";
            assertTrue(library.prefs.edit().putString("server", custom).commit());
            assertEquals(custom, new VideoLibrary(context).serverAddress());
        } finally {
            library.prefs.edit().putString("server", previous).commit();
        }
    }

    @Test public void missingAndMalformedVersionsCannotAuthorizeDeletion() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            ServerVideos.Movie current = ServerVideos.list(base).get(0);
            VideoLibrary.Entry legacy = new VideoLibrary.Entry(UUID.randomUUID().toString());
            legacy.name = current.name; legacy.source = current.url; legacy.bytes = current.bytes;
            legacy.disk = legacy.id + ".mp4";
            legacy.localIdentity = "old-local-file";
            assertTrue(library.saveCommitted(legacy));
            try {
                assertEquals("", library.find(legacy.id).remoteVersion);
                assertEquals(0, DownloadedServerDeletion.plan(base, Collections.singletonList(current),
                        Collections.singletonList(library.find(legacy.id))).size());
                assertFalse(VideoLibrary.sameDownload(current, legacy));
                assertNotEquals(VideoLibrary.downloadKey(current.url, false, current.bytes, current.version),
                        VideoLibrary.downloadKey(legacy.source, false, legacy.bytes, legacy.remoteVersion));
                for (String invalid : Arrays.asList("", "*", "W/\"" + current.version + "\"",
                        current.version.toUpperCase(java.util.Locale.ROOT), "\"" + current.version + "\"")) {
                    ServerVideos.Movie unverified = new ServerVideos.Movie(current.name, current.bytes, current.url,
                            false, current.contentType, invalid);
                    assertFalse(unverified.hasVersion());
                    try { ServerVideos.delete(base, unverified); fail("Unversioned deletion reached the network"); }
                    catch (IOException expected) { /* No remote deletion is allowed without an exact version. */ }
                }
                server.omitVersion = true;
                assertFalse(ServerVideos.list(base).get(0).hasVersion());
                assertTrue(server.deletes.isEmpty());
            } finally { library.prefs.edit().remove("movie." + legacy.id).commit(); }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 27)
    public void sameSizeReplacementBetweenListAndDeleteIsRejectedAndLocalMutationSkipsDelete() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            ServerVideos.Movie downloaded = ServerVideos.list(base).get(0);
            VideoLibrary.Entry entry = new VideoLibrary.Entry(UUID.randomUUID().toString());
            entry.name = downloaded.name; entry.source = downloaded.url; entry.bytes = downloaded.bytes;
            entry.remoteVersion = downloaded.version; entry.disk = entry.id + ".mp4";
            File copy = library.file(entry);
            try {
                Files.write(copy.toPath(), server.media);
                try (android.os.ParcelFileDescriptor fd = library.openMovie(entry)) {
                    entry.localIdentity = VideoLibrary.localIdentity(fd);
                }
                assertTrue(library.saveCommitted(entry));
                DownloadedServerDeletion.Plan plan = DownloadedServerDeletion.plan(base,
                        Collections.singletonList(downloaded), Collections.singletonList(entry));
                assertEquals(1, plan.size());
                server.omitCapability = true;
                assertEquals(1, DownloadedServerDeletion.run(plan, library, () -> true).failed);
                assertTrue(server.deletes.isEmpty());
                server.omitCapability = false;
                server.omitDigest = true;
                DownloadedServerDeletion.Result legacyProof = DownloadedServerDeletion.run(plan, library, () -> true);
                assertEquals(1, legacyProof.failed);
                assertTrue(legacyProof.summary(), legacyProof.summary().contains("更新视频服务"));
                assertTrue(server.deletes.isEmpty());
                server.omitDigest = false;
                server.digestOverride = "invalid";
                assertEquals(1, DownloadedServerDeletion.run(plan, library, () -> true).failed);
                assertTrue(server.deletes.isEmpty());
                server.digestOverride = downloaded.version;
                assertEquals(1, DownloadedServerDeletion.run(plan, library, () -> true).skipped);
                assertTrue(server.deletes.isEmpty());
                server.digestOverride = null;
                server.replaceOnDelete = true;
                DownloadedServerDeletion.Result result = DownloadedServerDeletion.run(plan, library, () -> true);
                assertEquals(0, result.deleted);
                assertEquals(1, result.failed);
                assertFalse(server.removed);
                assertEquals(Collections.singletonList("\"" + downloaded.version + "\""), server.deleteValidators);
                assertNotEquals(downloaded.version, server.version(server.name));
                assertArrayEquals(server.media, Files.readAllBytes(copy.toPath()));

                // Restore the remote generation only in this fixture, then replace the local
                // file with same-sized bytes. Its new inode must revoke cleanup eligibility.
                server.revision--;
                Files.delete(copy.toPath());
                Files.write(copy.toPath(), server.media);
                DownloadedServerDeletion.Result changedLocal = DownloadedServerDeletion.run(plan, library, () -> true);
                assertEquals(1, changedLocal.skipped);
                assertEquals(1, server.deletes.size());
                assertFalse(server.removed);
            } finally { library.remove(entry); }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void sameSizeNewGenerationCreatesANewSystemDownloadWithItsOwnCondition() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            try {
                ServerVideos.Movie original = ServerVideos.list(base).get(0);
                assertTrue(library.enqueue(original, null));
                completeSystemDownload(library, original);
                VideoLibrary.Entry oldCopy = library.all().stream()
                        .filter(e -> original.url.equals(e.source)).findFirst().get();
                assertEquals(original.version, oldCopy.remoteVersion);
                assertFalse(oldCopy.localIdentity.isEmpty());
                server.revision++;
                ServerVideos.Movie replacement = ServerVideos.list(base).get(0);
                assertEquals(original.bytes, replacement.bytes);
                assertNotEquals(original.version, replacement.version);
                assertTrue(library.enqueue(replacement, oldCopy));
                completeSystemDownload(library, replacement);
                assertEquals(2, library.all().stream().filter(e -> original.url.equals(e.source)).count());
                assertEquals(original.version, library.find(oldCopy.id).remoteVersion);
                assertEquals(VideoLibrary.READY, library.find(oldCopy.id).state);
                assertEquals(Arrays.asList("\"" + original.version + "\"", "\"" + replacement.version + "\""),
                        server.downloadValidators);
                assertEquals(0, DownloadedServerDeletion.plan(base, Collections.singletonList(replacement),
                        Collections.singletonList(oldCopy)).size());
                assertTrue(server.deletes.isEmpty());
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void publicFileEditedBeforeFirstAppPollCannotAuthorizeSourceDeletion() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            try {
                ServerVideos.Movie original = ServerVideos.list(base).get(0);
                assertTrue(library.enqueue(original, null));
                VideoLibrary.Entry pending = library.all().stream()
                        .filter(e -> VideoLibrary.sameDownload(original, e)).findFirst().get();
                awaitSystemCompletionWithoutAppPoll(library, pending);
                byte[] edited = server.media.clone();
                edited[edited.length - 1] ^= 1;
                writePublishedByte(library, pending, edited.length - 1, edited[edited.length - 1]);
                assertEquals(VideoLibrary.TRANSFER, library.find(pending.id).state);

                // The first app poll sees only the externally edited bytes. Its
                // stable identity must not be mistaken for download content proof.
                completeSystemDownload(library, original);
                VideoLibrary.Entry observed = library.find(pending.id);
                assertEquals(VideoLibrary.READY, observed.state);
                assertEquals(original.version, observed.remoteVersion);
                try (android.os.ParcelFileDescriptor fd = library.openRemoteDeletionCopy(observed)) {
                    assertEquals(observed.localIdentity, VideoLibrary.localIdentity(fd));
                }
                assertTrue("Ordinary downloads must not request full-file hashes", server.digestValidators.isEmpty());
                DownloadedServerDeletion.Plan plan = DownloadedServerDeletion.plan(base,
                        Collections.singletonList(original), Collections.singletonList(observed));
                assertEquals(1, plan.size());
                DownloadedServerDeletion.Result result = DownloadedServerDeletion.run(plan, library, () -> true);
                assertEquals(0, result.deleted);
                assertEquals(1, result.skipped);
                assertEquals(0, result.failed);
                assertEquals(Collections.singletonList("\"" + original.version + "\""), server.digestValidators);
                assertTrue(server.deletes.isEmpty());
                assertFalse(server.removed);
                assertEquals(VideoLibrary.READY, library.find(pending.id).state);
                assertArrayEquals(edited, readPublishedBytes(library, pending));
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 27)
    public void pendingDigestAndDeleteProtectOnlyTheirLocalCopyAcrossLibraryInstances() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        VideoLibrary otherScreen = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            ServerVideos.Movie original = ServerVideos.list(base).get(0);
            VideoLibrary.Entry copy = new VideoLibrary.Entry(UUID.randomUUID().toString());
            copy.name = original.name; copy.source = original.url; copy.bytes = original.bytes;
            copy.remoteVersion = original.version; copy.disk = copy.id + ".mp4";
            Files.write(library.file(copy).toPath(), server.media);
            try (android.os.ParcelFileDescriptor fd = library.openMovie(copy)) {
                copy.localIdentity = VideoLibrary.localIdentity(fd);
            }
            assertTrue(library.saveCommitted(copy));
            DownloadedServerDeletion.Plan plan = DownloadedServerDeletion.plan(base,
                    Collections.singletonList(original), Collections.singletonList(copy));
            assertEquals(1, plan.size());
            server.digestGate = new CountDownLatch(1);
            server.deleteGate = new CountDownLatch(1);
            AtomicBoolean current = new AtomicBoolean(true);
            FutureTask<DownloadedServerDeletion.Result> operation = new FutureTask<>(
                    () -> DownloadedServerDeletion.run(plan, library, current::get));
            Thread worker = new Thread(operation, "NiceTestCleanup");
            worker.start();
            try {
                assertTrue("Digest request did not start", server.digestReached.await(10, TimeUnit.SECONDS));
                assertCopyProtected(() -> otherScreen.remove(copy));
                assertCopyProtected(() -> otherScreen.forget(copy));
                assertCopyProtected(() -> otherScreen.enqueue(original, copy));
                assertCopyProtected(() -> new LegacyDownloadMigration(otherScreen).migrate(copy.id));
                assertCopyProtected(() -> {
                    try (VideoLibrary.RemoteDeletionLease duplicate = otherScreen.protectRemoteDeletion(copy.id)) { }
                });
                VideoLibrary.Entry unrelated = new VideoLibrary.Entry(UUID.randomUUID().toString());
                unrelated.name = "Other local copy"; unrelated.disk = unrelated.id + ".mp4";
                Files.write(library.file(unrelated).toPath(), server.media);
                assertTrue(otherScreen.saveCommitted(unrelated));
                otherScreen.remove(unrelated);
                assertNull(otherScreen.find(unrelated.id));
                assertArrayEquals(server.media, Files.readAllBytes(library.file(copy).toPath()));
                server.digestGate.countDown();
                assertTrue("DELETE request did not start", server.deleteReached.await(10, TimeUnit.SECONDS));

                // Ending the UI action does not cancel a DELETE already received
                // by the server. Another screen must keep this copy until it ends.
                current.set(false);
                assertCopyProtected(() -> otherScreen.remove(copy));
                assertCopyProtected(() -> otherScreen.forget(copy));
                assertCopyProtected(() -> otherScreen.enqueue(original, copy));
                server.deleteGate.countDown();
                DownloadedServerDeletion.Result result = operation.get(10, TimeUnit.SECONDS);
                assertEquals(1, result.deleted);
                assertEquals(0, result.failed);
                assertNull(server.failure);
                assertArrayEquals(server.media, Files.readAllBytes(library.file(copy).toPath()));

                VideoLibrary.RemoteDeletionLease old = library.protectRemoteDeletion(copy.id);
                old.close();
                try (VideoLibrary.RemoteDeletionLease next = otherScreen.protectRemoteDeletion(copy.id)) {
                    old.close();
                    assertCopyProtected(() -> library.remove(copy));
                }
                otherScreen.remove(copy);
                assertNull(library.find(copy.id));
            } finally {
                current.set(false);
                server.digestGate.countDown();
                server.deleteGate.countDown();
                worker.join(15000);
                assertFalse("Cleanup worker did not release its copy", worker.isAlive());
                if (library.find(copy.id) != null) library.remove(copy);
            }
        }
    }

    private interface LocalChange { void run() throws IOException; }

    private static void assertCopyProtected(LocalChange change) throws IOException {
        try {
            change.run();
            fail("Another screen changed a copy while its remote cleanup was pending");
        } catch (IOException expected) {
            assertTrue(expected.getMessage(), expected.getMessage().contains("正在核验"));
        }
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void publicFileChangedToTextBeforeFirstAppPollIsFailedAndPreserved() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            try {
                ServerVideos.Movie original = ServerVideos.list(base).get(0);
                assertTrue(library.enqueue(original, null));
                VideoLibrary.Entry pending = library.all().stream()
                        .filter(e -> VideoLibrary.sameDownload(original, e)).findFirst().get();
                awaitSystemCompletionWithoutAppPoll(library, pending);
                byte[] edited = server.media.clone();
                edited[0] = '{';
                writePublishedByte(library, pending, 0, edited[0]);
                assertEquals(VideoLibrary.TRANSFER, library.find(pending.id).state);
                VideoLibrary.Transfer status = library.check(pending);
                assertEquals(VideoLibrary.FAILED, status.state);
                assertTrue(status.label, status.label.contains("保留"));
                pending.state = status.state;
                pending.error = status.label;
                assertTrue(library.saveCommitted(pending));
                assertNotNull(library.manager().getUriForDownloadedFile(pending.job));
                assertArrayEquals(edited, readPublishedBytes(library, pending));
                assertEquals(0, DownloadedServerDeletion.plan(base, Collections.singletonList(original),
                        Collections.singletonList(pending)).size());
                assertTrue(server.digestValidators.isEmpty());
                assertTrue(server.deletes.isEmpty());
                assertFalse(server.removed);
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
            }
        }
    }

    private static void awaitSystemCompletionWithoutAppPoll(VideoLibrary library, VideoLibrary.Entry pending) {
        await("DownloadManager did not finish while the app was inactive", 60, () -> {
            try (Cursor row = library.manager().query(new DownloadManager.Query().setFilterById(pending.job))) {
                assertNotNull(row);
                assertTrue(row.moveToFirst());
                int status = row.getInt(row.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
                assertNotEquals("System download failed", DownloadManager.STATUS_FAILED, status);
                if (status != DownloadManager.STATUS_SUCCESSFUL) return false;
                Uri location = Uri.parse(row.getString(row.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI)));
                assertEquals("file", location.getScheme());
                assertNotNull(location.getPath());
                return true;
            }
        });
        assertEquals(VideoLibrary.TRANSFER, library.find(pending.id).state);
    }

    private static void writePublishedByte(VideoLibrary library, VideoLibrary.Entry pending, long offset, byte value)
            throws Exception {
        // DownloadProvider owns the published file. Use its writable URI so the
        // simulated external edit does not depend on MediaStore/FUSE indexing.
        Uri published = library.manager().getUriForDownloadedFile(pending.job);
        assertNotNull(published);
        try (android.os.ParcelFileDescriptor fd = library.context.getContentResolver().openFileDescriptor(published, "rw")) {
            assertNotNull(fd);
            assertEquals(pending.bytes, fd.getStatSize());
            assertEquals(1, android.system.Os.pwrite(fd.getFileDescriptor(), new byte[]{value}, 0, 1, offset));
            android.system.Os.fsync(fd.getFileDescriptor());
            byte[] actual = new byte[1];
            assertEquals(1, android.system.Os.pread(fd.getFileDescriptor(), actual, 0, 1, offset));
            assertEquals(value, actual[0]);
            assertEquals(pending.bytes, fd.getStatSize());
        }
    }

    private static byte[] readPublishedBytes(VideoLibrary library, VideoLibrary.Entry pending) throws IOException {
        try (InputStream input = new android.os.ParcelFileDescriptor.AutoCloseInputStream(
                library.manager().openDownloadedFile(pending.job)); ByteArrayOutputStream output = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[8192];
            for (int count; (count = input.read(buffer)) != -1; ) output.write(buffer, 0, count);
            return output.toByteArray();
        }
    }

    private static void completeSystemDownload(VideoLibrary library, ServerVideos.Movie movie) {
        await("Versioned system download did not complete", 60, () -> {
            for (VideoLibrary.Entry entry : library.all()) {
                if (!VideoLibrary.sameDownload(movie, entry)) continue;
                if (VideoLibrary.READY.equals(entry.state)) return true;
                try {
                    VideoLibrary.Transfer status = library.check(entry);
                    if (VideoLibrary.FAILED.equals(status.state)) fail(status.label);
                    if (VideoLibrary.READY.equals(status.state)) {
                        entry.state = status.state; entry.bytes = status.bytes;
                        entry.localIdentity = status.localIdentity;
                        if (!status.publicUri.isEmpty()) entry.publicUri = status.publicUri;
                        if (!status.disk.isEmpty()) entry.disk = status.disk;
                        assertTrue(library.saveCommitted(entry));
                        return true;
                    }
                } catch (IOException ex) { throw new AssertionError(ex); }
            }
            return false;
        });
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void allDownloadsIncludesNewVersionAndPreservesTheCompletedOlderCopy() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        String previous = library.prefs.getString("server", null);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            library.prefs.edit().putString("server", base).commit();
            server.listedSize = server.media.length - 8;
            try (ActivityScenario<MainActivity> scene = ActivityScenario.launch(MainActivity.class)) {
                TestAppWindows controls = new TestAppWindows(scene);
                controls.click("服务器");
                click(scene, "下载 " + server.name);
                await("Older version did not finish", 60, () -> library.all().stream()
                        .anyMatch(e -> e.source.startsWith(base + "/") && e.name.equals(server.name)
                                && VideoLibrary.READY.equals(e.state)));

                server.listedSize = server.media.length;
                controls.click("刷新");
                AtomicBoolean newVersionAvailable = new AtomicBoolean();
                await("Changed-size movie should offer a new download", 15, () -> {
                    scene.onActivity(a -> newVersionAvailable.set(label(a.getWindow().getDecorView(), "下载 " + server.name) != null));
                    return newVersionAvailable.get();
                });
                controls.click("全部下载");
                controls.click("取消");
                assertEquals(1, library.all().stream().filter(e -> e.source.startsWith(base + "/")).count());
                controls.click("全部下载");
                controls.click("加入下载队列");
                await("Both missing downloads should finish", 60, () -> library.all().stream()
                        .filter(e -> e.source.startsWith(base + "/") && VideoLibrary.READY.equals(e.state)).count() == 3);
                int oldVersions = 0, newVersions = 0, otherMovies = 0;
                for (VideoLibrary.Entry e : library.all()) {
                    if (!e.source.startsWith(base + "/")) continue;
                    try (android.os.ParcelFileDescriptor fd = library.openMovie(e)) {
                        assertEquals(e.bytes, fd.getStatSize());
                    }
                    if (e.name.equals(server.remoteOnly)) otherMovies++;
                    else if (e.name.equals(server.name) && e.bytes == server.media.length - 8) oldVersions++;
                    else if (e.name.equals(server.name) && e.bytes == server.media.length) newVersions++;
                }
                assertEquals(1, oldVersions);
                assertEquals(1, newVersions);
                assertEquals(1, otherMovies);
                assertTrue(server.deletes.isEmpty());
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
                library.prefs.edit().putString("server", previous).commit();
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void oneTapDownloadsAndDeletesEachMovieBeforeStartingTheNext() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        String previous = library.prefs.getString("server", null);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            library.prefs.edit().putString("server", base).commit();
            try (ActivityScenario<MainActivity> app = ActivityScenario.launch(MainActivity.class)) {
                click(app, "服务器");
                click(app, "一键下载然后删除远程视频");
                await("Both originals should be deleted", 90, () -> server.deletes.size() == 2,
                        () -> transferDiagnostics(app, library, server));
                assertEquals(Arrays.asList("GET " + server.name, "DELETE " + server.name,
                        "GET " + server.remoteOnly, "DELETE " + server.remoteOnly), server.transferEvents);
                for (VideoLibrary.Entry e : library.all()) {
                    if (!e.source.startsWith(base + "/")) continue;
                    assertEquals(VideoLibrary.READY, e.state);
                    try (android.os.ParcelFileDescriptor fd = library.openMovie(e)) {
                        assertEquals(server.media.length, fd.getStatSize());
                    }
                }
                assertEquals(2, library.all().stream().filter(e -> e.source.startsWith(base + "/")
                        && VideoLibrary.READY.equals(e.state)).count());
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
                library.prefs.edit().putString("server", previous).commit();
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 29)
    public void oneTapKeepsFailedOriginalAndContinuesWithNextMovie() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        String previous = library.prefs.getString("server", null);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            library.prefs.edit().putString("server", base).commit();
            server.truncateFirst = true;
            try (ActivityScenario<MainActivity> app = ActivityScenario.launch(MainActivity.class)) {
                click(app, "服务器");
                click(app, "一键下载然后删除远程视频");
                await("Second movie should be deleted", 90, () -> server.deletes.size() == 1);
                assertEquals(Collections.singletonList(server.remoteOnly), server.deletes);
                assertFalse(server.removed);
                assertTrue(library.all().stream().anyMatch(e -> e.source.startsWith(base + "/")
                        && server.name.equals(e.name) && VideoLibrary.FAILED.equals(e.state)));
                assertTrue(library.all().stream().anyMatch(e -> e.source.startsWith(base + "/")
                        && server.remoteOnly.equals(e.name) && VideoLibrary.READY.equals(e.state)));
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
                library.prefs.edit().putString("server", previous).commit();
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 27)
    public void unsafeLocalCopiesNeverSendDeleteAndServerFailureKeepsTheCopy() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        try (LocalServer server = new LocalServer()) {
            String base = server.address();
            List<ServerVideos.Movie> catalog = ServerVideos.list(base);
            VideoLibrary.Entry entry = new VideoLibrary.Entry(UUID.randomUUID().toString());
            entry.name = server.name;
            entry.source = ServerVideos.downloadEndpoint(base, server.name);
            entry.bytes = server.media.length;
            entry.remoteVersion = server.version(server.name);
            entry.disk = entry.id + ".mp4";
            File copy = library.file(entry);
            try {
                Files.write(copy.toPath(), server.media);
                try (android.os.ParcelFileDescriptor fd = library.openMovie(entry)) {
                    entry.localIdentity = VideoLibrary.localIdentity(fd);
                }
                assertTrue(library.saveCommitted(entry));
                DownloadedServerDeletion.Plan snapshot = DownloadedServerDeletion.plan(base, catalog, library.all());
                assertEquals(1, snapshot.size());
                Files.delete(copy.toPath());
                assertFalse(copy.exists());
                assertEquals(1, DownloadedServerDeletion.run(snapshot, library, () -> true).skipped);
                Files.write(copy.toPath(), Arrays.copyOf(server.media, server.media.length - 8));
                assertEquals(1, DownloadedServerDeletion.run(snapshot, library, () -> true).skipped);
                Files.write(copy.toPath(), server.media);
                try (android.os.ParcelFileDescriptor fd = library.openMovie(entry)) {
                    entry.localIdentity = VideoLibrary.localIdentity(fd);
                }
                assertTrue(library.saveCommitted(entry));
                snapshot = DownloadedServerDeletion.plan(base, catalog, library.all());

                entry.state = VideoLibrary.TRANSFER;
                assertTrue(library.saveCommitted(entry));
                assertEquals(0, DownloadedServerDeletion.plan(base, catalog, library.all()).size());
                assertEquals(1, DownloadedServerDeletion.run(snapshot, library, () -> true).skipped);
                entry.state = VideoLibrary.READY;
                entry.direct = true;
                assertTrue(library.saveCommitted(entry));
                assertEquals(0, DownloadedServerDeletion.plan(base, catalog, library.all()).size());
                assertEquals(1, DownloadedServerDeletion.run(snapshot, library, () -> true).skipped);
                assertTrue(server.deletes.isEmpty());

                entry.direct = false;
                assertTrue(library.saveCommitted(entry));
                server.rejectDeletion = true;
                DownloadedServerDeletion.Result failure = DownloadedServerDeletion.run(snapshot, library, () -> true);
                assertEquals(1, failure.failed);
                assertEquals(0, failure.deleted);
                assertEquals(Collections.singletonList(server.name), server.deletes);
                assertEquals(Collections.singletonList("\"" + entry.remoteVersion + "\""), server.deleteValidators);
                assertEquals(VideoLibrary.READY, library.find(entry.id).state);
                assertArrayEquals(server.media, Files.readAllBytes(copy.toPath()));
                assertFalse(server.removed);
                server.rejectDeletion = false;
                for (int status : new int[]{202, 204}) {
                    server.deleteStatus = status;
                    DownloadedServerDeletion.Result unconfirmed = DownloadedServerDeletion.run(snapshot, library, () -> true);
                    assertEquals("HTTP " + status + " must not confirm deletion", 1, unconfirmed.failed);
                    assertEquals(0, unconfirmed.deleted);
                    assertFalse(server.removed);
                    assertEquals(VideoLibrary.READY, library.find(entry.id).state);
                    assertArrayEquals(server.media, Files.readAllBytes(copy.toPath()));
                }
            } finally {
                library.remove(entry);
            }
        }
    }

    @Test @SdkSuppress(minSdkVersion = 27)
    public void serverDeleteRequiresTheSameCompletedCopyAndPreservesItsBytes() throws Exception {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        VideoLibrary library = new VideoLibrary(context);
        String previous = library.prefs.getString("server", null);
        try (LocalServer server = new LocalServer()) {
            String base = ServerVideos.address(server.address() + "/");
            library.prefs.edit().putString("server", base).commit();
            try (ActivityScenario<MainActivity> app = ActivityScenario.launch(MainActivity.class)) {
                click(app, "服务器");
                click(app, "下载 " + server.name);
                VideoLibrary.Entry e = null;
                long deadline = SystemClock.elapsedRealtime() + 60_000;
                while (SystemClock.elapsedRealtime() < deadline) {
                    for (VideoLibrary.Entry row : library.all()) if (row.source.startsWith(base + "/")) e = row;
                    if (e != null && !VideoLibrary.TRANSFER.equals(e.state)) break;
                    SystemClock.sleep(200);
                }
                assertNull(server.failure);
                assertNotNull("No DownloadManager record", e);
                assertEquals("System download: " + e.state + " / " + e.error
                        + (VideoLibrary.READY.equals(e.state) ? "" : transferDiagnostics(app, library, server)),
                        VideoLibrary.READY, e.state);
                assertTrue("Download route didn't receive GET for the decoded filename", server.downloaded);
                assertEquals(server.media.length, e.bytes);
                assertEquals(server.version(server.name), e.remoteVersion);
                assertFalse(e.localIdentity.isEmpty());
                assertEquals(Collections.singletonList("\"" + e.remoteVersion + "\""), server.downloadValidators);
                assertTrue(e.publicDownload);
                File expected = new File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                        "NiceVideos/" + e.disk);
                assertTrue(e.disk.startsWith("样片 #+ 1%"));
                try (Cursor row = library.manager().query(new DownloadManager.Query().setFilterById(e.job))) {
                    assertNotNull(row);
                    assertTrue(row.moveToFirst());
                    String localUri = row.getString(row.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI));
                    assertEquals(expected.getAbsolutePath(), Uri.parse(localUri).getPath());
                }
                List<ServerVideos.Movie> catalog = ServerVideos.list(base);
                DownloadedServerDeletion.Plan selected = DownloadedServerDeletion.plan(base, catalog, library.all());
                assertEquals(1, selected.size());
                // Neither a different server nor a same-name replacement can reuse this download.
                assertEquals(0, DownloadedServerDeletion.plan("http://127.0.0.1:1", catalog, library.all()).size());
                server.revision++;
                assertEquals(0, DownloadedServerDeletion.plan(base, ServerVideos.list(base), library.all()).size());
                assertEquals(1, DownloadedServerDeletion.run(selected, library, () -> true).skipped);
                assertTrue(server.deletes.isEmpty());
                server.revision--;
                server.listedSize++;
                DownloadedServerDeletion.Result stale = DownloadedServerDeletion.run(selected, library, () -> true);
                assertEquals(0, stale.deleted);
                assertEquals(1, stale.skipped);
                assertTrue(server.deletes.isEmpty());
                server.listedSize--;
                assertEquals(1, DownloadedServerDeletion.run(selected, library, () -> false).skipped);
                assertTrue(server.deletes.isEmpty());

                click(app, "一键删除已下载视频（1）");
                await("Expected DELETE for the one completed movie", 15, () -> !server.deletes.isEmpty());
                assertEquals(Collections.singletonList(server.name), server.deletes);
                assertNotNull("Offline record disappeared", library.find(e.id));
                try (InputStream in = context.getContentResolver().openInputStream(library.uri(e))) {
                    assertNotNull(in);
                    ByteArrayOutputStream read = new ByteArrayOutputStream();
                    byte[] buffer = new byte[4096];
                    for (int n; (n = in.read(buffer)) != -1; ) read.write(buffer, 0, n);
                    assertArrayEquals(server.media, read.toByteArray());
                }
                library.remove(e);
                assertNull(library.find(e.id));
                // DownloadProvider schedules its file cleanup after removing the job.
                long cleanupDeadline = SystemClock.elapsedRealtime() + 5000;
                while (expected.exists() && SystemClock.elapsedRealtime() < cleanupDeadline) SystemClock.sleep(50);
                assertFalse(expected.exists());
            } finally {
                for (VideoLibrary.Entry e : library.all()) if (e.source.startsWith(base + "/")) library.remove(e);
                library.prefs.edit().putString("server", previous).commit();
            }
        }
    }
}
