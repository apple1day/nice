"""Create one authentic 1.2.0 DownloadManager job on the disposable upgrade-test emulator."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import threading
import time
from urllib.parse import unquote
import uuid
import xml.etree.ElementTree as ET


PACKAGE = "com.anxiong.nicevideos.vr.preview"
NAME = "Upgrade test.mp4"
LIBRARY = "shared_prefs/video_library.xml"
WINDOW = "/data/local/tmp/nice-upgrade-window.xml"


def adb(*args, data=None):
    return subprocess.run(["adb", *args], input=data, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=True, timeout=30).stdout


class CatalogSnapshotUnavailable(Exception):
    """A SharedPreferences rename/write race, not an adb or access failure."""


def preferences(filename, data=None):
    if data is None:
        # SharedPreferences restores .bak before reading its primary XML. During apply(),
        # the primary can be absent, empty or only partly written. A disappearing backup
        # or a backup created while cat reads the primary is a retryable snapshot race.
        script = f'''set -eu
target={shlex.quote(filename)}
read_snapshot() {{
    if cat "$1"; then return 0; fi
    # Renaming/removing the selected file while it is being opened is transient.
    # Other read errors, such as EACCES on an existing file, must remain fatal.
    if [ ! -e "$1" ]; then exit 75; fi
    exit 1
}}
if [ -f "$target.bak" ]; then
    read_snapshot "$target.bak"
else
    read_snapshot "$target"
    if [ -e "$target.bak" ]; then exit 75; fi
fi'''
    else:
        # Called only while the fixture app is stopped. Publish complete XML before
        # removing a stale backup, otherwise the next app launch would restore it.
        script = f'''set -eu
target={shlex.quote(filename)}
temporary=$(mktemp "$target.fixture-XXXXXX")
trap 'rm -f "$temporary"' EXIT
cat > "$temporary"
mv -f "$temporary" "$target"
rm -f "$target.bak"'''
    try:
        return adb("shell", "-T", f"run-as {PACKAGE} sh -c {shlex.quote(script)}", data=data)
    except subprocess.CalledProcessError as error:
        message = (error.stderr or b"").decode(errors="replace").strip()
        if data is None and error.returncode == 75 and (
                not message or all("No such file or directory" in line for line in message.splitlines())):
            raise CatalogSnapshotUnavailable("SharedPreferences snapshot changed while reading") from error
        raise


def read_catalog():
    catalog = ET.fromstring(preferences(LIBRARY))
    if catalog.tag != "map":
        raise ValueError("Old app preferences are not a SharedPreferences map")
    movies = []
    for item in catalog.findall("string"):
        if item.get("name", "").startswith("movie."):
            movie = json.loads(item.text or "")
            if not isinstance(movie, dict) or not all(
                    key in movie for key in ("id", "state", "name", "job", "disk")):
                raise ValueError("Old app movie record is incomplete")
            movies.append((item, movie))
    return catalog, movies


def ready_download(movies):
    for item, movie in movies:
        if movie["name"] != NAME:
            continue
        if movie["state"] == "failed":
            raise RuntimeError(f"Old app download failed: {movie}")
        if movie["state"] == "ready" and isinstance(movie["job"], int) and movie["job"] >= 0:
            return item, movie
    return None


TRANSIENT_CATALOG_ERRORS = (CatalogSnapshotUnavailable, ET.ParseError)


def committed_catalog_after_stop(deadline, poll_interval, observed):
    """Read again after force-stop; never edit a live or superseded XML snapshot."""
    last_error = None
    while time.monotonic() < deadline:
        try:
            catalog, movies = read_catalog()
        except TRANSIENT_CATALOG_ERRORS as error:
            last_error = error
            time.sleep(poll_interval)
            continue
        ready = ready_download(movies)
        if ready is None or any(ready[1][key] != observed[key] for key in ("id", "job", "disk")):
            raise RuntimeError("Old app download changed before its committed snapshot was captured")
        return catalog, ready
    raise RuntimeError(f"Old app committed preferences did not become readable: {last_error}")


def tap(label):
    deadline = time.monotonic() + 75
    labels = []
    while time.monotonic() < deadline:
        adb("shell", "uiautomator", "dump", WINDOW)
        root = ET.fromstring(adb("shell", "cat", WINDOW))
        labels = [node.get("text") for node in root.iter("node") if node.get("text")]
        for node in root.iter("node"):
            if node.get("text") == label and node.get("enabled") == "true":
                x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.get("bounds")))
                adb("shell", "input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))
                return
        time.sleep(0.5)
    raise RuntimeError(f"Cannot find {label} in old app: {labels}")


def download(port, *, timeout=90, poll_interval=0.5):
    adb("shell", "am", "force-stop", PACKAGE)
    adb("shell", "-T", f"run-as {PACKAGE} mkdir -p shared_prefs")
    root = ET.Element("map")
    ET.SubElement(root, "string", name="server").text = f"http://127.0.0.1:{port}"
    preferences(LIBRARY, ET.tostring(root))
    adb("shell", "input", "keyevent", "WAKEUP")
    adb("shell", "wm", "dismiss-keyguard")
    adb("shell", "am", "start", "-W", "-n", PACKAGE + "/com.anxiong.nicevideos.MainActivity")
    tap("服务器")
    tap("下载")
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        try:
            _, movies = read_catalog()
        except TRANSIENT_CATALOG_ERRORS as error:
            last_error = error
            time.sleep(poll_interval)
            continue
        ready = ready_download(movies)
        if ready is not None:
            adb("shell", "am", "force-stop", PACKAGE)
            catalog, (item, movie) = committed_catalog_after_stop(deadline, poll_interval, ready[1])
            movie["favorite"] = True
            item.text = json.dumps(movie)
            preferences(LIBRARY, ET.tostring(catalog))
            uri = f"content://{PACKAGE}.offline/{movie['id']}"
            bookmark = str(uuid.UUID(bytes=hashlib.md5(uri.encode()).digest(), version=3))
            positions = ET.Element("map")
            ET.SubElement(positions, "long", name=bookmark, value="12500")
            preferences("shared_prefs/video_positions.xml", ET.tostring(positions))
            return movie
        time.sleep(poll_interval)
    detail = f"; last transient preferences read: {last_error}" if last_error else ""
    raise RuntimeError("Old app did not complete the download before the deadline" + detail)


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true" or adb("shell", "getprop", "ro.kernel.qemu").strip() != b"1":
        raise RuntimeError("This fixture requires the disposable CI emulator")
    media = Path(sys.argv[1]).read_bytes()
    index = json.dumps({"videos": [{"name": NAME, "size": len(media)}]}).encode()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            self.respond(True)

        def do_HEAD(self):
            self.respond(False)

        def respond(self, body):
            path = unquote(self.path)
            if path == "/api/videos":
                payload, mime = index, "application/json"
            elif path == "/api/download/" + NAME:
                payload, mime = media, "video/mp4"
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Content-Type", mime)
            self.end_headers()
            if body:
                self.wfile.write(payload)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        tcp = f"tcp:{server.server_port}"
        adb("reverse", tcp, tcp)
        try:
            movie = download(server.server_port)
            if movie["bytes"] != len(media):
                raise RuntimeError(f"Old job reported a different size: {movie}")
            # Print the generated identifiers only so the upgrade smoke can verify the same record.
            print(movie["id"], movie["disk"], movie["job"])
        finally:
            adb("reverse", "--remove", tcp)
            adb("shell", "rm", "-f", WINDOW)
            server.shutdown()


if __name__ == "__main__":
    main()
