{ config, pkgs, ... }:

let
  # CouchDB settings Obsidian Self-hosted LiveSync needs (single node, CORS
  # for the desktop + mobile app origins, large request/doc limits).
  couchdbLivesyncIni = pkgs.writeText "couchdb-livesync.ini" ''
    [couchdb]
    single_node = true
    max_document_size = 50000000

    [chttpd]
    require_valid_user = true
    max_http_request_size = 4294967296
    enable_cors = true

    [chttpd_auth]
    require_valid_user = true
    authentication_redirect = /_utils/session.html

    [httpd]
    WWW-Authenticate = Basic realm="couchdb"
    enable_cors = true

    [cors]
    origins = app://obsidian.md,capacitor://localhost,http://localhost
    credentials = true
    headers = accept, authorization, content-type, origin, referer
    methods = GET, PUT, POST, HEAD, DELETE
    max_age = 3600
  '';

  linuxserverEnv = {
    PUID = "1000";
    PGID = "1000";
    TZ = "America/New_York";
  };
in
{
  virtualisation.oci-containers.containers = {
    # ===== VAULTWARDEN (standalone, SQLite) =====
    # Moved to the k3s cluster on 2026-12-25 (k8s/apps/vaultwarden). Kept, not
    # started: its data is the state at the move, for going back.
    vaultwarden = {
      autoStart = false;
      image = "vaultwarden/server:latest";
      environmentFiles = [ config.sops.templates."vaultwarden.env".path ];
      ports = [ "127.0.0.1:29446:80" ];
      volumes = [
        "/arespool/appdata/vaultwarden:/data"
      ];

    };

    # ===== LINKDING =====
    # Moved to the k3s cluster on 2026-12-25 (k8s/apps/linkding). Kept, not
    # started: its data is the state at the move, for going back.
    linkding = {
      autoStart = false;
      image = "sissbruecker/linkding:latest-plus";
      environmentFiles = [ config.sops.templates."linkding.env".path ];
      ports = [ "127.0.0.1:28793:9090" ];
      volumes = [
        "/arespool/appdata/linkding:/etc/linkding/data"
      ];

    };

    # ===== SCRUTINY (drive health monitoring) =====
    scrutiny = {
      image = "ghcr.io/analogj/scrutiny:master-omnibus";
      ports = [
        "127.0.0.1:5153:8080"
        "127.0.0.1:39419:8086"
      ];
      volumes = [
        "/run/udev:/run/udev:ro"
        "/arespool/appdata/srcutiny/config:/opt/scrutiny/config"
        "/arespool/appdata/srcutiny/influxdb:/opt/scrutiny/influxdb"
      ];
      extraOptions = [
        "--cap-add=SYS_RAWIO"
        "--cap-add=SYS_ADMIN"
        "--device=/dev/nvme0"
        "--device=/dev/nvme1"
        "--device=/dev/nvme2"
        "--device=/dev/sda"
        "--device=/dev/sdb"
        "--device=/dev/sdc"
        "--device=/dev/sdd"
        "--device=/dev/sde"
        "--device=/dev/sdf"
      ];

    };

    # ===== SYNCTHING =====
    syncthing = {
      image = "lscr.io/linuxserver/syncthing:latest";
      environment = linuxserverEnv;
      ports = [
        "127.0.0.1:8384:8384"
        "22000:22000/tcp"
        "22000:22000/udp"
        "21027:21027/udp"
      ];
      volumes = [
        "/arespool/appdata/syncthing/config:/config"
        "/arespool/nextcloud/data/topikzero/files/Sync:/config/Sync"
      ];

    };

    # ===== TRACEARR =====
    tracearr = {
      image = "ghcr.io/connorgallopo/tracearr:supervised";
      ports = [ "127.0.0.1:7898:3000" ];
      environment = {
        TZ = "America/New_York";
        LOG_LEVEL = "info";
      };
      volumes = [
        "tracearr_tracearr_postgres:/data/postgres"
        "tracearr_tracearr_redis:/data/redis"
        "tracearr_tracearr_data:/data/tracearr"
      ];
      extraOptions = [
        "--shm-size=256m"
        "--memory=2g"
      ];

    };

    # ===== KARAKEEP (shared karakeep_default network) =====
    karakeep = {
      image = "ghcr.io/karakeep-app/karakeep:release";
      environmentFiles = [ config.sops.templates."karakeep.env".path ];
      ports = [ "127.0.0.1:3030:3000" ];
      volumes = [
        "/arespool/appdata/karakeep:/data"
      ];
      dependsOn = [
        "karakeep_meilisearch"
        "karakeep_chrome"
      ];
      extraOptions = [ "--network=karakeep_default" ];

    };
    karakeep_meilisearch = {
      # Version follows Karakeep's docker-compose.yml. A bump needs a one-off
      # start with MEILI_UPGRADE_DB=true.
      image = "getmeili/meilisearch:v1.55.0";
      environmentFiles = [ config.sops.templates."karakeep-meilisearch.env".path ];
      environment = {
        MEILI_NO_ANALYTICS = "true";
      };
      volumes = [
        "karakeep_meilisearch_data:/meili_data"
      ];
      extraOptions = [ "--network=karakeep_default" ];

    };
    karakeep_chrome = {
      # The image's entrypoint sets the remote-debugging flags itself; don't add them.
      image = "ghcr.io/karakeep-app/karakeep-chrome:release";
      cmd = [
        "--disable-gpu"
        "--disable-dev-shm-usage"
        "--hide-scrollbars"
        "--disable-blink-features=AutomationControlled"
        "--window-size=1440,900"
      ];
      extraOptions = [
        "--network=karakeep_default"
        "--init"
      ];

    };

    # ===== DOCMOST (shared docmost_default network) =====
    # Moved to the k3s cluster on 2026-12-25 (k8s/apps/docmost). Kept, not started:
    # its data is the state at the move, for going back.
    docmost = {
      autoStart = false;
      image = "docmost/docmost:latest";
      environmentFiles = [ config.sops.templates."docmost.env".path ];
      ports = [ "127.0.0.1:3040:3000" ];
      volumes = [
        "/arespool/appdata/docmost/storage:/app/data/storage"
      ];
      dependsOn = [
        "docmost_postgres"
        "docmost_redis"
      ];
      extraOptions = [ "--network=docmost_default" ];

    };
    docmost_postgres = {
      autoStart = false;
      image = "postgres:16-alpine";
      environmentFiles = [ config.sops.templates."docmost-postgres.env".path ];
      volumes = [
        "/arespool/appdata/docmost/postgres:/var/lib/postgresql/data"
      ];
      extraOptions = [ "--network=docmost_default" ];

    };
    docmost_redis = {
      autoStart = false;
      image = "redis:7-alpine";
      cmd = [
        "redis-server"
        "--appendonly"
        "yes"
      ];
      volumes = [
        "docmost_redis_data:/data"
      ];
      extraOptions = [ "--network=docmost_default" ];

    };

    # ===== COUCHDB (Obsidian Self-hosted LiveSync backend) =====
    couchdb = {
      image = "couchdb:3";
      environmentFiles = [ config.sops.templates."couchdb.env".path ];
      ports = [ "127.0.0.1:5984:5984" ];
      volumes = [
        "/arespool/appdata/couchdb/data:/opt/couchdb/data"
        "/arespool/appdata/couchdb/local.d:/opt/couchdb/etc/local.d"
      ];

    };
  };

  # The image's entrypoint chowns/chmods everything under /opt/couchdb and
  # writes the admin hash into local.d, so local.d must be writable — a
  # read-only store mount would fail. Re-seed the LiveSync ini on every start.
  systemd.services.docker-couchdb.preStart = ''
    install -D -m 0644 ${couchdbLivesyncIni} /arespool/appdata/couchdb/local.d/livesync.ini
  '';

  # Network dependencies
  systemd.services.docker-karakeep.after = [ "docker-networks.service" ];
  systemd.services.docker-karakeep_meilisearch.after = [ "docker-networks.service" ];
  systemd.services.docker-karakeep_chrome.after = [ "docker-networks.service" ];
  systemd.services.docker-docmost.after = [ "docker-networks.service" ];
  systemd.services.docker-docmost_postgres.after = [ "docker-networks.service" ];
  systemd.services.docker-docmost_redis.after = [ "docker-networks.service" ];
}
