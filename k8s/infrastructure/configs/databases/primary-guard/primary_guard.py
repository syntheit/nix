#!/usr/bin/env python3
"""Move the Postgres primary back to a US node.

CloudNativePG has no preferred primary, and after a failover to vista every
query crosses 160 ms. Like etcd-yield-leadership (modules/k3s-server.nix), this
only ever moves the primary, and leaves it where it is when in doubt.

One run makes at most one change: the status patch that `kubectl cnpg promote`
sends in CloudNativePG 1.31.0. Check it against the new version on upgrades:
https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/internal/cmd/plugin/promote/promote.go
"""

import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

NAMESPACE = "databases"
CLUSTER = "main"
# Most preferred first. The ClusterRole in rbac.yaml names the same nodes.
PREFERRED_NODES = ("bedrock", "harbor")
# Long enough that it cannot fight a failover or flap with a sick node.
MIN_PRIMARY_AGE = 600
# One WAL segment. See check_replication for what this protects.
MAX_LAG_BYTES = 16 * 1024 * 1024
HEALTHY = "Cluster in healthy state"
# The taints for which CloudNativePG moves a primary off a node by itself.
DRAIN_TAINTS = {
    "node.kubernetes.io/unschedulable",
    "ToBeDeletedByClusterAutoscaler",
    "karpenter.sh/disrupted",
    "karpenter.sh/disruption",
}
FENCED = "cnpg.io/fencedInstances"

SERVICE_ACCOUNT = "/var/run/secrets/kubernetes.io/serviceaccount"
CLUSTER_PATH = f"/apis/postgresql.cnpg.io/v1/namespaces/{NAMESPACE}/clusters/{CLUSTER}"
PODS_PATH = (
    f"/api/v1/namespaces/{NAMESPACE}/pods"
    f"?labelSelector=cnpg.io%2Fcluster%3D{CLUSTER}%2Ccnpg.io%2FpodRole%3Dinstance"
)


class Skip(Exception):
    """A reason to do nothing."""


class Conflict(Exception):
    """The object changed since it was read."""


class Api:
    def __init__(self, base, token, context=None):
        self.base = base
        self.token = token
        self.context = context

    def request(self, method, path, body=None):
        request = urllib.request.Request(self.base + path, method=method)
        request.add_header("Authorization", f"Bearer {self.token}")
        if body is not None:
            request.add_header("Content-Type", "application/merge-patch+json")
            request.data = json.dumps(body).encode()
        try:
            with urllib.request.urlopen(request, timeout=10, context=self.context) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            error.close()
            if error.code == 409:
                raise Conflict from error
            raise RuntimeError(f"{method} {path}: HTTP {error.code}") from error


def scrape(ip):
    """The instance's Prometheus metrics. Needs no credentials."""
    with urllib.request.urlopen(f"http://{ip}:9187/metrics", timeout=10) as response:
        return response.read().decode()


def is_ready(pod):
    if pod["metadata"].get("deletionTimestamp"):
        return False
    conditions = pod.get("status", {}).get("conditions", [])
    return any(c.get("type") == "Ready" and c.get("status") == "True" for c in conditions)


def check_node(node):
    spec = node.get("spec", {})
    taints = {t.get("key") for t in spec.get("taints", [])}
    # CloudNativePG would move the primary straight off again, over and over.
    if spec.get("unschedulable") or taints & DRAIN_TAINTS:
        raise Skip("its node is cordoned or draining")


def slot_value(metrics, metric, slot):
    for line in metrics.splitlines():
        match = re.fullmatch(rf"{metric}\{{(.*)\}} (\S+)", line)
        if match and f'slot_name="{slot}"' in match.group(1).split(","):
            try:
                return float(match.group(2))
            except ValueError:
                break
    raise Skip(f"the primary reports no usable {metric} for slot {slot}")


def check_replication(cluster, target, metrics):
    """The target must be streaming from the primary and nearly caught up.

    A switchover stops the old primary first, and the target does not promote
    until it has all of its WAL. With no WAL archive, a target that is behind
    or disconnected can wait forever, and nothing can write. Readiness alone
    does not show this.
    """
    slots = cluster["spec"].get("replicationSlots", {}).get("highAvailability", {})
    prefix = slots.get("slotPrefix") or "_cnpg_"
    slot = re.sub(r"[^a-z0-9_]", "_", (prefix + target).lower())
    if slot_value(metrics, "cnpg_pg_replication_slots_active", slot) != 1:
        raise Skip("it is not streaming from the primary")
    lag = slot_value(metrics, "cnpg_pg_replication_slots_pg_wal_lsn_diff", slot)
    if not 0 <= lag <= MAX_LAG_BYTES:
        raise Skip(f"it is {lag:.0f} bytes behind")


def primary_age(status, now):
    value = status.get("currentPrimaryTimestamp")
    try:
        since = datetime.fromisoformat(value)
        return (now - since).total_seconds()
    except (TypeError, ValueError):
        raise Skip(f"cannot read currentPrimaryTimestamp {value!r}") from None


