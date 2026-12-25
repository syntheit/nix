{ config, lib, ... }:

# aarch64-linux builds → the mini's native builder VM (hosts/mini/linux-builder.nix).
# Used by harbor, vista and raven; each sets its own maxJobs.
#
# Network path: the VM's SSH is behind qemu slirp on the mini's localhost:31022.
# Reaching that port DIRECTLY over Tailscale fails — slirp's userspace NAT
# doesn't clamp MSS, so the 1280-byte Tailscale MTU kills the SSH key-exchange
# packets ("timed out during banner exchange"). So we ssh through the mini's
# real sshd (port 22, rock-solid over Tailscale) and hop to localhost:31022 from
# there — a reliable loopback→slirp hop. That's the ProxyJump below.
#
# Auth: one key does both hops. The VM's builder key (generated on the mini by
# create-builder) is the sops secret mac_builder_ssh_key, one copy per host in
# secrets/<host>.yaml. Its public half is authorized on daniel@mini
# (port-forwarding only — see hosts/mini/default.nix) for the jump, and on the
# guest for the build connection. publicHostKey is the VM's baked-in ed25519
# host key.
let
  cfg = config.services.miniBuilder;
  key = config.sops.secrets.mac_builder_ssh_key.path;
in
{
  options.services.miniBuilder = {
    maxJobs = lib.mkOption {
      type = lib.types.int;
      description = ''
        Concurrent jobs this host may send. Counted per client: harbor's,
        vista's and raven's stack in the same 8 GiB guest, which has OOM-killed
        builds at 8 in total.
      '';
    };
    failFast = lib.mkEnableOption ''
      ssh timeouts on both hops, so a hung VM fails the build instead of
      stalling it
    '';
  };

  config = {
    sops.secrets.mac_builder_ssh_key = {
      mode = "0400";
    }; # root-owned; read by nix-daemon

    nix.distributedBuilds = true;
    nix.settings.builders-use-substitutes = true;

    nix.buildMachines = [
      {
        hostName = "mac-linux-builder";
        sshUser = "builder";
        sshKey = key;
        protocol = "ssh-ng";
        systems = [ "aarch64-linux" ];
        inherit (cfg) maxJobs;
        speedFactor = 4;
        supportedFeatures = [
          "kvm"
          "benchmark"
          "big-parallel"
        ];
        publicHostKey = "c3NoLWVkMjU1MTkgQUFBQUMzTnphQzFsWkRJMU5URTVBQUFBSUpCV2N4Yi9CbGFxdDFhdU90RStGOFFVV3JVb3RpQzVxQkorVXVFV2RWQ2Igcm9vdEBuaXhvcwo=";
      }
    ];

    # nix-daemon (root) runs `ssh mac-linux-builder`; resolve it here. Same
    # builder key both hops. HostKeyAlias keeps the VM's host key matched to
    # nix's publicHostKey regardless of the localhost target. The optional lines
    # sit inside the string so hosts without failFast get byte-identical text.
    programs.ssh.extraConfig = ''
      Host mac-linux-builder
        HostName localhost
        Port 31022
        User builder
        HostKeyAlias mac-linux-builder
        IdentityFile ${key}
        ProxyJump mac-builder-jump
    ''
    + lib.optionalString cfg.failFast "  ConnectTimeout 10\n  ServerAliveInterval 15\n  ServerAliveCountMax 3\n"
    + ''

      Host mac-builder-jump
        HostName 100.75.241.25
        User daniel
        IdentityFile ${key}
        StrictHostKeyChecking accept-new
    ''
    + lib.optionalString cfg.failFast "  ConnectTimeout 10\n";
  };
}
