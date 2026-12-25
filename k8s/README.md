# k8s

Flux v2 keeps the k3s cluster (bedrock, harbor, vista) in step with this folder.
The nodes themselves are NixOS (`modules/k3s-server.nix`).

## Layout

- `flux-system/`: Flux itself (v2.9.6, from `flux install --export`) and what it syncs (`gotk-sync.yaml`)
- `infrastructure/controllers/`: the CloudNativePG operator, three CoreDNS copies (an autoscaler pinned at 3) and the `local-path-retain` storage class
- `infrastructure/configs/`: objects that need the operator, such as the Postgres cluster
- `apps/`: one folder per app, listed in `apps/kustomization.yaml`
- `apps/canary/`: throwaway app for failover tests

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

**No backups yet.** Replicas are not backups: a dropped table is dropped on all
three.

### Add a database for an app

In `infrastructure/configs/databases/`, all in namespace `databases`:

1. A `kubernetes.io/basic-auth` Secret (`*.sops.yaml`) with `username` and `password`.
2. A `DatabaseRole` with `spec.cluster.name: main`, `name`, `login: true` and
   `passwordSecret.name`.
3. A `Database` with `spec.cluster.name: main`, `name`, `owner` and
   `databaseReclaimPolicy: retain`.

The app gets its own copy of the password in a Secret in its namespace. The
cluster's default collation is `C`; for language-aware sorting set the locale
fields on the `Database` (with `template: template0`) when creating it.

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
