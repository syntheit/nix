{ config, pkgs, vars, ... }:
{
  imports = [
    ../../profiles/base.nix
    ../../modules/numtide-cache.nix
    ../../modules/cuda-cache.nix
    ../../modules/cpu-epp.nix
    ./hardware-configuration.nix
    ./hardware.nix
    ../../modules/btrbk-root.nix
    ../../modules/deus-cli.nix
    ../../modules/foyer.nix
    ./secrets.nix
    ./mac-speakers.nix
    ./brightness.nix
    ./windscribe.nix
    ./whisper.nix
    ./blender.nix
    ./construct-worker.nix
    ../../system
    ../../services
    ../../desktop
  ];

  networking.hostName = "mantle";

  # Immich CLI for bulk uploads to harbor's Immich (`immich login <url> <key>`).
  environment.systemPackages = [ pkgs.immich-cli ];

  services.tailscale.enable = true;
  # Trust the Tailscale interface.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # Foyer: server dashboard (API-only, no frontend needed). Reached over
  # Tailscale only: port 8420 is NOT opened in the firewall; tailscale0 is a
  # trusted interface above.
  services.foyer = {
    enable = true;
    mode = "api-only";
    domain = "mantle.matv.io";
    allowSignups = false;
    jwtSecretFile = config.sops.secrets.foyer_jwt_secret.path;
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej daniel@matv.io"
    ];
    # services/default.nix stops idle dockerd.
    docker.enable = false;
    nvidiaPackage = config.hardware.nvidia.package.bin;
  };

  # SSH — Tailscale-only, key-only. trustedInterfaces above lets Tailscale
  # traffic bypass the firewall; openFirewall=false keeps port 22 closed
  # on every other interface (LAN/WAN).
  services.openssh = {
    enable = true;
    openFirewall = false;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  users.users."${vars.user.name}".openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej daniel@matv.io"
  ];

  # Passwordless sudo for wheel
  security.sudo.wheelNeedsPassword = false;

  # Auto-IP the cdc_ncm USB link to fajita. Phone-side gadget uses a fixed
  # locally-administered MAC (`02:22:82:ff:ff:22` for the mantle-facing end);
  # match on it so the assigned 172.16.42.2/24 sticks regardless of which USB
  # port the cable is in. Use `ssh fajita.usb` for fast closure copy over USB.
  networking.networkmanager.ensureProfiles.profiles.fajita-usb = {
    connection = {
      id = "fajita-usb";
      type = "ethernet";
      autoconnect = true;
      autoconnect-priority = 50;
    };
    "802-3-ethernet".mac-address = "02:22:82:ff:ff:22";
    ipv4 = {
      method = "manual";
      addresses = "172.16.42.2/24";
    };
    ipv6.method = "ignore";
  };
  networking.hosts."172.16.42.1" = [ "fajita.usb" ];

  system.stateVersion = "25.05";
}
