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
- `apps/memos/`: Memos (not running yet, see below)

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
nodes), every query pays for that: move it back with `promote`. Check this after
the first deploy.

A node that is gone for good leaves its instance Pending. `destroy main <instance>`
removes that instance **and its claim** so a new one is built. Only do that on
purpose.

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
- Anything that is not in Postgres, such as files in a volume.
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

## Memos rollout

State: deployed with `replicas: 0`. `notes.matv.io` is still served by harbor's
container, which keeps its data in SQLite under `/arespool/appdata/memos`.

Left to do, in this order:

1. Stop harbor's container and move the data into the `memos` database.
2. Make sure attachments are stored in the database, not as local files (Memos
   stores them as local files by default). The pod's data folder is an
   `emptyDir`: local files there are lost with the pod. Existing local files
   have to be moved too, or the Deployment needs a real volume.
3. Set `replicas: 1` in `apps/memos/deployment.yaml`.
4. Point `notes.matv.io` at the tunnel above.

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
