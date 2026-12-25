#!/usr/bin/env python3
"""Keep a full copy of an app's files on every node.

One agent runs per node. It serves its own files read-only and, every minute,
copies from the other agents whatever it does not have yet. A node that comes
back after a failure can bring files in but cannot damage any.

Every folder has one of three behaviours:

add (the default)
    An existing file is never overwritten and nothing is deleted. For files
    that are written once, such as Linkding's saved pages.
NEWEST
    As add, and a copy written later (by modification time, which copies keep)
    replaces an older one. Only for files the app can make again.
VERIFIED
    The app's database holds the SHA-256 of every file (TRUTH_QUERY). A file
    that differs from it is replaced by a copy that matches, from any node and
    under any name. What is replaced is kept in DATA_DIR/.replaced. No file is
    replaced without the database's word for it.

Nothing is ever deleted: a file that the app deletes or renames is copied back
from the other nodes and stays as an unused file.

    filesync.py                  run the agent
    filesync.py digest           count, size and checksum of the file list
    filesync.py digest --content the same, also over every file's content

Output never contains file names: they can hold private information.

Environment: DATA_DIR, PORT, PEERS_HOST, MY_IP, INTERVAL, SETTLE, and
FOLDERS, IGNORE_DIFFERENT, NEWEST, VERIFIED (comma separated folder names),
RECURSIVE (1 to include subfolders), SETTLE_REPLACE (seconds a file must be
left alone before it is replaced), TRUTH_QUERY (SQL returning folder, name,
sha256; connects with the usual PG* variables).
The defaults are Linkding's.
"""

import hashlib
import json
import os
import socket
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer



def listed(name, default=""):
    return tuple(x.strip() for x in os.environ.get(name, default).split(",") if x.strip())


FOLDERS = listed("FOLDERS", "assets,favicons,previews")
# Differences in these are expected (refreshed in place) and not counted.
IGNORE_DIFFERENT = listed("IGNORE_DIFFERENT", "favicons")
NEWEST = listed("NEWEST")
VERIFIED = listed("VERIFIED")
RECURSIVE = os.environ.get("RECURSIVE") == "1"
SETTLE_REPLACE = int(os.environ.get("SETTLE_REPLACE", "300"))
# Replaced files of VERIFIED folders, named by their checksum.
KEPT = ".replaced"
# Written once this node has had everything a complete node had. Linkding does
# not start on a node without it, such as one with a new disk.
MARKER = ".complete"
PART_PREFIX = ".sync-"
CHUNK = 256 * 1024
# Gives up on a peer for this pass after this many failures in a row.
MAX_FAILURES = 5


def log(message):
    print(message, flush=True)


def safe_name(name):
    # .tmp: a snapshot that single-file is still writing.
    return (
        bool(name)
        and not name.startswith(".")
        and not name.endswith(".tmp")
        and "/" not in name
        and "\0" not in name
    )


def safe_part(part):
    """One component of a name in a recursive folder. Titles may start with a dot."""
    return bool(part) and part not in (".", "..") and "\0" not in part and not part.startswith(PART_PREFIX)


def safe_path(name):
    if not RECURSIVE:
        return safe_name(name)
    return all(safe_part(part) for part in name.split("/"))


def inside(folder_path, name):
    """The path of `name`, unless a symlinked directory leads out of the folder."""
    path = os.path.join(folder_path, name)
    if RECURSIVE:
        real = os.path.realpath(folder_path)
        if os.path.commonpath([real, os.path.realpath(os.path.dirname(path))]) != real:
            return None
    return path


def names_in(folder_path):
    if not RECURSIVE:
        try:
            return [n for n in os.listdir(folder_path) if safe_name(n)]
        except FileNotFoundError:
            return []
    found = []
    for parent, _, files in os.walk(folder_path):
        relative = os.path.relpath(parent, folder_path)
        for name in files:
            joined = name if relative == "." else f"{relative}/{name}"
            if safe_path(joined):
                found.append(joined)
    return found


def eligible(path, settle, changed=False):
    """Size of a file that is safe to hand out, else None.

    Apps write files in place, so one changed less than `settle` seconds
    ago may be half written, and a copy of it would be kept for good.
    `changed` also looks at the change time, for apps that move a file in and
    keep its old modification time.
    """
    try:
        info = os.lstat(path)
    except OSError:
        return None
    if not (info.st_mode & 0o170000 == 0o100000) or info.st_size == 0:
        return None
    newest = max(info.st_mtime, info.st_ctime) if changed else info.st_mtime
    if time.time() - newest < settle:
        return None
    return info.st_size


_hashes = {}


