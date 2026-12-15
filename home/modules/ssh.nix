{
  pkgs,
  lib,
  config,
  hostName ? "unknown",
  ...
}:

let
  ravenPhoneIp = import ./raven-phone-ip.nix { inherit pkgs lib; };
  ravenTailscaleIp = "100.98.64.97";
  # raven-phone's ProxyCommand: dial whatever LAN IP the phone has right now.
  ravenPhoneProxy = pkgs.writeShellScript "raven-phone-proxy" ''
    ip=$(${ravenPhoneIp}/bin/raven-phone-ip) || exit 1
    exec ${pkgs.netcat-openbsd}/bin/nc "$ip" "$1"
  '';
  # raven's ProxyCommand on mantle: LAN hop through the phone's sshd when the
  # phone is on this LAN, else plain Tailscale (same host key either way,
  # since ssh keys it by the "raven" alias).
  ravenLanProxy = pkgs.writeShellScript "raven-lan-proxy" ''
    if ${ravenPhoneIp}/bin/raven-phone-ip >/dev/null; then
      exec ssh -o ControlMaster=no -o ControlPath=none raven-phone 'exec nc "$(ip -4 neigh | awk "/avf_tap/ && /lladdr/ {print \$1; exit}")" 22'
    fi
    echo "raven: phone not on this LAN, using Tailscale" >&2
    exec ${pkgs.netcat-openbsd}/bin/nc ${ravenTailscaleIp} 22
  '';
