{ ... }:

# raven's builds → the mini (modules/mini-builder-client.nix).
#
# raven is aarch64-linux, the same as the mini's VM, so nothing needs emulating:
# this only moves the work off the phone, which compiles a lot per nixpkgs bump:
# nixos-avf builds a patched 6.1 kernel (avf.useGenericKernel is off), a patched
# systemd and four Rust guest agents, none of which is on cache.nixos.org, plus
# direnv (overlay) and the foyer package. All of that compiled inside the AVF VM,
# alongside the services it hosts (website, status page, foyer dashboard).
#
# max-jobs = 0: raven builds nothing itself. Leaving local builds on is not
# "remote with a fallback": nix sends a derivation to the builder only while
# one of its slots is free and builds the rest locally, and a nixpkgs bump
# makes systemd, the Rust agents, direnv and foyer ready at the same moment,
# so several of them would still build on the phone. The cost is that trivial
# derivations (unit files, /etc, the toplevel) make the ssh trip too.
#
# With the mini down, builds fail with "local builds are disabled (max-jobs =
# 0)". To build on the phone anyway, pass `--max-jobs auto` to nixos-rebuild
# or nix build; the daemon honours it from droid as well as root.
{
  imports = [ ../../modules/mini-builder-client.nix ];

  nix.settings.max-jobs = 0;

  services.miniBuilder = {
    # 2, not harbor's 4: raven's jobs stack on top of harbor's (and vista's) in
    # the same guest, and harbor saw OOM-killed builds at 8 concurrent jobs.
    # raven's heavy set (kernel, systemd, the Rust agents) is only a handful of
    # derivations, so 2 costs little.
    maxJobs = 2;
    # With max-jobs = 0 every build waits on this connection. ConnectTimeout
    # also bounds the ssh handshake, which covers the VM's known hang (port
    # 31022 LISTENs but never answers, see the watchdog in
    # hosts/mini/linux-builder.nix), and ServerAlive drops a connection that
    # goes silent mid-build.
    failFast = true;
  };
}
