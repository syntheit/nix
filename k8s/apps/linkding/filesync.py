#!/usr/bin/env python3
"""Keep a full copy of Linkding's saved files on every node.

One agent runs per node. It serves its own files read-only and, every minute,
copies from the other agents whatever it does not have yet. It only ever adds:
an existing file is never overwritten and nothing is deleted, so a node that
comes back after a failure can bring files in but cannot damage any.

Consequence: a file that Linkding deletes is copied back from the other nodes
and stays as an unused file.

    filesync.py                  run the agent
    filesync.py digest           count, size and checksum of the file list
    filesync.py digest --content the same, also over every file's content

Output never contains file names: they are made from bookmarked addresses.

Environment: DATA_DIR, PORT, PEERS_HOST, MY_IP, INTERVAL, SETTLE.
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

# tasks.sqlite3 and secretkey.txt are per node or come from a Secret.
FOLDERS = ("assets", "favicons", "previews")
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


def eligible(path, settle):
    """Size of a file that is safe to hand out, else None.

    Linkding writes files in place, so one changed less than `settle` seconds
    ago may be half written, and a copy of it would be kept for good.
    """
    try:
        info = os.lstat(path)
    except OSError:
        return None
    if not (info.st_mode & 0o170000 == 0o100000) or info.st_size == 0:
        return None
    if time.time() - info.st_mtime < settle:
        return None
    return info.st_size


def manifest(root, settle):
    files = {}
    for folder in FOLDERS:
        found = files[folder] = {}
        try:
            names = os.listdir(os.path.join(root, folder))
        except FileNotFoundError:
            continue
        for name in names:
            if not safe_name(name):
                continue
            size = eligible(os.path.join(root, folder, name), settle)
            if size is not None:
                found[name] = size
    return {"complete": os.path.exists(os.path.join(root, MARKER)), "files": files}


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
            path = os.path.join(root, parts[2], name)
            if safe_name(name):
                size = eligible(path, settle)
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


def fetch(url, folder_path, name, size, timeout):
    """Download into a temporary file, then give it its name only if free."""
    handle, part = tempfile.mkstemp(prefix=PART_PREFIX, dir=folder_path)
    try:
        with os.fdopen(handle, "wb") as sink:
            with urllib.request.urlopen(url, timeout=timeout) as response:
                got = 0
                while chunk := response.read(CHUNK):
                    got += len(chunk)
                    sink.write(chunk)
            if got != size:
                raise OSError("size does not match the manifest")
            os.fchmod(sink.fileno(), 0o644)
            sink.flush()
            os.fsync(sink.fileno())
        try:
            # link(), unlike rename(), fails if the name is taken.
            os.link(part, os.path.join(folder_path, name))
        except FileExistsError:
            return False
        return True
    finally:
        os.unlink(part)


def fsync_dir(path):
    handle = os.open(path, os.O_RDONLY)
    try:
        os.fsync(handle)
    finally:
        os.close(handle)


def pull(root, peer, timeout=30):
    """Copy what `peer` (http://host:port) has and this node lacks."""
    with urllib.request.urlopen(f"{peer}/manifest", timeout=timeout) as response:
        theirs = json.load(response)
    result = {"copied": 0, "different": 0, "failed": 0, "complete": theirs["complete"]}
    in_a_row = 0
    for folder in FOLDERS:
        folder_path = os.path.join(root, folder)
        os.makedirs(folder_path, exist_ok=True)
        added = False
        for name, size in theirs["files"].get(folder, {}).items():
            if not safe_name(name):
                continue
            try:
                here = os.lstat(os.path.join(folder_path, name))
            except FileNotFoundError:
                here = None
            except OSError:
                result["failed"] += 1
                continue
            if here is not None:
                # Favicons are refreshed in place, so theirs may differ.
                if here.st_size != size and folder != "favicons":
                    result["different"] += 1
                continue
            url = f"{peer}/file/{folder}/{urllib.parse.quote(name, errors='surrogateescape')}"
            try:
                if fetch(url, folder_path, name, size, timeout):
                    result["copied"] += 1
                    added = True
                in_a_row = 0
            except Exception as error:  # the message could hold the name
                result["failed"] += 1
                in_a_row += 1
                log(f"copy failed: {type(error).__name__}")
                if in_a_row >= MAX_FAILURES:
                    return result
        if added:
            fsync_dir(folder_path)
    return result


def sync_once(root, peers):
    """One pass over every peer. Returns totals for the log."""
    totals = {"peers": 0, "copied": 0, "different": 0, "failed": 0}
    for peer in peers:
        try:
            result = pull(root, peer)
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
        for name in os.listdir(path):
            if name.startswith(PART_PREFIX):
                os.unlink(os.path.join(path, name))


def peer_urls(host, port, my_ip):
    try:
        found = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
    except socket.gaierror:
        return []
    return [f"http://{ip}:{port}" for ip in sorted({a[4][0] for a in found}) if ip != my_ip]


def digest(root, content):
    for folder in FOLDERS:
        path = os.path.join(root, folder)
        names = sorted(n for n in os.listdir(path) if safe_name(n)) if os.path.isdir(path) else []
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
            if totals != previous or totals["copied"]:
                log("pass: " + "  ".join(f"{k} {v}" for k, v in totals.items()))
            previous = totals
        time.sleep(interval)


if __name__ == "__main__":
    main(sys.argv[1:])
