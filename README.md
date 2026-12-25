# nix

NixOS, nix-darwin and Home Manager config for all my machines, in one flake.

| Host | What it is |
| --- | --- |
| mantle, ledger | Hyprland desktop (NVIDIA) and laptop |
| swift, mini | MacBook and Mac mini, nix-darwin; mini also runs the aarch64-linux builder VM |
| harbor | home server: ZFS, containers, VMs |
| vista | headless server on a T2 MacBook Pro |
| conduit, bedrock | VPSes |
| raven | NixOS VM on an Android phone |
| fajita | OnePlus 6T, Mobile NixOS with GNOME Shell Mobile |

## Layout

- `hosts/<name>/`: one machine. `hosts/<name>/home.nix` is its Home Manager profile; mantle and ledger share `home/`, the Macs share `home/darwin.nix`.
- `modules/`: imported by the hosts that need them; `modules/darwin/` for the Macs.
- `system/`, `services/`, `desktop/`: workstation config. They import every `.nix` file beside them, so a new file there is live at once.
- `profiles/base.nix`: kernel and memory baseline.
- `packages/`, `overlays/`: own packages and changes to nixpkgs.
- `k8s/`: applied by Flux from `main` within about a minute of a push.
- `secrets/`: sops files; `.sops.yaml` says which host can read which.

## Use

```sh
rebuild                                             # this machine
nixos-rebuild build --flake .#<host>                # build only
nix fmt                                             # format every .nix file
git config core.hooksPath .githooks                 # once per clone: secret scan on commit
git config blame.ignoreRevsFile .git-blame-ignore-revs
```

Undo a rebuild with `nixos-rebuild switch --rollback`, or pick the previous generation in the boot menu.
