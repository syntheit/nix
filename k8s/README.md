# k8s

Flux v2 keeps the k3s cluster (bedrock, harbor, vista) in step with this folder.
The nodes themselves are NixOS (`modules/k3s-server.nix`).

## Layout

- `flux-system/`: Flux itself (v2.9.6, from `flux install --export`) and what it syncs (`gotk-sync.yaml`)
- `infrastructure/controllers/`: the CloudNativePG operator, three CoreDNS copies (an autoscaler pinned at 3) and the `local-path-retain` storage class
- `infrastructure/configs/`: objects that need the operator, such as the Postgres cluster, and the database dumps (`backups/`)
- `apps/`: one folder per app, listed in `apps/kustomization.yaml`
- `apps/canary/`: throwaway app for failover tests
- `apps/cloudflared/`: the Cloudflare tunnel, one copy per node
- `apps/memos/`: Memos
- `apps/linkding/`: Linkding
- `apps/paperless/`: Paperless-ngx
- `components/filesync/`: the agent that keeps an app's files on every node
- `apps/docmost/`: Docmost and its Redis
- `apps/vaultwarden/`: Vaultwarden

## How a change reaches the cluster

Commit and push to `main`. Flux fetches `/k8s` within 1 minute and applies it
right after. It also reapplies every 10 minutes, undoing manual edits to
anything that is in git.

Flux applies `infra-controllers`, then `infra-configs`, then `apps`. A failure
in one holds back new commits for the ones after it.

**Prune is off.** Removing a file from git removes nothing from the cluster.
To remove something, take it out of git first, then `kubectl delete` it by hand.

Do not add NodePort, hostPort or `externalIPs`: they bypass the NixOS firewall.

## Add an encrypted secret

Name the file `*.sops.yaml` and add it to the app's `kustomization.yaml`. From
the repo root:

    command sops edit k8s/apps/<app>/<name>.sops.yaml

Write a normal `Secret`; saving encrypts `data` and `stringData` for the
cluster's key and `&daniel` (`.sops.yaml`). Metadata stays readable, and this
repo is public, so a leaked key means changing the secret values too. Opening
an existing file needs the `&daniel` key in `SOPS_AGE_KEY` (see below; harbor's
`sops` alias uses the host key, which cannot open these). Do not use
kustomize namespace or name transformers on these files: they break the sops
signature.

## Postgres

One CloudNativePG cluster, `main` in namespace `databases`, with one instance
per node. Apps connect to `main-rw.databases.svc:5432` with TLS. The `app`
database is CloudNativePG's default and nothing uses it.

A commit returns once two instances have it. With one node down, the database
should keep working. With two down, nothing is promoted and writes wait.

