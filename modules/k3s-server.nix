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
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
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
        disable = [ "traefik" "servicelb" ];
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

      # Pods reach the API server and kubelet on the host through cni0 and
      # flannel.1. No public ports are opened.
      networking.firewall.trustedInterfaces = [ "tailscale0" "cni0" "flannel.1" ];

      systemd.services.k3s = {
        after = [ "tailscaled.service" ];
        wants = [ "tailscaled.service" ];
        serviceConfig.ExecStartPre = [ "${waitForNodeIP}" ];
      };
    }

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
  ]);
}
