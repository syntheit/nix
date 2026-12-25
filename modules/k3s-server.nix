# One server of the embedded-etcd k3s cluster (bedrock, harbor, vista).
# All cluster traffic (API, etcd, kubelet, flannel) runs over Tailscale.
#
# Pod and service CIDRs stay at the k3s defaults (10.42/16, 10.43/16); they are
# checked free on all three hosts.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.k3sCluster;

  # One folder per app under /var/lib/k3s-files: this node's full copy of its
  # files (k8s/components/filesync). The number is the uid its pods run as; they
  # cannot create or chown the folder themselves.
  appFiles = {
    docmost = 1000;
    paperless = 315;
    vaultwarden = 10001;
  };

  # tailscaled being started does not mean the interface has its address yet.
  # Binding etcd before that fails, so wait, then give up and let Restart retry.
  waitForNodeIP = pkgs.writeShellScript "k3s-wait-for-node-ip" ''
    for ((i = 0; i < 60; i++)); do
      if ${pkgs.iproute2}/bin/ip -4 -o addr show dev tailscale0 2>/dev/null \
        | ${pkgs.gnugrep}/bin/grep -qF " inet ${cfg.nodeIP}/"; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "tailscale0 does not hold ${cfg.nodeIP} after 60s" >&2
    exit 1
  '';

  # tmpfiles leaves an existing plain directory alone and tolerates its own
  # failures, so check. 256 is the inode of every btrfs subvolume root.
  requireSubvolume = pkgs.writeShellScript "k3s-require-subvolume" ''
    if [ "$(${pkgs.coreutils}/bin/stat -c %i /var/lib/rancher)" != 256 ]; then
      echo "/var/lib/rancher is not a btrfs subvolume, refusing to start" >&2
      exit 1
    fi
  '';

  # etcd has no leader priority, so a far-away node has to hand leadership back.
  # It only ever moves leadership, and keeps it when no preferred peer is fit.
  yieldLeadership = pkgs.writeShellScript "etcd-yield-leadership" ''
    set -u
    tls=/var/lib/rancher/k3s/server/tls/etcd
    local_ep=https://${cfg.nodeIP}:2379

    etcdctl() {
      ${pkgs.etcd}/bin/etcdctl --cacert="$tls/server-ca.crt" \
        --cert="$tls/client.crt" --key="$tls/client.key" \
        --dial-timeout=5s --command-timeout=5s "$@"
    }
    status() { etcdctl --endpoints="$1" endpoint status --write-out=fields 2>/dev/null; }
    # Compared as text: member IDs exceed 2^53, so a JSON parser may round them.
    field() {
      ${pkgs.gawk}/bin/awk -v key="\"$2\"" '$1 == key { print $3; exit }' <<<"$1"
    }

    own=$(status "$local_ep") || exit 0
    id=$(field "$own" MemberID)
    [[ -n $id && $id == "$(field "$own" Leader)" ]] || exit 0

    # The simple output prints IDs in hex, which is what move-leader takes.
    members=$(etcdctl --endpoints="$local_ep" member list --write-out=simple) || exit 0

    for peer in ${lib.escapeShellArgs cfg.yieldLeadershipTo}; do
      target=$(${pkgs.gawk}/bin/awk -F', ' -v url="https://$peer:2380" \
        '$2 == "started" && $4 == url && $6 == "false" { print $1; exit }' <<<"$members")
      [[ -n $target ]] || continue

      ep=https://$peer:2379
      etcdctl --endpoints="$ep" endpoint health >/dev/null 2>&1 || continue
      theirs=$(field "$(status "$ep")" RaftIndex)
      # Read ours after theirs, so time spent on the peer cannot hide its lag.
      mine=$(field "$(status "$local_ep")" RaftIndex)
      [[ $theirs =~ ^[0-9]+$ && $mine =~ ^[0-9]+$ ]] || continue
      ((mine - theirs <= 1000)) || continue

      if etcdctl --endpoints="$local_ep" move-leader "$target" >/dev/null; then
        echo "moved etcd leadership to $peer ($target)"
        exit 0
      fi
    done
    echo "leading etcd, no preferred peer can take over"
  '';