in
{
  home.file.".ssh/config".force = true;

  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    # The freeform `settings` API uses upstream OpenSSH directive names
    # (HostName, IdentityFile, User, Port, ...) directly. Attribute names are
    # interpreted as `Host` patterns unless prefixed with `Host `/`Match `.
    settings = {
      "*" = {
        IdentityFile = "~/.ssh/mainkey";
        # Reuse connections — eliminates handshake on subsequent sessions
        ControlMaster = "auto";
        ControlPath = "~/.ssh/sockets/%r@%h-%p";
        ControlPersist = "10m";
        # Don't wait for TCP ACK to send data
        TCPKeepAlive = "yes";
        # Detect dead connections faster
        ServerAliveInterval = 15;
        ServerAliveCountMax = 3;
        # Disable compression on fast links (adds latency)
        Compression = "no";
      };
      "harbor" = {
        HostName = "100.109.63.87";
        IdentityFile = "~/.ssh/mainkey";
        User = "matv";
        Port = 64829;
      };
      # bedrock: RackNerd VPS in Ashburn, third k3s voter.
      "bedrock" = {
        HostName = "100.69.189.42";
        IdentityFile = "~/.ssh/mainkey";
        User = "matv";
      };
      "harbor.tunnel" = {
        HostName = "harbor-ssh.matv.io";
        IdentityFile = "~/.ssh/mainkey";
        User = "matv";
        Port = 64829;
        ProxyCommand = "${pkgs.cloudflared}/bin/cloudflared access ssh --hostname %h";
      };
      # Colo NUC (Malli control plane), two ways in (rescue sshd: -p 4041 on nuc.wg); one HostKeyAlias so
      # they share a known_hosts entry (SHA256:TSnV9qCZ14+jjbFHnwOcuGxjrAd9FuJ7EYdNyHH8T4Q).
      # nuc: work Cloudflare tunnel + Access (browser login once a day).
      "nuc" = {
        HostName = "nuc-ssh.mallimax.net";
        User = "daniel";
        HostKeyAlias = "nuc";
        ProxyCommand = "${pkgs.cloudflared}/bin/cloudflared access ssh --hostname %h";
      };
      # nuc.wg: WireGuard through conduit (10.100.0.5, sshd :4040).
      "nuc.wg" = {
        HostName = "10.100.0.5";
        User = "daniel";
        Port = 4040;
        HostKeyAlias = "nuc";
        ProxyJump = "conduit";
      };
      "swift" = {
        HostName = "100.78.114.100";
        IdentityFile = "~/.ssh/mainkey";
        User = "daniel";
      };
      "mini" = {
        HostName = "100.75.241.25";
        IdentityFile = "~/.ssh/mainkey";
        User = "daniel";
      };
      "mantle" = {
        HostName = "100.75.104.50";
        IdentityFile = "~/.ssh/mainkey";
        User = "daniel";
      };
      "vista" = {
        HostName = "100.96.21.56";
        IdentityFile = "~/.ssh/mainkey";
        User = "daniel";
      };
      # fajita — OnePlus 6T phone on Tailscale. Used by the `f` session command (mosh).
      "fajita" = {
        HostName = "100.120.75.37";
        IdentityFile = "~/.ssh/mainkey";
        User = "daniel";
      };
      # On mantle (always home), reach raven's VM over the LAN by hopping
      # through the phone's own sshd — deterministic, ~3ms, no Tailscale
      # double-NAT hole-punch to go stale. Everyone else uses Tailscale.
      # The VM's DHCP subnet on the phone's AVF tap changes across reboots
      # (was 10.232.129.3, now 10.140.192.x), so look its IP up live.
      "raven" = {
        IdentityFile = "~/.ssh/mainkey";
        User = "droid";
        ConnectTimeout = 10;
      }
      // (
        if hostName == "mantle" then
          {
            ProxyCommand = "${ravenLanProxy}";
          }
        else
          {
            HostName = ravenTailscaleIp;
          }
      );
      "raven.tunnel" = {
        HostName = "raven-ssh.matv.io";
        IdentityFile = "~/.ssh/mainkey";
        User = "droid";
        ProxyCommand = "${pkgs.cloudflared}/bin/cloudflared access ssh --hostname %h";
      };
      "conduit" = {
        HostName = "192.3.203.146";
        IdentityFile = "~/.ssh/mainkey";
        User = "matv";
        Port = 64829;
      };
      # Lab VMs on harbor — proxy through harbor since they're on virbr0 NAT
      "turntable" = {
        HostName = "192.168.122.50";
        IdentityFile = "~/.ssh/mainkey";
        User = "root";
        ProxyJump = "harbor";
      };
      # Direct connection — runs from harbor (which is on the same virbr0 network).
      # From swift, use: ssh -J harbor user@192.168.122.200
      "haiku" = {
        HostName = "192.168.122.200";
        IdentityFile = "~/.ssh/mainkey";
        User = "user";
      };
      "gandalf" = {
        HostName = "100.64.0.2";
        IdentityFile = "~/.ssh/conduit_key";
        IdentitiesOnly = true;
        User = "tars";
      };
      "github.com" = {
        HostName = "github.com";
        User = "git";
        IdentityFile = "~/.ssh/mainkey";
      };
      # Alias for the NR-Product/deus repo (flake input, CLI release);
      # daniel's mainkey has access.
      "github-deus" = {
        HostName = "github.com";
        User = "git";
        IdentityFile = "~/.ssh/mainkey";
      };
    }
    # jump host for raven's LAN path — only defined on mantle
    // lib.optionalAttrs (hostName == "mantle") {
      # The phone's Termux sshd. No fixed IP: found by MAC on every connect
      # (raven-phone-ip.nix), host key pinned to the alias, not the address.
      "raven-phone" = {
        HostKeyAlias = "raven-phone";
        ProxyCommand = "${ravenPhoneProxy} %p";
        Port = 8022;
        User = "droid";
        IdentityFile = "~/.ssh/mainkey";
      };
    };
  };

  # SSH refuses to read a config file that is a symlink to a file owned by someone else.
  # In some Nix environments (like this one), the nix store is owned by 'nobody',
  # which makes SSH complain. This activation script replaces the symlink with a real copy.
  home.activation.fixSshConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    $DRY_RUN_CMD mkdir -p "$HOME/.ssh/sockets"
    SSH_CONFIG="$HOME/.ssh/config"
    if [ -L "$SSH_CONFIG" ]; then
      SRC=$(readlink -f "$SSH_CONFIG")
      $DRY_RUN_CMD rm -f "$SSH_CONFIG"
      $DRY_RUN_CMD cp "$SRC" "$SSH_CONFIG"
      $DRY_RUN_CMD chmod 600 "$SSH_CONFIG"
    fi
  '';
}
