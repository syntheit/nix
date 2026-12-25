# k8s

Flux v2 keeps the k3s cluster (bedrock, harbor, vista) in step with this folder.
The nodes themselves are NixOS (`modules/k3s-server.nix`).

## Layout

- `flux-system/`: Flux itself (v2.9.6, from `flux install --export`) and what it syncs (`gotk-sync.yaml`)
- `apps/`: one folder per app, listed in `apps/kustomization.yaml`
- `apps/canary/`: throwaway app for failover tests

## How a change reaches the cluster

Commit and push to `main`. Flux fetches `/k8s` within 1 minute and applies it
right after. It also reapplies every 10 minutes, undoing manual edits to
anything that is in git.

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
    sudo "$flux" --kubeconfig /etc/rancher/k3s/k3s.yaml suspend kustomization flux-system apps

Use `resume` with the same arguments to start again.
