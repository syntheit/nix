"""python3 -m unittest discover -s k8s/components/filesync

SyncTest is the default behaviour with flat folders (Linkding), RecursiveTest
the same with subfolders, ModeTest is NEWEST and VERIFIED."""

import contextlib
import hashlib
import io
import os
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from unittest import mock

import filesync


class Node:
    def __init__(self, complete=True):
        self.dir = tempfile.TemporaryDirectory()
        self.root = self.dir.name
        for folder in filesync.FOLDERS:
            os.mkdir(os.path.join(self.root, folder))
        if complete:
            open(os.path.join(self.root, filesync.MARKER), "w").close()
        self.server = None
        self.start()

    def start(self, settle=30):
        self.server = filesync.Server(("127.0.0.1", 0), self.root, settle)
        threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def stop(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.server = None

    def path(self, name, folder="assets"):
        return os.path.join(self.root, folder, name)

    def write(self, name, data, folder="assets", age=3600):
        with open(self.path(name, folder), "wb") as sink:
            sink.write(data)
        then = time.time() - age
        os.utime(self.path(name, folder), (then, then))

    def files(self, folder="assets"):
        out = {}
        for name in os.listdir(os.path.join(self.root, folder)):
            with open(self.path(name, folder), "rb") as source:
                out[name] = source.read()
        return out

    def complete(self):
        return os.path.exists(os.path.join(self.root, filesync.MARKER))


def sync(node, *others):
    with contextlib.redirect_stdout(io.StringIO()) as out:
        totals = filesync.sync_once(node.root, [o.url for o in others])
    totals["log"] = out.getvalue()
    return totals


class SyncTest(unittest.TestCase):
    def node(self, **kwargs):
        node = Node(**kwargs)
        self.addCleanup(node.dir.cleanup)
        self.addCleanup(node.stop)
        return node

    def cluster(self):
        nodes = [self.node() for _ in range(3)]
        nodes[0].write("old.html.gz", b"old")
        self.round(nodes)
        return nodes

    def round(self, alive):
        for node in alive:
            sync(node, *[o for o in alive if o is not node])

    def test_every_node_gets_every_file_in_every_folder(self):
        a, b, c = self.node(), self.node(), self.node()
        a.write("one.gz", b"1")
        b.write("two.png", b"22", folder="favicons")
        c.write("three.jpg", b"333", folder="previews")
        self.round([a, b, c])
        for node in (a, b, c):
            self.assertEqual(node.files(), {"one.gz": b"1"})
            self.assertEqual(node.files("favicons"), {"two.png": b"22"})
            self.assertEqual(node.files("previews"), {"three.jpg": b"333"})

    def test_a_node_that_comes_back_exchanges_files_and_loses_none(self):
        a, b, c = self.cluster()
        a.write("never-copied.gz", b"saved just before A died")
        a.stop()
        b.write("while-a-was-down.gz", b"saved on B")
        self.round([b, c])
        self.assertNotIn("never-copied.gz", b.files())
        self.assertEqual(sync(b, a, c)["peers"], 1)  # A is unreachable

        a.start()
        self.round([a, b, c])
        expected = {
            "old.html.gz": b"old",
            "never-copied.gz": b"saved just before A died",
            "while-a-was-down.gz": b"saved on B",
        }
        for node in (a, b, c):
            self.assertEqual(node.files(), expected)

    def test_a_name_with_different_content_is_left_alone_on_both_sides(self):
        a, b = self.node(), self.node()
        a.write("same.gz", b"mine")
        b.write("same.gz", b"theirs, longer")
        self.assertEqual(sync(a, b)["different"], 1)
        sync(b, a)
        self.assertEqual(a.files(), {"same.gz": b"mine"})
        self.assertEqual(b.files(), {"same.gz": b"theirs, longer"})

    def test_a_name_taken_during_the_download_is_not_replaced(self):
        a, b = self.node(), self.node()
        b.write("race.gz", b"from the peer")
        real_link = os.link

        def linkding_writes_first(src, dst):
            a.write("race.gz", b"written by linkding")
            real_link(src, dst)

        with mock.patch.object(filesync.os, "link", linkding_writes_first):
            self.assertEqual(sync(a, b)["copied"], 0)
        self.assertEqual(a.files(), {"race.gz": b"written by linkding"})

    def test_a_deleted_file_comes_back_from_the_peers(self):
        a, b, c = self.cluster()
        os.remove(a.path("old.html.gz"))
        for node in (b, c):  # a copy is offered once it has settled
            os.utime(node.path("old.html.gz"), (0, 0))
        self.round([a, b, c])
        for node in (a, b, c):
            self.assertEqual(node.files(), {"old.html.gz": b"old"})

    def test_unfinished_and_odd_files_are_not_handed_out(self):
        a, b = self.node(), self.node()
        a.write("just-written.gz", b"half", age=0)
        a.write("snapshot.tmp", b"single-file output")
        a.write("empty.gz", b"")
        a.write(".sync-leftover", b"partial")
        a.write("target", b"x", folder="previews")
        os.symlink(a.path("target", "previews"), a.path("link.gz"))
        os.utime(a.path("link.gz"), (0, 0), follow_symlinks=False)
        sync(b, a)
        self.assertEqual(b.files(), {})
        for name in ("just-written.gz", "snapshot.tmp", "empty.gz", ".sync-leftover", "link.gz"):
            with self.assertRaises(urllib.error.HTTPError, msg=name):
                urllib.request.urlopen(f"{a.url}/file/assets/{name}")

    def test_only_the_three_folders_are_served(self):
        a = self.node()
        with open(os.path.join(a.root, "secret"), "w") as sink:
            sink.write("x")
        os.utime(os.path.join(a.root, "secret"), (0, 0))
        for path in ("/file/assets/..%2Fsecret", "/file/assets/../secret", "/file/./secret", "/file/assets/%2E%2E%2Fsecret", "/secret"):
            with self.assertRaises(urllib.error.HTTPError, msg=path):
                urllib.request.urlopen(a.url + path)

    def test_a_peer_cannot_write_outside_the_folders(self):
        a, b = self.node(), self.node()
        names = ["../escaped", "/tmp/escaped", "sub/escaped", ".hidden", "x.tmp", ""]
        evil = {"complete": True, "files": {"assets": dict.fromkeys(names, 1), "..": {"x": 1}}}
        with mock.patch.object(filesync, "manifest", return_value=evil):
            with mock.patch.object(filesync, "fetch") as fetch:
                sync(a, b)
        fetch.assert_not_called()

    def test_a_short_download_leaves_nothing(self):
        a, b = self.node(), self.node()
        b.write("cut.gz", b"1234")
        real = filesync.manifest

        def claims_more(root, settle):
            listing = real(root, settle)
            listing["files"]["assets"] = {"cut.gz": 10}
            return listing

        with mock.patch.object(filesync, "manifest", claims_more):
            self.assertEqual(sync(a, b)["failed"], 1)
        self.assertEqual(a.files(), {})

    def test_complete_only_after_everything_from_a_complete_peer(self):
        new, other_new, full = self.node(complete=False), self.node(complete=False), self.node()
        full.write("a.gz", b"a")
        full.stop()
        sync(new, other_new, full)
        self.assertFalse(new.complete(), "another new node proves nothing")

        full.start()
        with mock.patch.object(filesync, "fetch", side_effect=OSError("disk full")):
            sync(new, full)
        self.assertFalse(new.complete(), "a failed copy")

        sync(new, full)
        self.assertTrue(new.complete())
        self.assertEqual(new.files(), {"a.gz": b"a"})

    def test_a_seeded_marker_it_cannot_write_does_not_stop_the_pass(self):
        a, b = self.node(), self.node()
        os.chmod(os.path.join(a.root, filesync.MARKER), 0o444)
        b.write("a.gz", b"a")
        self.assertEqual(sync(a, b)["copied"], 1)

    def test_partial_downloads_of_its_own_are_cleared_at_start(self):
        a = self.node()
        a.write(".sync-abc", b"partial")
        a.write("keep.gz", b"k")
        filesync.remove_partial_downloads(a.root)
        self.assertEqual(a.files(), {"keep.gz": b"k"})

    def test_logs_never_name_a_file(self):
        a, b = self.node(), self.node()
        b.write("private-address.gz", b"x")
        with mock.patch.object(filesync.os, "link", side_effect=PermissionError("private-address.gz")):
            out = sync(a, b)["log"]
        self.assertIn("PermissionError", out)
        self.assertNotIn("private-address", out)


class RecursiveTest(unittest.TestCase):
    """RECURSIVE=1 with nothing else set: add only, subfolders included."""

    def setUp(self):
        for name, value in {"FOLDERS": ("storage",), "RECURSIVE": True}.items():
            patch = mock.patch.object(filesync, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def node(self):
        node = Node()
        self.addCleanup(node.dir.cleanup)
        self.addCleanup(node.stop)
        return node

    def put(self, node, name, data):
        os.makedirs(os.path.dirname(node.path(name, "storage")), exist_ok=True)
        node.write(name, data, folder="storage")

    def read(self, node, name):
        with open(node.path(name, "storage"), "rb") as source:
            return source.read()

    def test_nested_files_travel_and_are_never_overwritten(self):
        a, b = self.node(), self.node()
        self.put(a, "one/two/.a file.tmp", b"nested")
        self.put(a, "one/same", b"mine")
        self.put(b, "one/same", b"theirs, longer")
        out = sync(b, a)
        self.assertEqual((out["copied"], out["different"], out["failed"]), (1, 1, 0))
        self.assertEqual(self.read(b, "one/two/.a file.tmp"), b"nested")
        self.assertEqual(self.read(b, "one/same"), b"theirs, longer")


def sha(data):
    return hashlib.sha256(data).hexdigest()


class ModeTest(unittest.TestCase):
    """originals and archive are VERIFIED, thumbnails NEWEST."""

    def setUp(self):
        self.truth = {}
        self.broken = False

        def query():
            if self.broken:
                raise OSError("no database")
            return dict(self.truth)

        for name, value in {
            "FOLDERS": ("originals", "archive", "thumbnails"),
            "IGNORE_DIFFERENT": (),
            "VERIFIED": ("originals", "archive"),
            "NEWEST": ("thumbnails",),
            "RECURSIVE": True,
            "SETTLE_REPLACE": 0,
            "query_truth": query,
        }.items():
            patch = mock.patch.object(filesync, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def node(self, **kwargs):
        node = Node(**kwargs)
        self.addCleanup(node.dir.cleanup)
        self.addCleanup(node.stop)
        node.stop()
        node.start(settle=0)
        return node

    def put(self, node, name, data, folder="archive", age=3600):
        os.makedirs(os.path.dirname(node.path(name, folder)), exist_ok=True)
        node.write(name, data, folder=folder, age=age)

    def read(self, node, name, folder="archive"):
        with open(node.path(name, folder), "rb") as source:
            return source.read()

    def kept(self, node):
        path = os.path.join(node.root, filesync.KEPT)
        if not os.path.isdir(path):
            return set()
        out = set()
        for name in os.listdir(path):
            with open(os.path.join(path, name), "rb") as source:
                out.add(source.read())
        return out

    def round(self, *nodes):
        return [sync(n, *[o for o in nodes if o is not n]) for n in nodes]

    def test_a_rewritten_file_replaces_the_old_one_and_keeps_it(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"new ocr")
        self.put(b, "1.pdf", b"old ocr")
        self.truth = {("archive", "1.pdf"): sha(b"new ocr")}
        self.assertEqual(sync(b, a)["replaced"], 1)
        self.assertEqual(self.read(b, "1.pdf"), b"new ocr")
        self.assertEqual(self.kept(b), {b"old ocr"})

    def test_a_returning_stale_node_cannot_bring_old_content_back(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"old", age=10)  # newer by the clock, still wrong
        self.put(b, "1.pdf", b"current", age=3600)
        self.truth = {("archive", "1.pdf"): sha(b"current")}
        self.round(b, a)
        self.assertEqual(self.read(a, "1.pdf"), b"current")
        self.assertEqual(self.read(b, "1.pdf"), b"current")

    def test_nothing_is_replaced_without_the_database(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"one")
        self.put(b, "1.pdf", b"two")
        self.broken = True
        out = sync(b, a)
        self.assertEqual(out["different"], 1)
        self.assertIn("nothing is replaced", out["log"])
        self.assertEqual(self.read(b, "1.pdf"), b"two")

    def test_a_file_nobody_has_right_is_left_alone(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"one")
        self.put(b, "1.pdf", b"two")
        self.truth = {("archive", "1.pdf"): sha(b"lost")}
        self.assertEqual(sync(b, a)["wanted"], 1)
        self.assertEqual(self.read(b, "1.pdf"), b"two")

    def test_a_just_changed_file_is_not_replaced(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"old")
        self.put(b, "1.pdf", b"being written, not committed", age=3600)
        self.truth = {("archive", "1.pdf"): sha(b"old")}
        with mock.patch.object(filesync, "SETTLE_REPLACE", 300):
            sync(b, a)
        self.assertEqual(self.read(b, "1.pdf"), b"being written, not committed")

    def test_a_rename_is_followed_and_the_old_name_stays(self):
        a, b = self.node(), self.node()
        self.put(a, "2026/Bank/a letter.pdf", b"letter", folder="originals")
        self.put(b, "0000001.pdf", b"letter", folder="originals")
        self.truth = {("originals", "2026/Bank/a letter.pdf"): sha(b"letter")}
        self.round(b, a)
        for node in (a, b):
            self.assertEqual(self.read(node, "2026/Bank/a letter.pdf", "originals"), b"letter")
            self.assertEqual(self.read(node, "0000001.pdf", "originals"), b"letter")

    def test_a_replaced_version_can_be_had_back_from_a_peer(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"v2")
        self.put(b, "1.pdf", b"v1")
        self.truth = {("archive", "1.pdf"): sha(b"v2")}
        sync(b, a)  # b keeps v1
        self.truth = {("archive", "1.pdf"): sha(b"v1")}  # an older database
        self.assertEqual(sync(a, b)["replaced"], 1)
        self.assertEqual(self.read(a, "1.pdf"), b"v1")

    def test_deleted_files_come_back_and_dotted_names_travel(self):
        a, b = self.node(), self.node()
        self.put(a, ".hidden title.pdf", b"x", folder="originals")
        self.round(a, b)
        os.remove(a.path(".hidden title.pdf", "originals"))
        self.round(a, b)
        self.assertEqual(self.read(a, ".hidden title.pdf", "originals"), b"x")

    def test_newer_thumbnails_replace_older_ones_and_not_the_reverse(self):
        a, b = self.node(), self.node()
        self.put(a, "1.webp", b"newer", folder="thumbnails", age=100)
        self.put(b, "1.webp", b"older", folder="thumbnails", age=3600)
        self.round(a, b)
        self.assertEqual(self.read(a, "1.webp", "thumbnails"), b"newer")
        self.assertEqual(self.read(b, "1.webp", "thumbnails"), b"newer")
        self.assertEqual(os.stat(a.path("1.webp", "thumbnails")).st_mtime_ns, os.stat(b.path("1.webp", "thumbnails")).st_mtime_ns)

    def test_a_peer_cannot_write_outside_the_folders(self):
        a, b = self.node(), self.node()
        os.symlink("/tmp", a.path("way-out", "originals"))
        names = ["../escaped", "/tmp/escaped", "x/../../escaped", "way-out/escaped", ".", ""]
        evil = {"complete": True, "files": {"originals": dict.fromkeys(names, 1)}}
        with mock.patch.object(filesync, "manifest", return_value=evil):
            with mock.patch.object(filesync, "download") as download:
                sync(a, b)
        download.assert_not_called()
        for path in ("/file/originals/..%2Fsecret", "/file/originals/way-out%2Fx", "/kept/..%2F.complete"):
            with self.assertRaises(urllib.error.HTTPError, msg=path):
                urllib.request.urlopen(a.url + path)

    def test_a_peer_that_sends_something_else_changes_nothing(self):
        a, b = self.node(), self.node()
        self.put(a, "1.pdf", b"not what it says")
        self.put(b, "1.pdf", b"old")
        self.truth = {("archive", "1.pdf"): sha(b"wanted")}
        real = filesync.manifest

        def claims(root, settle):
            listing = real(root, settle)
            listing["sha256"]["archive"]["1.pdf"] = sha(b"wanted")
            return listing

        with mock.patch.object(filesync, "manifest", claims):
            self.assertEqual(sync(b, a)["wanted"], 1)
        self.assertEqual(self.read(b, "1.pdf"), b"old")
        self.assertEqual(os.listdir(os.path.join(b.root, "archive")), ["1.pdf"])

    def test_a_new_node_fills_up_with_the_right_content(self):
        new, full = self.node(complete=False), self.node()
        self.put(full, "a/1.pdf", b"one", folder="originals")
        self.put(full, "1.webp", b"thumb", folder="thumbnails")
        self.truth = {("originals", "a/1.pdf"): sha(b"one")}
        out = sync(new, full)
        self.assertEqual((out["restored"], out["copied"], out["failed"]), (1, 1, 0))
        self.assertTrue(new.complete())


if __name__ == "__main__":
    unittest.main()
