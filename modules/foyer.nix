# Foyer: signed server stats for vestal's Systems widget (home/modules/vestal.nix).
# Only the API runs, no dashboard. Reach it over Tailscale; port 8420 is not
# opened in the firewall here.
{
  config,
  lib,
  pkgs,
  vars,
  ...
}:

let
  cfg = config.services.foyer;

  # Container stats need both foyer's option and docker itself.
  dockerEnabled = cfg.docker.enable && config.virtualisation.docker.enable;

  configJson = builtins.toJSON {
    mode = "api-only";
    port = cfg.port;
    domain = cfg.domain;
    data_dir = cfg.dataDir;
    hostname = config.networking.hostName;
    authorized_keys = cfg.authorizedKeys;
    # The API still has the dashboard's account routes; keep them shut.
    allow_signups = false;
    temperature_command = cfg.temperatureCommand;
    jellyfin =
      if cfg.jellyfin.enable then
        {
          url = cfg.jellyfin.url;
          api_key_file = cfg.jellyfin.apiKeyFile;
        }
      else
        null;
    minecraft =
      if cfg.minecraft.enable then
        {
          address = cfg.minecraft.address;
        }
      else
        null;
  };
in
{
  options.services.foyer = {
    enable = lib.mkEnableOption "Foyer server stats API";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8420;
    };

    domain = lib.mkOption {
      type = lib.types.str;
      description = "Name of this instance";
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/foyer";
    };

    jwtSecretFile = lib.mkOption {
      type = lib.types.path;
      description = "Path to file containing JWT signing key (>= 32 bytes)";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ vars.user.sshLogin ];
      description = "SSH public keys authorized for API access";
    };

    temperatureCommand = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "External command that outputs CPU temperature in °C as an integer";
    };

    nvidiaPackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        Optional NVIDIA driver package (typically `config.hardware.nvidia.package.bin`).
        When set, its bin/ is added to the foyer service path so `nvidia-smi`
        is available for GPU stats.
      '';
    };

    jellyfin = {
      enable = lib.mkEnableOption "Jellyfin streams API";
      url = lib.mkOption {
        type = lib.types.str;
        default = "http://localhost:8096";
      };
      apiKeyFile = lib.mkOption {
        type = lib.types.path;
        default = "";
      };
    };

    minecraft = {
      enable = lib.mkEnableOption "Minecraft Server List Ping probe";
      address = lib.mkOption {
        type = lib.types.str;
        default = "localhost:25565";
        description = "host:port of the Minecraft server to probe";
      };
    };

    docker.enable = lib.mkOption {
      type = lib.types.bool;
      default = config.virtualisation.docker.enable;
      defaultText = lib.literalExpression "config.virtualisation.docker.enable";
      description = ''
        Container stats through the docker socket. Turn off on hosts where
        dockerd is socket-activated and stops when idle, since foyer runs
        `docker ps` every 30 s and would keep it awake.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.etc."foyer/config.json".text = configJson;

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0750 foyer foyer -"
      "d ${cfg.dataDir}/files 0750 foyer foyer -"
    ];

    users.users.foyer = {
      isSystemUser = true;
      group = "foyer";
      extraGroups = lib.optional dockerEnabled "docker";
      home = cfg.dataDir;
    };
    users.groups.foyer = { };

    systemd.services.foyer = {
      description = "Foyer server stats API";
      after = [ "network-online.target" ] ++ lib.optional dockerEnabled "docker.service";
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      # The config is read once at start, from a path that never changes.
      restartTriggers = [ configJson ];

      path =
        lib.optional dockerEnabled config.virtualisation.docker.package
        ++ lib.optional config.boot.zfs.enabled pkgs.zfs
        ++ lib.optional (cfg.nvidiaPackage != null) cfg.nvidiaPackage
        ++ lib.optionals (cfg.temperatureCommand != "") [
          pkgs.bash
          pkgs.openssh
          pkgs.iproute2
          pkgs.coreutils
          pkgs.gawk
        ];

      serviceConfig = {
        Type = "simple";
        User = "foyer";
        Group = "foyer";
        ExecStart = "${pkgs.foyer}/bin/foyer --config /etc/foyer/config.json --jwt-secret-file ${cfg.jwtSecretFile}";
        Restart = "always";
        RestartSec = "5s";

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ cfg.dataDir ] ++ lib.optional dockerEnabled "/run/docker.sock";
        PrivateTmp = true;
        ProtectClock = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;

        # Read /proc and /sys for health metrics
        ReadOnlyPaths = [
          "/proc"
          "/sys"
        ];

        # Docker socket access for container listing
        SupplementaryGroups = lib.optional dockerEnabled "docker";
      };
    };
  };
}
