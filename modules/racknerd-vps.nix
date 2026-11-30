{ lib, pkgs, modulesPath, ... }:

# What every RackNerd KVM VPS host (conduit, bedrock) has in common: legacy-BIOS
# GRUB, the qemu guest profile, server safety, key-only sshd, the admin user and
# nix settings. Per host: grub device (conduit sets it, bedrock's disko does),
# network, firewall, ssh port, root login, disk layout, stateVersion.
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    ./server-safety
  ];

  nixpkgs.hostPlatform = "x86_64-linux";

  boot.loader.grub = {
    enable = true;
    efiSupport = false;
    configurationLimit = 10;
  };

  services.serverSafety = {
    enable = true;
    user = "matv";
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PrintLastLog = false;
    };
  };

  users = {
    defaultUserShell = pkgs.zsh;
    users.matv = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
      # "*" = no password, but not locked like the default "!": the rescue sshd
      # runs UsePAM no, and OpenSSH then refuses even key logins to a locked account.
      hashedPassword = "*";
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej daniel@matv.io"
      ];
    };
  };

  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" "pipe-operators" ];
      auto-optimise-store = true;
      trusted-users = [ "root" "matv" ];
      max-jobs = "auto";
      cores = 0;
    };
    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 14d";
    };
  };

  # Passwordless sudo for remote deploys via nixos-rebuild --use-remote-sudo
  security.sudo.wheelNeedsPassword = false;

  nixpkgs.config.allowUnfree = true;

  boot.kernel.sysctl = {
    # BBR congestion control: better for long-distance connections
    "net.core.default_qdisc" = "fq";
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.ipv4.tcp_fastopen" = 3;
    # Memory-constrained VPS: only swap under real pressure (default is 60).
    "vm.swappiness" = 10;
  };

  programs.mosh.enable = true;
  programs.zsh.enable = true;

  # Cap journal
  services.journald.settings.Journal = {
    SystemMaxUse = "200M";
    MaxRetentionSec = "1month";
  };

  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";
}
