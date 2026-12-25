{
  config,
  pkgs,
  lib,
  vars,
  ...
}:
{
  # Headless server: deliberately does NOT import ../../desktop (Hyprland,
  # greetd, Steam, the full font set). vista runs console-only and is managed
  # over SSH/Tailscale. Its slim package set lives in ./home.nix (it does NOT
  # import the full ./home kitchen sink either), and affinity is gated off in
  # system/default.nix.
  imports = [
    ../../modules/numtide-cache.nix
    ./hardware.nix
    ../../modules/btrbk-root.nix
    ../../modules/deus-cli.nix
    ../../modules/foyer.nix
    ../../modules/k3s-server.nix
    ./disko.nix
    ./secrets.nix
    ./invidious.nix
    ./nix-builder.nix
    ./deus-cli-release.nix # mini rsyncs signed deus CLI releases here (rrsync-only user)
    ./wg0-watchdog.nix # rebind wg0 when the conduit handshake goes stale (home WAN blips + double NAT)
    ./zot.nix # zot OCI registry on :5001
    ./flaresolverr.nix # challenge solver for the hunt engine (~/Projects/hunt), localhost:8191
    ./hunt.nix # hunt daily timer + ntfy alerts on the tailnet (:2586)
    ./memory.nix # memory tiers: agents, builds and hunt get hard caps
    ./nix-throttle.nix # nix builds: 2x4 cores, idle CPU/IO, BFQ (12-03 freezes)
    ./wardrobe-cutout.nix # construct wardrobe cut-out worker (rembg), pulls jobs from raven
    ./ci-runner # retrospend CI: one throwaway microVM per GitHub Actions job (parked, see below)
    ./ssd-write-cache.nix # why SSD cache flushes must stay on; clean poweroff on low battery
    ../../system
    ../../services
  ];

  # Agent worktrees pile up node_modules/.next and Go caches (~90 GB on
  # 2026-11-02); prune build output from ones idle for 14 days.
  diskHygiene.staleBuildOutput = {
    user = vars.user.name;
    roots = map (d: "/home/${vars.user.name}/${d}") [
      "Projects"
      "rs-runner"
      "wt"
    ];
    goCaches = map (d: "/home/${vars.user.name}/.cache/${d}") [
      "go-build"
      "go-build-codex"
      "codex-go-cache"
      "go-build-newbot"
    ];
  };

  # Parked 2026-11-04: retrospend is public, so GitHub's runners are free and
  # beat vista on its mostly single-threaded suite. Kept ready in case the repo
  # goes private or GitHub's terms change. Enabling it also needs the ci.yml
  # runs-on change (git history: "Run pg, e2e and visual pushes on the
  # self-hosted vista runner").
  retrospendCi.enable = false;

  networking.hostName = "vista";
  networking.useDHCP = lib.mkDefault true;

  # Foyer — server dashboard (API-only, no frontend needed). Reached over
  # Tailscale only: port 8420 is NOT opened in the firewall; tailscale0 is a
  # trusted interface below.
  services.foyer = {
    enable = true;
    mode = "api-only";
    domain = "vista.matv.io";
    allowSignups = false;
    jwtSecretFile = config.sops.secrets.foyer_jwt_secret.path;
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej daniel@matv.io"
    ];
  };

  # Passwordless sudo for the wheel user — matches mantle/harbor/conduit/fajita.
  security.sudo.wheelNeedsPassword = false;

  # ── Network / remote access ───────────────────────────────────────────────
  # vista's OWN tailscale stays on the personal (syntheit) tailnet — untouched
  # by the fleet migration. The malli tailnet lives entirely INSIDE the
  # headscale nspawn (its own tailscaled), so the two never collide.
  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" "wg0" ];

  # Docker-published ports (invidious :3000, zot :5001) are DNAT'd before the
  # INPUT chain, so the rules above never see them and the LAN could reach
  # both. Drop them in raw PREROUTING (before the DNAT) unless they come in on
  # Tailscale, WireGuard, a docker bridge or the k3s pod network (pods often
  # listen on 3000, and this would otherwise drop their traffic too).
  networking.firewall.extraCommands = ''
    ip46tables -t raw -N vista-docker-ports 2>/dev/null || ip46tables -t raw -F vista-docker-ports
    for i in lo tailscale0 wg0 docker0 br-+ cni0 flannel.1; do
      ip46tables -t raw -A vista-docker-ports -i "$i" -j RETURN
    done
    ip46tables -t raw -A vista-docker-ports -j DROP
    ip46tables -t raw -C PREROUTING -p tcp -m multiport --dports 3000,5001 -j vista-docker-ports 2>/dev/null \
      || ip46tables -t raw -A PREROUTING -p tcp -m multiport --dports 3000,5001 -j vista-docker-ports
  '';
  networking.firewall.extraStopCommands = ''
    ip46tables -t raw -D PREROUTING -p tcp -m multiport --dports 3000,5001 -j vista-docker-ports 2>/dev/null || true
  '';

  # oomd is on by default but monitors no cgroup here. Mask the daemon rather
  # than `systemd.oomd.enable = false`, which also drops the slice settings and
  # so stops every service on activation (see hosts/mantle/hardware.nix).
  systemd.services.systemd-oomd.enable = false;
  systemd.sockets.systemd-oomd.enable = false;

  # Was set by the removed headscale container NAT; kept so forwarding stays
  # on (wg0/tailscale/docker) and the running sysctl does not change.
  boot.kernel.sysctl."net.ipv4.ip_forward" = 1;

  # Leftover from the removed headscale container veth. Kept for now ONLY so the
  # NetworkManager.conf is unchanged and activation does not restart
  # NetworkManager (vista is reached over the network). Drop it at the next
  # planned reboot.
  networking.networkmanager.unmanaged = lib.mkBefore [ "interface-name:ve-headscale" ];

  # k3s: node 3 of 3, joins the cluster bedrock initialized.
  services.k3sCluster = {
    enable = true;
    nodeIP = "100.96.21.56";
    serverAddr = "https://100.69.189.42:6443";
    # 160 ms from the other two: leading from here slows every API call there.
    yieldLeadershipTo = [ "100.69.189.42" "100.109.63.87" ];
  };

  # ── WireGuard link to conduit (fleet control-plane relay) ─────────────────
  # vista = 10.100.0.4 on the hub-and-spoke wg0 mesh (conduit = 10.100.0.1 hub,
  # harbor = .2, mantle = .3). Same shape as harbor/mantle: vista dials conduit's
  # public endpoint; conduit forwards fleet-facing traffic (headscale :8085,
  # deus :8086, git :9418, registry :5000/:5001, operator ssh :2222) here over
  # this link. Private key re-keyed into secrets/vista-deus.yaml.
  networking.wg-quick.interfaces.wg0 = {
    address = [ "10.100.0.4/24" ];
    privateKeyFile = config.sops.secrets.vista_wg_private_key.path;
    peers = [
      {
        publicKey = "bhXOmLJsZDR0ZeF/Wnzt116Jw0tHzbfhoe2kG2+ZDAw="; # conduit
        endpoint = "192.3.203.146:51820";
        allowedIPs = [ "10.100.0.1/32" ]; # hub only; spoke-to-spoke routes via conduit socat
        persistentKeepalive = 25;
      }
    ];
  };

  # SSH: key-only. openFirewall=true keeps it reachable on the LAN for the
  # bootstrap phase (and it's a stationary box on a trusted home LAN). Tighten
  # to Tailscale-only later by flipping this to false — Tailscale traffic
  # already bypasses the firewall via trustedInterfaces above.
  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  users.users."${vars.user.name}" = {
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej daniel@matv.io"
    ];
  };

  # ── Clock / DNS resilience (T2 RTC comes up at 1970 every boot) ────────────
  # This MacBook's hardware clock reads the Unix epoch on every cold boot — a
  # known T2-under-Linux quirk (the RTC isn't persisted/read the way a PC's CMOS
  # clock is). A 1970 clock is normally self-healing once NTP syncs, but here it
  # deadlocks against our DNS stack:
  #
  #   wrong clock → every TLS cert is "not yet valid" → NextDNS DNS-over-TLS
  #   (system/default.nix, strict) can't handshake → ALL system DNS dies →
  #   systemd-timesyncd can't resolve the NTP *pool hostnames* → clock never
  #   gets corrected → tailscaled can't reach controlplane.tailscale.com (its
  #   HTTPS bootstrap also fails cert validation) → the box drops off Tailscale
  #   and is unreachable. (Diagnosed 2026-07-07: vista had been offline 22d.)
  #
  # Two independent breaks so a reboot can't re-enter the deadlock:
  #
  # 1) Sync time WITHOUT DNS. Pin NTP servers by IP (Google + Cloudflare
  #    anycast) so timesyncd sets a correct clock from a raw UDP/123 exchange —
  #    no name resolution, no TLS, works fine at 1970. This is the real fix.
  #    (cf. fajita's swclock-offset, which solves the same 1970 RTC problem
  #    from disk; NTP-by-IP is the network-side equivalent.)
  services.timesyncd.servers = [
    # Google Public NTP (time.google.com anycast)
    "216.239.35.0"
    "216.239.35.4"
    "216.239.35.8"
    "216.239.35.12"
    # Cloudflare NTP (time.cloudflare.com anycast)
    "162.159.200.1"
    "162.159.200.123"
  ];
  # Once the clock is sane and DNS is back, the normal pool is fine too.
  services.timesyncd.settings.Time.FallbackNTP = [
    "0.nixos.pool.ntp.org"
    "1.nixos.pool.ntp.org"
    "2.nixos.pool.ntp.org"
    "3.nixos.pool.ntp.org"
  ];

  # 2) Keep DNS alive during the brief boot window before timesyncd's first
  #    sync (and if the NTP IPs are ever unreachable). Downgrade DoT from strict
  #    to opportunistic ON THIS HOST ONLY: resolved still encrypts to NextDNS,
  #    but no longer requires a valid certificate, so a 1970 clock (or a blocked
  #    :853) transparently falls back instead of nuking resolution. Acceptable
  #    on a stationary home-LAN server; every other host keeps strict DoT.
  services.resolved.settings.Resolve.DNSOverTLS = lib.mkForce "opportunistic";

  system.stateVersion = "25.05";
}
