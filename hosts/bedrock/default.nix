{ config, pkgs, ... }:

# bedrock: RackNerd KVM VPS in Ashburn VA (6 vCPU, ~6 GB RAM, one 85 GB virtio
# disk, legacy BIOS). Shared RackNerd bits live in modules/racknerd-vps.nix.
# No sops secrets until the host key exists after install.
{
  imports = [
    ../../modules/racknerd-vps.nix
    ./disko.nix
  ];

  networking = {
    hostName = "bedrock";
    # Static address, RackNerd gives no DHCP. systemd-networkd matches the NIC
    # by MAC so the interface name (eth0 on Ubuntu, ens3 on NixOS) can't break it.
    useDHCP = false;
    useNetworkd = true;
    nameservers = [ "8.8.8.8" "8.8.4.4" ];
    firewall = {
      enable = true;
      allowedTCPPorts = [ 22 ];
      trustedInterfaces = [ "tailscale0" ];
    };
  };

  systemd.network.networks."10-wan" = {
    matchConfig.MACAddress = "00:16:3c:e9:a0:86";
    address = [ "204.152.218.38/24" ];
    routes = [ { Gateway = "204.152.218.1"; } ];
    networkConfig.DHCP = "no";
    linkConfig.RequiredForOnline = "routable";
  };

  # Public SSH on 22: root by key only, so a fresh install is reachable.
  services.openssh.settings.PermitRootLogin = "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys =
    config.users.users.matv.openssh.authorizedKeys.keys;

  services.tailscale.enable = true;
  # Opens Tailscale's UDP port so peers get a direct connection instead of a relay.
  services.tailscale.openFirewall = true;

  services.fail2ban = {
    enable = true;
    maxretry = 3;
    ignoreIP = [ "100.64.0.0/10" ];
  };

  zramSwap.enable = true;

  environment.systemPackages = with pkgs; [
    btop
    curl
    git
    tmux
    jq
    fastfetch
  ];

  system.stateVersion = "26.11";
}