def file_hash(path):
    """SHA-256 of a file, computed again only when the file changes."""
    info = os.stat(path)
    key = (info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_ino)
    known = _hashes.get(path)
    if known and known[0] == key:
        return known[1]
    with open(path, "rb") as source:
        value = hashlib.file_digest(source, "sha256").hexdigest()
    _hashes[path] = (key, value)
    return value


def kept_hashes(root):
    try:
        return [n for n in os.listdir(os.path.join(root, KEPT)) if safe_name(n)]
    except FileNotFoundError:
        return []


def manifest(root, settle):
    files, hashes, times = {}, {}, {}
    for folder in FOLDERS:
        folder_path = os.path.join(root, folder)
        found = files[folder] = {}
        checked = folder in VERIFIED or folder in NEWEST
        if checked:
            hashes[folder] = {}
            times[folder] = {}
        for name in names_in(folder_path):
            path = os.path.join(folder_path, name)
            size = eligible(path, settle, checked)
            if size is None:
                continue
            if checked:
                try:
                    hashes[folder][name] = file_hash(path)
                    times[folder][name] = os.stat(path).st_mtime_ns
                except OSError:
                    continue
            found[name] = size
    out = {"complete": os.path.exists(os.path.join(root, MARKER)), "files": files}
    if hashes:
        out.update(sha256=hashes, mtime=times, kept=kept_hashes(root))
    return out


class Handler(BaseHTTPRequestHandler):
    timeout = 60

    def do_GET(self):
        root, settle = self.server.root, self.server.settle
        if self.path == "/healthz":
            return self.reply(b"ok\n", "text/plain")
        if self.path == "/manifest":
            return self.reply(json.dumps(manifest(root, settle)).encode(), "application/json")
        parts = self.path.split("/")
        if len(parts) == 4 and parts[1] == "file" and parts[2] in FOLDERS:
            name = urllib.parse.unquote(parts[3], errors="surrogateescape")
            if safe_path(name):
                path = inside(os.path.join(root, parts[2]), name)
                checked = parts[2] in VERIFIED or parts[2] in NEWEST
                size = eligible(path, settle, checked) if path else None
                if size is not None:
                    return self.send_file(path, size)
        if len(parts) == 3 and parts[1] == "kept" and VERIFIED and safe_name(parts[2]):
            path = os.path.join(root, KEPT, parts[2])
            size = eligible(path, 0)
            if size is not None:
                return self.send_file(path, size)
        self.send_error(404)

    def reply(self, body, kind):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path, size):
        with open(path, "rb") as source:
            self.send_response(200)
            self.send_header("Content-Length", str(size))
            self.end_headers()
            left = size
            while left and (chunk := source.read(min(CHUNK, left))):
                self.wfile.write(chunk)
                left -= len(chunk)

    def log_message(self, *args):  # request lines hold file names
        pass


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, root, settle):
        self.root, self.settle = root, settle
        super().__init__(address, Handler)

    def handle_error(self, request, client_address):
        log(f"serving failed: {type(sys.exc_info()[1]).__name__}")


def download(url, folder_path, size, timeout):
    """Download into a temporary file and return its path."""
    handle, part = tempfile.mkstemp(prefix=PART_PREFIX, dir=folder_path)
    try:
        with os.fdopen(handle, "wb") as sink:
            with urllib.request.urlopen(url, timeout=timeout) as response:
                got = 0
                while chunk := response.read(CHUNK):
                    got += len(chunk)
                    sink.write(chunk)
            if size is not None and got != size:
                raise OSError("size does not match the manifest")
            os.fchmod(sink.fileno(), 0o644)
            sink.flush()
            os.fsync(sink.fileno())
    except BaseException:
        os.unlink(part)
        raise
    return part


def fetch(url, folder_path, name, size, timeout, sha256=None, mtime_ns=None):
    """Download into a temporary file, then give it its name only if free."""
    target = inside(folder_path, name)
    if target is None:
        raise OSError("name leads outside the folder")
    part = download(url, folder_path, size, timeout)
    try:
        if sha256 and file_hash(part) != sha256:
            raise OSError("content does not match the manifest")
        if mtime_ns:
            os.utime(part, ns=(mtime_ns, mtime_ns))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        try:
            # link(), unlike rename(), fails if the name is taken.
            os.link(part, target)
        except FileExistsError:
            return False
        return True
    finally:
        _hashes.pop(part, None)
        os.unlink(part)


def keep(root, path):
    """Keep a copy of a file that is about to be replaced."""
    os.makedirs(os.path.join(root, KEPT), exist_ok=True)
    try:
        os.link(path, os.path.join(root, KEPT, file_hash(path)))
    except FileExistsError:
        pass
    fsync_dir(os.path.join(root, KEPT))


