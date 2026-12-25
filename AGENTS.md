# Working on this repo

These are live machines. The first rule is that nothing running may break.

- Never switch, restart, reboot or flash a host without being asked. Build first, then read `sudo result/bin/switch-to-configuration dry-activate`.
- Pull `main` before every branch and every deploy. Other sessions push here.
- A refactor must leave every host's system unchanged. Compare before and after:
  `nix eval --raw .#nixosConfigurations.<host>.config.system.build.toplevel.drvPath`
  (Macs: `.#darwinConfigurations.<host>.system.drvPath`). The order of a host's module list counts.
- Never run a plain `nix flake update`. Name the inputs, one group per commit.
- New files need `git add` before the flake sees them.
- Deploy one k3s node at a time, and wait until all of them are Ready.
- A push to `main` is a deploy for everything under `k8s/`.
- Remote deploys: test with a new connection (`ssh -o ControlMaster=no -o ControlPath=none <host> true`). An open session proves nothing.
- Secrets go through sops only. This repo is public.
- Leave `stateVersion` alone.
- Comments say why something odd exists. Read them before changing the code, and keep them true.
- fajita evaluates only on harbor. Kernel, initrd and kernel parameters there need `hosts/fajita/BOOT_IMG.md`.
- aarch64-linux builds run on the mini, so it has to be reachable: `docs/aarch64-builder.md`.
- Commit messages: short, only what changed, no trailers.
- Run `nix fmt` before committing.