Replicas are not backups: a dropped table is dropped on all three. See
[Backups](#backups).

### Add a database for an app

In `infrastructure/configs/databases/`, all in namespace `databases`:

1. A `kubernetes.io/basic-auth` Secret (`*.sops.yaml`) with `username` and `password`.
2. A `DatabaseRole` with `spec.cluster.name: main`, `name`, `login: true` and
   `passwordSecret.name`.
3. A `Database` with `spec.cluster.name: main`, `name`, `owner` and
   `databaseReclaimPolicy: retain`, plus `template: template0`,
   `encoding: UTF8`, `localeProvider: builtin`, `builtinLocale: C.UTF-8` and
   `locale: C` (see `memos.yaml`).

Every `Database` also needs `spec.permissions.connect` with `name: backup` and
`type: grant` (see `memos.yaml`): CNPG closes each database to all but its owner,
and the hourly dump job fails until it can read them all.

Set those locale fields on every app database, because the cluster's default
`C` locale makes case-insensitive search fold only ASCII; they cannot be changed
later.

The app gets its own copy of the password in a Secret in its namespace.

See [declarative databases](https://cloudnative-pg.io/docs/1.31/declarative_database_management/)
and [roles](https://cloudnative-pg.io/docs/1.31/declarative_role_management/).

### Health

    sudo k3s kubectl -n databases get cluster main
    sudo k3s kubectl -n databases get pods -o wide -L cnpg.io/instanceRole
    sudo k3s kubectl -n databases describe cluster main   # conditions and events

Healthy is `3` ready instances. The [`cnpg` kubectl
plugin](https://cloudnative-pg.io/docs/1.31/kubectl-plugin/) shows replication
lag (`status main`) and moves the primary (`promote main main-2`).

CloudNativePG has no preferred primary. If it sits on vista (160 ms from the US
nodes), every query pays for that. The [primary guard](#primary-guard) moves it
back.

A node that is gone for good leaves its instance Pending. `destroy main <instance>`
removes that instance **and its claim** so a new one is built. Only do that on
purpose.

### Primary guard

`infrastructure/configs/databases/primary-guard/` is a CronJob that runs every 5
minutes. If the primary is on a node other than bedrock or harbor, it does what
`kubectl cnpg promote` does and moves it to bedrock, or else harbor.

It waits unless the cluster is healthy with all instances ready, the primary has
been in place for 10 minutes, and the new primary is ready, on a schedulable
node, streaming and less than 16 MB behind. The log says why it waited. It does
not fail when it waits, and nothing alerts if it keeps waiting.

So while any node is down it does nothing. If the primary is on vista then, and
the outage will be long, move it by hand with `promote`.

It also undoes a `promote` to vista by hand after 10 minutes. Turn it off first.

Moving the primary drops every connection and stops writes for about 20 seconds.
If the new primary does not take over, see [promotion held
back](https://cloudnative-pg.io/docs/1.31/failover/#promotion-held-back).

Turn it off: set `suspend: true` in `primary-guard/cronjob.yaml` and push.

Run it now and read what it did:

    k() { sudo k3s kubectl -n databases "$@"; }
    k create job --from=cronjob/primary-guard guard-test
    k logs -f job/guard-test
    k delete job guard-test

This is a real run: it moves the primary if every condition holds. To see it act,
`promote` the instance on vista, wait 10 minutes, then run it.

Tests: `python3 -m unittest discover -s k8s/infrastructure/configs/databases/primary-guard`.

It copies a patch from CloudNativePG 1.31.0. Compare with `promote.go` before
upgrading the operator.

## Expose an app

Nothing listens on a public port. `cloudflared` makes outbound connections to
Cloudflare and forwards each hostname to a Service. An app needs both:

1. An ingress rule in `apps/cloudflared/config.yaml`, above the final
   `http_status:404`, pointing at `http://<service>.<namespace>.svc:<port>`.
   Pushing it restarts the pods with the new config.
2. A DNS record pointing the hostname at tunnel
   `7440d1f3-6c20-4697-939c-1858c1f8acb2` (a proxied CNAME to
   `<tunnel id>.cfargotunnel.com`, or `cloudflared tunnel route dns`). This is
   not in git.

A `NetworkPolicy` like `apps/memos/networkpolicy.yaml` keeps other pods away
from the app.

## Backups

Two CronJobs in namespace `backups` run `pg_dump -Fc` for every database that
is not a template and allows connections, except `postgres` (CNPG closes it, and
it holds no app data), so a new database is included by itself. They read from the replicas (`main-ro`).

| Node | When | Folder | Off-site |
|---|---|---|---|
| harbor | :07 | `/var/lib/harbor-backups/db-dumps/k3s` | harbor's nightly restic backup |
| bedrock | :37 | `/var/lib/k3s-db-dumps` | no |

Each database has `<name>/hourly/` (the last 48) and `<name>/daily/` (the last
14 days, each the latest good dump of that day). Times are UTC. Files are
readable by root only. Old files are removed by count, and only after a new
good dump, so failures never age out what is there.

A run fails if any database fails. **Nothing alerts on that.** Check with:

    sudo k3s kubectl -n backups get cronjobs,jobs
    sudo k3s kubectl -n backups logs job/<job>

Not covered:

- Roles, passwords and database definitions. They come from git.
- Anything that is not in Postgres, such as files in a volume. Linkding's and
  Paperless' files have their own copy on each node, see [Linkding](#linkding)
  and [Paperless](#paperless).
- A table with row-level security, or a large object, makes that database's dump
  fail: the `backup` role can only read (`pg_read_all_data`). An app that uses
  either needs this solved before it moves here.
- harbor's restic exclude list also applies, so a database named like an
  excluded folder (`cache`, `logs`, `metadata`) would not go off-site.

### Restore one database

This replaces the objects in the database with those in the dump. First stop
the app: [pause Flux](#pause-flux), then `kubectl scale` its Deployment to 0.
On the node that has the dump (here harbor, database `memos`):

    k() { sudo k3s kubectl "$@"; }
    sudo ls /var/lib/harbor-backups/db-dumps/k3s/memos/hourly
    primary=$(k -n databases get cluster main -o jsonpath='{.status.currentPrimary}')

    sudo cat /var/lib/harbor-backups/db-dumps/k3s/memos/hourly/<file>.dump \
      | k -n databases exec -i "$primary" -c postgres -- \
          pg_restore -d memos --clean --if-exists --single-transaction

Then resume Flux, which scales the app back. After losing the whole cluster, let
git create the roles and empty databases first, then restore into them.

## Memos

`notes.matv.io` has run here since 2026-12-25. Everything is in the `memos`
database, attachments included. Keep Memos' storage setting on "Database": the
pod's data folder is an `emptyDir`, so local files are lost with the pod.

The old container on harbor is stopped, and its SQLite data under
`/arespool/appdata/memos` stays as it was at the move. A full copy and the
migration script are in `/arespool/backups/pre-k3s-2026-12-24/`. Going back means
starting `docker-memos` and pointing the DNS name at the `harbor` tunnel; notes
written since the move would stay behind in Postgres.

## Linkding

`links.matv.io` has run here since 2026-12-25. The old container on harbor is
stopped and its data under `/arespool/appdata/linkding` stays as it was at the
move. The runbook, with the way back, is in
`/arespool/backups/pre-k3s-2026-12-24/linkding-move/`.

Bookmarks are in the `linkding` database. Saved pages, favicons and previews
(2.6 GB) are files, and every node keeps a full copy in
`/var/lib/linkding-files`. The directory comes from
`modules/k3s-server.nix`, so rebuild all three nodes before this is applied.

The `files` DaemonSet runs `components/filesync/filesync.py` on each node (see
[Files on every node](#files-on-every-node)). About every
minute it copies what the node lacks from the other two. It never overwrites or
deletes a file, so a node that returns after a failure only adds what it has.

- A node that dies suddenly takes with it the files written in the last 2
  minutes or so. Their bookmarks stay, and those saved pages answer "not found"
  until the node is back. If it never comes back, save those pages again.
- A file deleted in Linkding is copied back from the other nodes and stays on
  disk, unused. To remove it for good, delete it on all three nodes at once.
- Linkding does not start on a node whose copy is not complete yet (a new disk).
- Off-site: only harbor's copy, in the nightly restic backup.
- The task queue (`tasks.sqlite3`) stays on its node. After a move, unfinished
  page saves start again by themselves; queued favicon and web archive jobs
  wait on the old node.
- `secretkey.txt` comes from `linkding-secrets.sops.yaml`.

Check that the copies match (counts and checksums, no file names). Run it for
each pod of the DaemonSet; add `--content` to compare the files themselves:

    sudo k3s kubectl -n linkding get pods -l app=linkding-files -o wide
    sudo k3s kubectl -n linkding exec <pod> -- python /app/filesync.py digest
    sudo k3s kubectl -n linkding logs <pod> --tail 5

The `assets` lines should match. `favicons` may not: Linkding refreshes those in
place, and a node keeps the version it has.

`different` in the log counts names that hold different content on two nodes.
Both are left as they are; compare them by hand. Nothing alerts on a node that
has stopped copying.

Tests: `python3 -m unittest discover -s k8s/components/filesync`.

Restoring the database needs the app stopped (see above). Restoring files means
copying them into `/var/lib/linkding-files` on any one node, owned by 33:33; the
others fetch them.

## Files on every node

`components/filesync` is one script for every app whose files are not in
Postgres. Each app has its own DaemonSet and settings, so its agents only talk to
each other. New apps keep their files in `/var/lib/k3s-files/<app>`: add the app
and its uid to `appFiles` in `modules/k3s-server.nix` and rebuild all three nodes
before the app is applied. harbor's restic already takes all of
`/var/lib/k3s-files`. Linkding stays in `/var/lib/linkding-files`.

Changing the script restarts every app's file agents, one node at a time. The
apps keep running.

## Docmost

`docs.matv.io` has run here since 2026-12-25. The old containers on harbor are kept,
with their data as it was at the move. Runbook and copies:
`/arespool/backups/pre-k3s-2026-12-25/`.

Pages, users and sessions are in the `docmost` database. `APP_SECRET` signs the
sessions and encrypts stored secrets, so it must stay the one harbor used.

Uploads are files (Docmost can only use local disk, S3 or Azure), so every node
keeps a full copy in `/var/lib/k3s-files/docmost`, like Linkding's. A node that
dies takes with it the uploads of its last 2 minutes or so. A deleted file is
copied back by the other nodes and stays on disk, unused.

Redis holds the job queues, caches and which copy has a page open. It is not
backed up and need not survive. If it is lost, queued work is gone: page history
snapshots, notifications, mail, and a running import or export.

If Docmost dies while someone is typing, the last 10 to 45 seconds are not yet
in the database. An open tab, or the same browser opening the page again, sends
them again. They are lost if that browser never comes back.

The container waits 12 seconds before starting on purpose. After a kill, Redis
says for up to 10 seconds that the dead copy still has the open pages, and a
browser that reconnects in that time does not sync until reloaded.

The extensions come from the `Database` object and belong to `postgres`. To
restore a dump, run `pg_restore` in the database pod as under
[Restore one database](#restore-one-database).

## Vaultwarden

`vault.matv.io` has run here since 2026-12-25. The old container on harbor is kept,
with its data as it was at the move. Runbook and copies:
`/arespool/backups/pre-k3s-2026-12-25/`.

The vault is in the `vaultwarden` database. `rsa_key.pem` comes from
`vaultwarden-secrets.sops.yaml` and signs every session: a different key signs
everyone out. `ADMIN_TOKEN` is in the same Secret. Set options as environment
variables in the Deployment: what the admin page saves is lost with the pod.

Attachments and file Sends are files, and every node keeps a full copy in
`/var/lib/k3s-files/vaultwarden`, like Linkding's. A node that dies takes with
it the files of its last 2 minutes or so. A deleted one is copied back by the
other nodes and stays on disk (encrypted by the client). The icon cache is per
pod and builds up again.

Phone push is off, as it was on harbor. Open web and desktop clients get live
updates over a websocket through the tunnel.

Bitwarden clients keep an offline copy, so reading still works while the server
is down. Saving does not.

## Paperless

`paperless.matv.io` has run here since 2026-12-25. The old service on harbor is off,
with its data under `/arespool/appdata/paperless` as it was at the move. Runbook
and copies: `/arespool/backups/pre-k3s-2026-12-25/`. Redis, the web server, the task worker and the scheduler run in one pod. There is no consume
folder (upload in the browser or the app), no Tika or Gotenberg (no Office
files or e-mails), and no exporter.

Everything but the documents is in the `paperless` database. The documents are
files, and every node keeps a full copy in `/var/lib/k3s-files/paperless`. The
database holds the checksum of every original and archive file, and that
decides which copy is right:

- An original or archive file that differs from the database is replaced by a
  matching copy from any node. The old one is kept in `.replaced/`.
- Thumbnails: the newest wins.
- Nothing is deleted. A document removed for good (trash emptied) or renamed
  leaves its old file on disk and in the off-site backup. The sanity checker
  lists them as orphaned files. To remove one for good, delete it on all three nodes at once.
- A node that dies suddenly takes with it the files written in the last 2
  minutes or so (up to 6 for a re-OCR). The document is still listed. Its file
  is "not found", or the old archive version, until the node is back. If it
  never comes back, upload the document again (re-OCR remakes an archive file).
- An upload being processed when the pod dies is lost, and its task stays
  "started" in the task list. Upload it again.
- Restoring an older database makes the agents put the older archive files back.
  The newer ones move to `.replaced/`.
- The search index is made again each time the pod starts.
- The pod may use 2 GiB. OCR peaked near 0.9 GiB plus file cache in rehearsal;
  if a task fails with `WorkerLostError`, it ran out. Keep `/tmp` on disk: on a
  tmpfs, OCR's working files count as memory and 2 GiB is not enough.

Check the copies (counts and checksums, no file names), and check the files
against the database:

    sudo k3s kubectl -n paperless get pods -l app=paperless-files -o wide
    sudo k3s kubectl -n paperless exec <pod> -- python3 /app/filesync.py digest --content
    sudo k3s kubectl -n paperless logs <pod> --tail 5
    sudo k3s kubectl -n paperless exec deploy/paperless -c paperless -- \
      python3 /usr/src/paperless/src/manage.py document_sanity_checker

The sanity checker prints document titles. In the agents' log, `wanted` counts
files that no node has with the right content, and `replaced` files that were
put right. Nothing alerts on either.

harbor's restic exclude list applies to these files too: with a storage path, a
folder or file named like an excluded one (`cache`, `logs`, `metadata`,
`*.log`, `*_backup_*`) would not go off-site.

Restoring files means copying them into `originals/` or `archive/` under
`/var/lib/k3s-files/paperless` on any one node, owned by 315:315; the others
fetch them.

## What is kept when something is removed

- A file removed from git: the object stays in the cluster (prune is off).
- A claim, the `Cluster` or its namespace: pods and claims go, volumes stay
  `Released` with their data under `/var/lib/rancher/k3s/storage/` on the node.
  Nothing reattaches them by itself. This holds only for `local-path-retain`;
  the default `local-path` class deletes the data with the claim.
- The operator's CRDs: every `Cluster` goes with them, so as above.
- `/var/lib/rancher` is its own btrfs subvolume, so root snapshots do not
  contain any of this.

## Bootstrap (once)

`k8s/` must already be on `main` on GitHub. Run on harbor, from the repo root.
If `~/.ssh/mainkey` (the `&daniel` key) has a passphrase, export it first as
`SSH_TO_AGE_PASSPHRASE`. `command sops` skips harbor's `sops` alias, which uses
the host key and cannot open this file.

    nix shell .#nixosConfigurations.harbor.pkgs.{sops,ssh-to-age,age}
    k() { sudo k3s kubectl "$@"; }

    k create namespace flux-system

    # The key goes straight from sops into the cluster, never to a file.
    SOPS_AGE_KEY=$(ssh-to-age -private-key -i ~/.ssh/mainkey) \
      command sops decrypt --extract '["flux_age_key"]' secrets/flux-age.yaml \
      | k create secret generic sops-age -n flux-system --from-file=age.agekey=/dev/stdin

    # Must print the &flux key from .sops.yaml. If not, delete the secret and redo it.
    k -n flux-system get secret sops-age -o jsonpath='{.data.age\.agekey}' | base64 -d | age-keygen -y

    # Components (server-side, as Flux will apply them from then on).
    k apply --server-side -f k8s/flux-system/gotk-components.yaml
    k -n flux-system wait --for=condition=Available deployment --all --timeout=5m

    # Sync.
    k apply --server-side -f k8s/flux-system/gotk-sync.yaml
    k -n flux-system get gitrepositories,kustomizations

## Pause Flux

Stops it from applying anything, for example during manual repairs. Running
workloads are not touched.

    flux=$(nix build --no-link --print-out-paths .#nixosConfigurations.harbor.pkgs.fluxcd)/bin/flux
    sudo "$flux" --kubeconfig /etc/rancher/k3s/k3s.yaml suspend kustomization flux-system infra-controllers infra-configs apps

Use `resume` with the same arguments to start again.