in
{
  options.services.k3sCluster = {
    enable = lib.mkEnableOption "a k3s server in the HA cluster";

    nodeIP = lib.mkOption {
      type = lib.types.str;
      description = "This node's Tailscale IPv4 address";
    };

    serverAddr = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "https://100.64.0.1:6443";
      description = "Existing server to join. Empty means this node initializes the cluster.";
    };

    yieldLeadershipTo = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Tailscale IPv4 addresses of peers, most preferred first. When this node
        becomes etcd leader it hands leadership to the first healthy one.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # One value for all three servers, so it has its own file.
        sops.secrets.k3s_token.sopsFile = ../secrets/k3s.yaml;

        services.k3s = {
          enable = true;
          role = "server";
          clusterInit = cfg.serverAddr == "";
          serverAddr = cfg.serverAddr;
          tokenFile = config.sops.secrets.k3s_token.path;
          nodeIP = cfg.nodeIP;
          disable = [
            "traefik"
            "servicelb"
          ];
          extraFlags = [
            "--flannel-iface=tailscale0"
            # etcd defaults assume a LAN; vista is ~160 ms from the other two.
            "--etcd-arg=heartbeat-interval=250"
            "--etcd-arg=election-timeout=3000"
            "--secrets-encryption"
            # kube-proxy DNATs NodePorts before the INPUT firewall sees them, so
            # without this they are open on the public IP.
            "--kube-proxy-arg=nodeport-addresses=100.64.0.0/10"
          ];
        };

        # This node's copy of Linkding's saved files (k8s/apps/linkding). Pods
        # use it as uid 33 and cannot create or chown it themselves.
        systemd.tmpfiles.rules = [
          "d /var/lib/linkding-files 0750 33 33 -"
          "d /var/lib/k3s-files 0755 root root -"
        ]
        ++ lib.mapAttrsToList (
          app: uid: "d /var/lib/k3s-files/${app} 0750 ${toString uid} ${toString uid} -"
        ) appFiles;

        # Pods reach the API server and kubelet on the host through cni0 and
        # flannel.1. No public ports are opened.
        networking.firewall.trustedInterfaces = [
          "tailscale0"
          "cni0"
          "flannel.1"
        ];

        systemd.services.k3s = {
          after = [ "tailscaled.service" ];
          wants = [ "tailscaled.service" ];
          serviceConfig.ExecStartPre = [ "${waitForNodeIP}" ];
        };
      }

      (lib.mkIf (cfg.yieldLeadershipTo != [ ]) {
        # No ordering on k3s: the script does nothing while etcd is not answering.
        systemd.services.etcd-yield-leadership = {
          description = "Hand etcd leadership to a preferred peer";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${yieldLeadership}";
            TimeoutStartSec = "1min";

            # Root only to read the k3s certs, which it owns.
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectControlGroups = true;
            ProtectClock = true;
            ProtectHostname = true;
            RestrictNamespaces = true;
            RestrictSUIDSGID = true;
            RestrictRealtime = true;
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [ "@system-service" ];
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            IPAddressDeny = "any";
            IPAddressAllow = [ cfg.nodeIP ] ++ cfg.yieldLeadershipTo;
          };
        };

        systemd.timers.etcd-yield-leadership = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "3min";
            OnUnitActiveSec = "1min";
            AccuracySec = "5s";
          };
        };
      })

      # etcd and containerd churn must stay out of snapshots of the root
      # subvolume, which would pin it. tmpfiles runs before k3s both at boot and
      # on a switch (sysinit-reactivation.target).
      (lib.mkIf (config.fileSystems."/".fsType == "btrfs") {
        systemd.tmpfiles.rules = [ "v /var/lib/rancher 0755 root root -" ];
        systemd.services.k3s.serviceConfig.ExecStartPre = lib.mkBefore [ "${requireSubvolume}" ];
      })

      # flannel and tailscale install their own routes and rules; networkd would
      # otherwise remove them when it reconfigures.
      (lib.mkIf config.networking.useNetworkd {
        systemd.network.config.networkConfig = {
          ManageForeignRoutes = false;
          ManageForeignRoutingPolicyRules = false;
        };
      })
    ]
  );
}
