"""python3 -m unittest discover -s k8s/infrastructure/configs/databases/primary-guard

Each test starts from a cluster that should be moved (primary on vista, both US
replicas fit) and breaks one thing."""

import contextlib
import io
import json
import threading
import unittest
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

import primary_guard as guard

NOW = datetime(2026, 12, 25, 12, 0, 0, tzinfo=timezone.utc)


def stamp(seconds_ago):
    return (NOW - timedelta(seconds=seconds_ago)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def pod(name, node, ip):
    return {
        "metadata": {"name": name},
        "spec": {"nodeName": node},
        "status": {"podIP": ip, "conditions": [{"type": "Ready", "status": "True"}]},
    }


class Fake:
    """The API server and the primary's metrics."""

    def __init__(self):
        self.cluster = {
            "metadata": {"resourceVersion": "100", "generation": 1, "annotations": {}},
            "spec": {"instances": 3},
            "status": {
                "phase": guard.HEALTHY,
                "currentPrimary": "main-2",
                "targetPrimary": "main-2",
                "currentPrimaryTimestamp": stamp(3600),
                "readyInstances": 3,
                "conditions": [
                    {"type": "Initialized", "status": "True"},
                    {"type": "Ready", "status": "True", "lastTransitionTime": "old"},
                ],
            },
        }
        self.pods = {
            "main-1": pod("main-1", "harbor", "10.0.0.1"),
            "main-2": pod("main-2", "vista", "10.0.0.2"),
            "main-3": pod("main-3", "bedrock", "10.0.0.3"),
        }
        self.nodes = {"bedrock": {"spec": {}}, "harbor": {"spec": {}}}
        self.slots = {"_cnpg_main_1": (1, 0), "_cnpg_main_3": (1, 7656)}
        self.patches = []
        self.scraped = []
        self.conflict = False
        self.log = ""

    def request(self, method, path, body=None):
        if method == "PATCH":
            assert path == guard.CLUSTER_PATH + "/status", path
            if self.conflict:
                raise guard.Conflict
            self.patches.append(body)
            return {}
        if path == guard.CLUSTER_PATH:
            return self.cluster
        if path == guard.PODS_PATH:
            return {"items": list(self.pods.values())}
        return self.nodes[path.removeprefix("/api/v1/nodes/")]

    def metrics(self, ip):
        self.scraped.append(ip)
        lines = ['# TYPE cnpg_pg_replication_slots_active gauge']
        for slot, (active, lag) in self.slots.items():
            labels = f'database="",slot_name="{slot}",slot_type="physical"'
            lines.append(f"cnpg_pg_replication_slots_active{{{labels}}} {active}")
            lines.append(f"cnpg_pg_replication_slots_pg_wal_lsn_diff{{{labels}}} {lag}")
        return "\n".join(lines) + "\n"

    def run(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            guard.run(self, self.metrics, NOW)
        self.log = out.getvalue()
        return [p["status"]["targetPrimary"] for p in self.patches]


class GuardTest(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.status = self.fake.cluster["status"]

    def refused(self, why):
        self.assertEqual(self.fake.run(), [])
        self.assertIn(why, self.fake.log)
        self.assertEqual(len(self.fake.log.splitlines()), 1)

    def not_ready(self, name):
        self.fake.pods[name]["status"]["conditions"][0]["status"] = "False"

    def test_moves_to_bedrock_over_harbor(self):
        self.assertEqual(self.fake.run(), ["main-3"])
        self.assertEqual(self.fake.scraped, ["10.0.0.2"])

    def test_harbor_when_bedrock_not_ready(self):
        self.not_ready("main-3")
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_primary_on_preferred_node_stays(self):
        for node in guard.PREFERRED_NODES:
            fake = Fake()
            fake.pods["main-2"]["spec"]["nodeName"] = node
            self.assertEqual(fake.run(), [], node)
            self.assertIn("nothing to do", fake.log)

    def test_unknown_primary_node(self):
        del self.fake.pods["main-2"]["spec"]["nodeName"]
        self.refused("cannot tell which node")

    def test_fenced(self):
        self.fake.cluster["metadata"]["annotations"][guard.FENCED] = '["main-3"]'
        self.refused("fenced")

    def test_no_resource_version(self):
        del self.fake.cluster["metadata"]["resourceVersion"]
        self.refused("no resourceVersion")

    def test_phase_not_healthy(self):
        self.status["phase"] = "Upgrading cluster"
        self.refused("phase is")

    def test_switchover_or_failover_running(self):
        for target in ("main-1", "pending"):
            self.status["targetPrimary"] = target
            self.refused("primary is changing")

    def test_not_all_instances_ready(self):
        self.status["readyInstances"] = 2
        self.refused("2 of 3")

    def test_unknown_instance_count(self):
        del self.fake.cluster["spec"]["instances"]
        del self.status["readyInstances"]
        self.refused("None of None")

    def test_primary_too_new(self):
        self.status["currentPrimaryTimestamp"] = stamp(599)
        self.refused("has been primary for 599s")

    def test_primary_old_enough(self):
        self.status["currentPrimaryTimestamp"] = stamp(600)
        self.assertEqual(self.fake.run(), ["main-3"])

    def test_bad_timestamp(self):
        for value in (None, "", "yesterday", "2026-12-25T01:00:00", 5):
            self.status["currentPrimaryTimestamp"] = value
            self.refused("cannot read currentPrimaryTimestamp")

    def test_primary_without_ip(self):
        del self.fake.pods["main-2"]["status"]["podIP"]
        self.refused("has no IP")

    def test_no_ready_target(self):
        self.not_ready("main-1")
        self.not_ready("main-3")
        self.refused("it is not ready")

    def test_terminating_target(self):
        self.fake.pods["main-3"]["metadata"]["deletionTimestamp"] = stamp(1)
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_never_a_node_off_the_list(self):
        self.not_ready("main-1")
        self.not_ready("main-3")
        self.fake.pods["main-4"] = pod("main-4", "tokyo", "10.0.0.4")
        self.fake.nodes["tokyo"] = {"spec": {}}
        self.fake.slots["_cnpg_main_4"] = (1, 0)
        self.refused("no target")

    def test_cordoned_target(self):
        self.fake.nodes["bedrock"]["spec"]["unschedulable"] = True
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_draining_target(self):
        self.fake.nodes["bedrock"]["spec"]["taints"] = [{"key": "karpenter.sh/disrupted"}]
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_target_not_streaming(self):
        self.fake.slots["_cnpg_main_3"] = (0, 0)
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_target_behind(self):
        self.fake.slots["_cnpg_main_3"] = (1, guard.MAX_LAG_BYTES + 1)
        self.assertEqual(self.fake.run(), ["main-1"])

    def test_unknown_lag(self):
        for lag in ("NaN", "-1", "what"):
            fake = Fake()
            fake.slots = {"_cnpg_main_3": (1, lag)}
            self.assertEqual(fake.run(), [], lag)

    def test_no_slot_in_metrics(self):
        self.fake.slots = {}
        self.refused("no usable")

    def test_custom_slot_prefix(self):
        self.fake.cluster["spec"]["replicationSlots"] = {"highAvailability": {"slotPrefix": "ha_"}}
        self.fake.slots = {"ha_main_3": (1, 0)}
        self.assertEqual(self.fake.run(), ["main-3"])

    def test_conflict(self):
        self.fake.conflict = True
        self.assertEqual(self.fake.run(), [])
        self.assertIn("changed while deciding", self.fake.log)
        self.assertNotIn("asked CloudNativePG", self.fake.log)

    def test_patch_is_what_promote_sends(self):
        self.fake.run()
        self.assertEqual(
            self.fake.patches,
            [
                {
                    "metadata": {"resourceVersion": "100"},
                    "status": {
                        "targetPrimary": "main-3",
                        "targetPrimaryTimestamp": "2026-12-25T12:00:00.000000Z",
                        "phase": "Switchover in progress",
                        "phaseReason": "Switching over to main-3",
                        "conditions": [
                            {"type": "Initialized", "status": "True"},
                            {
                                "type": "Ready",
                                "status": "False",
                                "reason": "ClusterIsNotReady",
                                "message": "Cluster Is Not Ready",
                                "observedGeneration": 1,
                                "lastTransitionTime": "2026-12-25T12:00:00Z",
                            },
                        ],
                    },
                }
            ],
        )


class ApiTest(unittest.TestCase):
    """The real HTTP client against a local server."""

    def setUp(self):
        seen = self.seen = []
        answer = self.answer = {"code": 200}

        class Handler(BaseHTTPRequestHandler):
            def do_PATCH(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                seen.append((self.path, self.headers["Content-Type"],
                             self.headers["Authorization"], json.loads(body)))
                self.send_response(answer["code"])
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.api = guard.Api(f"http://127.0.0.1:{server.server_address[1]}", "t0ken")

    def test_merge_patch(self):
        self.api.request("PATCH", "/x/status", {"a": 1})
        self.assertEqual(
            self.seen, [("/x/status", "application/merge-patch+json", "Bearer t0ken", {"a": 1})]
        )

    def test_409_is_a_conflict(self):
        self.answer["code"] = 409
        with self.assertRaises(guard.Conflict):
            self.api.request("PATCH", "/x", {})

    def test_other_errors_fail(self):
        self.answer["code"] = 403
        with self.assertRaisesRegex(RuntimeError, "HTTP 403"):
            self.api.request("PATCH", "/x", {})

    def test_main_exits_nonzero_on_api_failure(self):
        with mock.patch("builtins.open", side_effect=OSError("no token")):
            with contextlib.redirect_stderr(io.StringIO()) as err:
                with mock.patch.object(guard.sys, "stdout", mock.Mock()):
                    with self.assertRaises(SystemExit) as stop:
                        guard.main()
        self.assertEqual(stop.exception.code, 1)
        self.assertIn("error: OSError", err.getvalue())


if __name__ == "__main__":
    unittest.main()
