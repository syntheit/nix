"""python3 -m unittest discover -s k8s/apps/linkding"""

import contextlib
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


if __name__ == "__main__":
    unittest.main()
