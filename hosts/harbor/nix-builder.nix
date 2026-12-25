{ ... }:

# aarch64-linux builds → the mini (modules/mini-builder-client.nix).
#
# harbor's own system is x86_64; the only aarch64 work here is building fajita
# (Mobile NixOS, OnePlus 6T). That used to run under qemu-user binfmt, which
# crawls and outright FAILS on heavy vendored-C / LTO builds (mimick's image
# codecs, tdlib — qemu-user chokes spawning the parallel cc jobs).
#
# binfmt aarch64 is deliberately NOT enabled here (see hardware.nix): with it,
# nix schedules aarch64 builds on localhost via qemu whenever it has a free
# slot — exactly the path we're trying to avoid. Without a local aarch64
# builder, nix routes every aarch64 derivation to the mini. Trade-off: fajita
# can only be built while the mini is reachable (it idles always-on). To build
# offline, re-enable binfmt.emulatedSystems in hardware.nix temporarily.
{
  imports = [ ../../modules/mini-builder-client.nix ];

  # 4, not 8: eight concurrent derivations on the 8 GiB guest is ~1 GiB
  # per job — guest OOM has killed builds before ("rustc terminated by a
  # deadly signal"), and the resulting I/O storms correlate with the
  # 2026-07-18 QEMU/hvf hangs. Big derivations (kernel, mesa) are
  # single big-parallel jobs anyway; this mostly serializes the
  # many-small-package phases.
  services.miniBuilder.maxJobs = 4;

  # Build scratch trees → the micron01 SATA SSD. The root NVMe is ~89% full and
  # has filled up before; local builds like vista's T2 kernel take 10–20 GB of
  # scratch, and micron01 has ~430 GB free. /micron01 is nofail
  # (hardware-configuration.nix): if that disk is missing, builds silently fall
  # back to writing under the bare mountpoint on root. /tmp is on micron01 too
  # (the @tmp subvol), but that's a separate mount of the same disk.
  # 0755 root root: nix wants build-dir o+x (non-sandboxed builds traverse it)
  # and NOT world-writable (sandbox-escape vector). The mount's
  # x-systemd.before=local-fs.target puts it before systemd-tmpfiles-setup.
  nix.settings.build-dir = "/micron01/nix-build";
  systemd.tmpfiles.rules = [ "d /micron01/nix-build 0755 root root -" ];
}