def url_of(peer, folder, name):
    return f"{peer}/file/{folder}/{urllib.parse.quote(name, safe='', errors='surrogateescape')}"


def file_url(path):
    return "file://" + urllib.parse.quote(os.path.abspath(path), errors="surrogateescape")


def sources(root, peers, wanted):
    """Where content with this checksum can be had: this node first, then peers."""
    local = os.path.join(root, KEPT, wanted)
    if os.path.isfile(local):
        yield file_url(local)
    for folder in VERIFIED:
        folder_path = os.path.join(root, folder)
        for name in names_in(folder_path):
            path = os.path.join(folder_path, name)
            if eligible(path, 0) is not None and file_hash(path) == wanted:
                yield file_url(path)
    for peer, theirs in peers:
        for folder in VERIFIED:
            for name, value in theirs.get("sha256", {}).get(folder, {}).items():
                if value == wanted:
                    yield url_of(peer, folder, name)
        if wanted in theirs.get("kept", ()):
            yield f"{peer}/kept/{wanted}"


def repair(root, peers, truth, settle, timeout=30):
    """Make the VERIFIED folders match the database. `truth` is {(folder, name): sha256}."""
    result = {"replaced": 0, "restored": 0, "wanted": 0}
    for (folder, name), wanted in truth.items():
        if folder not in VERIFIED or not safe_path(name):
            continue
        folder_path = os.path.join(root, folder)
        os.makedirs(folder_path, exist_ok=True)
        path = inside(folder_path, name)
        if path is None:
            continue
        here = os.path.lexists(path)
        try:
            if here:
                if eligible(path, 0) is not None and file_hash(path) == wanted:
                    continue
                # The app may move a new file in before it commits the checksum.
                if time.time() - os.lstat(path).st_ctime < settle:
                    continue
            found = False
            for url in sources(root, peers, wanted):
                try:
                    part = download(url, folder_path, None, timeout)
                except Exception as error:
                    log(f"copy failed: {type(error).__name__}")
                    continue
                try:
                    if file_hash(part) != wanted:
                        continue
                    os.makedirs(os.path.dirname(path), exist_ok=True)
                    if here:
                        keep(root, path)
                        os.replace(part, path)
                    else:
                        os.link(part, path)
                    fsync_dir(os.path.dirname(path))
                    result["replaced" if here else "restored"] += 1
                    found = True
                    break
                finally:
                    _hashes.pop(part, None)
                    if os.path.lexists(part):
                        os.unlink(part)
            if not found:
                result["wanted"] += 1
        except OSError as error:
            log(f"repair failed: {type(error).__name__}")
            result["wanted"] += 1
    return result


def query_truth():
    """{(folder, name): sha256} from the database."""
    import psycopg

    with psycopg.connect(connect_timeout=10, options="-c default_transaction_read_only=on") as db:
        return {(folder, name): value for folder, name, value in db.execute(os.environ["TRUTH_QUERY"])}


def fsync_dir(path):
    handle = os.open(path, os.O_RDONLY)
    try:
        os.fsync(handle)
    finally:
        os.close(handle)


def read_manifest(peer, timeout=30):
    with urllib.request.urlopen(f"{peer}/manifest", timeout=timeout) as response:
        return json.load(response)


def pull(root, peer, theirs=None, timeout=30):
    """Copy what `peer` (http://host:port) has and this node lacks."""
    theirs = theirs or read_manifest(peer, timeout)
    result = {"copied": 0, "different": 0, "failed": 0, "complete": theirs["complete"]}
    in_a_row = 0
    for folder in FOLDERS:
        folder_path = os.path.join(root, folder)
        os.makedirs(folder_path, exist_ok=True)
        added = set()
        hashes = theirs.get("sha256", {}).get(folder, {})
        times = theirs.get("mtime", {}).get(folder, {})
        for name, size in theirs["files"].get(folder, {}).items():
            if not safe_path(name):
                continue
            path = inside(folder_path, name)
            if path is None:
                result["failed"] += 1
                continue
            try:
                here = os.lstat(path)
            except FileNotFoundError:
                here = None
            except OSError:
                result["failed"] += 1
                continue
            url = url_of(peer, folder, name)
            newer = False
            if here is not None:
                if folder in NEWEST:
                    newer = times.get(name, 0) > here.st_mtime_ns and file_hash(path) != hashes.get(name)
                elif folder in VERIFIED:
                    # Which one is right is for repair() and the database.
                    if file_hash(path) != hashes.get(name):
                        result["different"] += 1
                elif here.st_size != size and folder not in IGNORE_DIFFERENT:
                    result["different"] += 1
                if not newer:
                    continue
            try:
                if newer:
                    part = download(url, folder_path, size, timeout)
                    try:
                        if file_hash(part) != hashes.get(name):
                            raise OSError("content does not match the manifest")
                        os.utime(part, ns=(times[name], times[name]))
                        os.replace(part, path)
                    finally:
                        _hashes.pop(part, None)
                        if os.path.lexists(part):
                            os.unlink(part)
                    copied = True
                elif hashes or times:
                    copied = fetch(url, folder_path, name, size, timeout, hashes.get(name), times.get(name))
                else:
                    copied = fetch(url, folder_path, name, size, timeout)
                if copied:
                    result["copied"] += 1
                    added.add(os.path.dirname(path))
                in_a_row = 0
            except Exception as error:  # the message could hold the name
                result["failed"] += 1
                in_a_row += 1
                log(f"copy failed: {type(error).__name__}")
                if in_a_row >= MAX_FAILURES:
                    return result
        for directory in added:
            fsync_dir(directory)
    return result