def choose_target(api, get_metrics, cluster, now):
    """The instance to promote, or None if the primary is where it belongs."""
    status = cluster.get("status", {})
    # The plugin refuses fenced instances. Any fencing means someone is at work.
    if FENCED in cluster["metadata"].get("annotations", {}):
        raise Skip("instances are fenced")
    # An empty resourceVersion would make the patch unconditional.
    if not cluster["metadata"].get("resourceVersion"):
        raise Skip("the Cluster has no resourceVersion")
    if status.get("phase") != HEALTHY:
        raise Skip(f"phase is {status.get('phase')!r}")
    current = status.get("currentPrimary")
    if not current or status.get("targetPrimary") != current:
        raise Skip(f"primary is changing: {current!r} to {status.get('targetPrimary')!r}")
    wanted = cluster.get("spec", {}).get("instances")
    if not wanted or status.get("readyInstances") != wanted:
        raise Skip(f"{status.get('readyInstances')!r} of {wanted!r} instances are ready")

    pods = {p["metadata"]["name"]: p for p in api.request("GET", PODS_PATH)["items"]}
    primary = pods.get(current, {})
    primary_node = primary.get("spec", {}).get("nodeName")
    if not primary_node:
        raise Skip(f"cannot tell which node {current} is on")
    if primary_node in PREFERRED_NODES:
        print(f"nothing to do: primary {current} is on {primary_node}")
        return None

    age = primary_age(status, now)
    if not age >= MIN_PRIMARY_AGE:
        raise Skip(f"{current} has been primary for {age:.0f}s, waiting for {MIN_PRIMARY_AGE}s")

    ip = primary.get("status", {}).get("podIP")
    if not ip:
        raise Skip(f"{current} has no IP")

    refused = []
    metrics = None
    for node in PREFERRED_NODES:
        for name, pod in sorted(pods.items()):
            if pod.get("spec", {}).get("nodeName") != node:
                continue
            try:
                if not is_ready(pod):
                    raise Skip("it is not ready")
                check_node(api.request("GET", f"/api/v1/nodes/{node}"))
                if metrics is None:
                    metrics = get_metrics(ip)
                check_replication(cluster, name, metrics)
            except Skip as reason:
                refused.append(f"{name} on {node}: {reason}")
                continue
            print(f"moving primary from {current} on {primary_node} to {name} on {node}")
            return name
    raise Skip(f"{current} is on {primary_node}, no target. {'; '.join(refused)}")


def promotion(cluster, target, now):
    """The merge patch of `kubectl cnpg promote`, for a healthy cluster.

    resourceVersion makes the server refuse it if the Cluster changed since it
    was read. A merge patch replaces lists, so all conditions are sent back.
    """
    generation = cluster["metadata"].get("generation")
    conditions = [dict(c) for c in cluster["status"].get("conditions", [])]
    seconds = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    ready = {
        "type": "Ready",
        "status": "False",
        "reason": "ClusterIsNotReady",
        "message": "Cluster Is Not Ready",
        "observedGeneration": generation,
        "lastTransitionTime": seconds,
    }
    for index, old in enumerate(conditions):
        if old.get("type") == "Ready":
            if old.get("status") == "False":
                ready["lastTransitionTime"] = old.get("lastTransitionTime", seconds)
            conditions[index] = ready
            break
    else:
        conditions.append(ready)
    return {
        "metadata": {"resourceVersion": cluster["metadata"]["resourceVersion"]},
        "status": {
            "targetPrimary": target,
            "targetPrimaryTimestamp": now.strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
            "phase": "Switchover in progress",
            "phaseReason": f"Switching over to {target}",
            "conditions": conditions,
        },
    }


def run(api, get_metrics, now):
    cluster = api.request("GET", CLUSTER_PATH)
    try:
        target = choose_target(api, get_metrics, cluster, now)
    except Skip as reason:
        print(f"doing nothing: {reason}")
        return
    if target is None:
        return
    try:
        api.request("PATCH", CLUSTER_PATH + "/status", promotion(cluster, target, now))
    except Conflict:
        print("doing nothing: the Cluster changed while deciding, the next run looks again")
        return
    print(f"asked CloudNativePG to promote {target}")


def main():
    sys.stdout.reconfigure(line_buffering=True)
    try:
        with open(f"{SERVICE_ACCOUNT}/token") as source:
            token = source.read().strip()
        host = os.environ["KUBERNETES_SERVICE_HOST"]
        port = os.environ["KUBERNETES_SERVICE_PORT"]
        context = ssl.create_default_context(cafile=f"{SERVICE_ACCOUNT}/ca.crt")
        run(Api(f"https://{host}:{port}", token, context), scrape, datetime.now(timezone.utc))
    except Exception as error:
        print(f"error: {type(error).__name__}: {error}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