def sync_once(root, peers):
    """One pass over every peer. Returns totals for the log."""
    totals = {"peers": 0, "copied": 0, "different": 0, "failed": 0}
    listings = []
    for peer in peers:
        try:
            listings.append((peer, read_manifest(peer)))
        except Exception as error:
            log(f"peer unavailable: {type(error).__name__}")
    # Repair first, so that a missing file is filled with the right content
    # before the add-only copy would put any content there.
    if VERIFIED:
        try:
            truth = query_truth()
        except Exception as error:
            log(f"database unavailable, nothing is replaced: {type(error).__name__}")
        else:
            totals.update(repair(root, listings, truth, SETTLE_REPLACE))
    for peer, listing in listings:
        try:
            result = pull(root, peer, listing)
        except Exception as error:
            log(f"peer unavailable: {type(error).__name__}")
            continue
        totals["peers"] += 1
        for key in ("copied", "different", "failed"):
            totals[key] += result[key]
        marker = os.path.join(root, MARKER)
        # Only if missing: the seeded one belongs to root and cannot be opened.
        if result["complete"] and not result["failed"] and not os.path.exists(marker):
            with open(marker, "w"):
                pass
    return totals


def remove_partial_downloads(root):
    """This agent's own leftovers from being stopped mid-download."""
    for folder in FOLDERS:
        path = os.path.join(root, folder)
        os.makedirs(path, exist_ok=True)
        parents = [p for p, _, _ in os.walk(path)] if RECURSIVE else [path]
        for parent in parents:
            for name in os.listdir(parent):
                if name.startswith(PART_PREFIX):
                    os.unlink(os.path.join(parent, name))


def peer_urls(host, port, my_ip):
    try:
        found = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
    except socket.gaierror:
        return []
    return [f"http://{ip}:{port}" for ip in sorted({a[4][0] for a in found}) if ip != my_ip]


def digest(root, content):
    for folder in FOLDERS:
        path = os.path.join(root, folder)
        names = sorted(names_in(path)) if os.path.isdir(path) else []
        total, out = 0, hashlib.sha256()
        for name in names:
            file_path = os.path.join(path, name)
            size = os.path.getsize(file_path)
            total += size
            out.update(os.fsencode(name) + b"\0" + str(size).encode() + b"\0")
            if content:
                with open(file_path, "rb") as source:
                    out.update(hashlib.file_digest(source, "sha256").digest())
        log(f"{folder:9} files {len(names):6}  bytes {total:12}  checksum {out.hexdigest()[:16]}")
    log(f"complete: {os.path.exists(os.path.join(root, MARKER))}")


def main(argv):
    root = os.environ.get("DATA_DIR", "/data")
    if argv[:1] == ["digest"]:
        digest(root, "--content" in argv)
        return
    port = int(os.environ.get("PORT", "8081"))
    interval = int(os.environ.get("INTERVAL", "60"))
    settle = int(os.environ.get("SETTLE", "60"))
    host, my_ip = os.environ["PEERS_HOST"], os.environ["MY_IP"]

    remove_partial_downloads(root)
    server = Server(("0.0.0.0", port), root, settle)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    previous = None
    while True:
        try:
            totals = sync_once(root, peer_urls(host, port, my_ip))
        except Exception as error:
            log(f"pass failed: {type(error).__name__}")
        else:
            if totals != previous or totals["copied"] or totals.get("replaced") or totals.get("restored"):
                log("pass: " + "  ".join(f"{k} {v}" for k, v in totals.items()))
            previous = totals
        time.sleep(interval)


if __name__ == "__main__":
    main(sys.argv[1:])
