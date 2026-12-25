{
  description = "NixOS Config Flake";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Darwin tracks nixpkgs-unstable, not nixos-unstable: nixpkgs-unstable is
    # the channel Hydra gates on darwin builds. (Pinned 2026-07-05 -> 2026-10-26
    # while ld64 957.1 SIGTRAPped on macOS 26.3.)
    nixpkgs-darwin.url = "github:nixos/nixpkgs/nixpkgs-unstable";

    # GNOME 49 pin for fajita's GNOME Shell Mobile session. verdre's
    # gnome-shell-mobile / mutter-mobile top out at the GNOME 49
    # (mobile-shell-devel-49) branch, so the mobile overlay
    # (packages/gnome-mobile) must be applied on a GNOME-49 base. This is
    # nixos-unstable @ 2026-05-05 — the last channel commit before GNOME 50
    # landed (gnome-shell 49.4). Bump in lockstep with the overlay's pins when
    # verdre moves to GNOME 50.
    nixpkgs-gnome49.url = "github:nixos/nixpkgs/bb39d8133e1b525230b72ec50862b193882cc910";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    zen-browser = {
      url = "github:youwen5/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    stylix = {
      url = "github:danth/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    affinity-nix = {
      url = "github:mrshmllow/affinity-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-darwin = {
      url = "github:LnL7/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    nix-homebrew = {
      url = "github:zhaofengli-wip/nix-homebrew";
    };

    windscribe = {
      url = "github:syntheit/windscribe-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    foyer = {
      url = "github:syntheit/foyer";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    elliot = {
      url = "github:syntheit/elliot";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    jelly-recs = {
      url = "github:syntheit/jelly-recs";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-avf = {
      # Our fork: upstream nix-community/nixos-avf is dormant (no commits since
      # 2026-01) and still sets the removed boot.initrd.systemd.enable. The fork
      # carries jaredmontoya's fix commit for nixos-unstable option removals.
      url = "github:syntheit/nixos-avf";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # AI coding agents (claude-code, opencode), updated daily from the
    # vendors' own release binaries. nixpkgs lags days behind, which
    # matters when a release adds a model: Opus 5.5 needs claude-code 2.1.280,
    # nixpkgs is on 2.1.278. Deliberately no `nixpkgs.follows`: that changes
    # every derivation hash, so the packages would miss cache.numtide.com.
    # See modules/numtide-cache.nix.
    llm-agents.url = "github:numtide/llm-agents.nix";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # vista's CI runner VMs (hosts/vista/ci-runner). Only the guest module is
    # used; vista runs the VMs from its own units, not microvm's host module.
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-hardware = {
      url = "github:NixOS/nixos-hardware";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Mobile NixOS — fajita (OnePlus 6T). mwlaboratories fork carries the SDM845
    # kernel 6.19 bump + depmod cross-compile fix; upstream is pinned to 6.4 and
    # stale. Imported as plain source (not a flake).
    mobile-nixos = {
      url = "github:mwlaboratories/mobile-nixos/sdm845-bleeding-edge";
      flake = false;
    };

    # Marble GNOME Shell theme — our fork adds GNOME 49/50 support + the
    # --gnome-version flag (needed to build the theme in a sandbox). Plain
    # Python source (not a flake); built by packages/marble-shell-theme and
    # wired up in hosts/fajita/theme.nix.
    marble-shell-theme = {
      url = "github:syntheit/Marble-shell-theme/gnome-49-50-support";
      flake = false;
    };

    # Passes — personal fork handles PKPass imports with unsafe or long serial
    # numbers and registers the app as a handler for PKPass/esPass files.
    passes = {
      url = "github:syntheit/passes/d3bfc6b";
      flake = false;
    };

    deus = {
      # git+ssh via the github-deus alias defined in
      # home/modules/ssh.nix → github.com + ~/.ssh/mainkey, which has
      # a deploy key on the deus repo. SSH keys don't expire,
      # unlike PATs — the previous git+https + /etc/nix/netrc path
      # silently broke whenever the GitHub PAT rotated out.
      url = "git+ssh://git@github-deus/NR-Product/deus.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    vestal = {
      url = "github:syntheit/vestal";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    # Telmo — network/bluetooth/sound popups (home/modules/telmo.nix).
    telmo = {
      url = "github:syntheit/telmo";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
    };

    # Anchorage — native GTK4/libadwaita Linkding client (Linkding bookmarks).
    anchorage = {
      url = "git+ssh://git@github.com/syntheit/anchorage.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Jotter — native GTK4/libadwaita Memos client (notes.matv.io).
    jotter = {
      url = "git+ssh://git@github.com/syntheit/jotter.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Warden — native GTK4/libadwaita Bitwarden/Vaultwarden client (over rbw).
    warden = {
      url = "git+ssh://git@github.com/syntheit/warden.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Courier — native GTK4/libadwaita mobile email client (IMAP/SMTP, offline SQLite, privacy-first HTML).
    courier = {
      url = "git+ssh://git@github.com/syntheit/courier.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Paloma — native GTK4/libadwaita Telegram client (over TDLib). api_id/api_hash
    # are injected at RUNTIME from sops, not baked at build time (see
    # overlays/default.nix paloma-wrapped + hosts' secrets).
    paloma = {
      url = "git+ssh://git@github.com/syntheit/paloma.git";
      # Do NOT follow the system nixpkgs: paloma pins its own nixpkgs to the rev
      # whose `pkgs.tdlib` (1.8.65) matches tdlib-rs 1.4's frozen bindings. The
      # system nixpkgs moved to tdlib 1.8.66 which renamed a Message field
      # (is_paid_ton_ -> is_paid_gram_suggested_post); following it made the
      # generated deserializer panic (missing field) and the app crash on load.
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      affinity-nix,
      ...
    }@inputs:
    let
      inherit (nixpkgs) lib;
      vars = import ./vars;
      # These projects only ship on fajita and their source checkouts live on
      # Harbor.  Keeping them out of `inputs` means other hosts can update this
      # shared flake without requiring /home/matv/Projects to exist locally.
      localFajitaProject =
        name: rev: builtins.getFlake "git+file:///home/matv/Projects/${name}?rev=${rev}";
      specialArgs = {
        inherit inputs;
        inherit vars;
        extraLibs = import ./libs { inherit lib; };
      };

      ourOverlays =
        let
          o = import ./overlays { inherit inputs lib; };
        in
        [
          o.modifications
          o.additions
        ];

      # One host. `modules` is the exact import order (list options such as
      # systemPackages merge in it). `overlays` go before ours, which win.
      mkHost =
        builder: system:
        {
          hostName,
          modules,
          home,
          user ? vars.user.name,
          overlays ? [ ],
        }:
        let
          args = specialArgs // {
            inherit hostName;
          };
        in
        builder {
          inherit system;
          specialArgs = args;
          modules = modules ++ [
            {
              nixpkgs.overlays = overlays ++ ourOverlays;
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                backupFileExtension = "bkp";
                extraSpecialArgs = args;
                users.${user} = import home;
              };
            }
          ];
        };
      mkNixos = mkHost nixpkgs.lib.nixosSystem "x86_64-linux";
      mkDarwin = mkHost inputs.nix-darwin.lib.darwinSystem "aarch64-darwin";

      sops = inputs.sops-nix.nixosModules.sops;
      hm = inputs.home-manager.nixosModules.home-manager;

      # Hyprland desktops (mantle, ledger).
      windscribe = [
        inputs.windscribe.nixosModules.default
        { services.windscribe.enable = true; }
      ];
      desktopOverlays = [
        inputs.windscribe.overlays.default
        inputs.affinity-nix.overlays.default
      ];
      darwinModules = [
        inputs.sops-nix.darwinModules.sops
        inputs.nix-homebrew.darwinModules.nix-homebrew
        inputs.home-manager.darwinModules.home-manager
      ];
    in
    {
      # `nix fmt` formats every .nix file.
      formatter = lib.genAttrs [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (
        system: nixpkgs.legacyPackages.${system}.nixfmt-tree
      );

      # VM test, run by hand: nix build .#test-server-safety
      packages.x86_64-linux.test-server-safety = nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest ./tests/server-safety.nix;

      nixosConfigurations = {
        mantle = mkNixos {
          hostName = "mantle";
          modules = [
            ./hosts/mantle
            sops
            hm
          ]
          ++ windscribe;
          overlays = desktopOverlays;
          home = ./home;
        };

        # No sops: ledger has no secrets file.
        ledger = mkNixos {
          hostName = "ledger";
          modules = [
            ./hosts/ledger
            hm
          ]
          ++ windscribe;
          overlays = desktopOverlays;
          home = ./home;
        };

        harbor = mkNixos {
          hostName = "harbor";
          modules = [
            ./hosts/harbor
            sops
            hm
          ];
          user = "matv";
          home = ./hosts/harbor/home.nix;
        };

        conduit = mkNixos {
          hostName = "conduit";
          modules = [
            ./hosts/conduit
            sops
            hm
          ];
          user = "matv";
          home = ./hosts/conduit/home.nix;
        };

        # bedrock — RackNerd KVM VPS (Ashburn VA), installed with nixos-anywhere
        # + disko. Shares hosts/conduit's RackNerd base (modules/racknerd-vps.nix).
        bedrock = mkNixos {
          hostName = "bedrock";
          modules = [
            ./hosts/bedrock
            inputs.disko.nixosModules.disko
            sops
            hm
          ];
          user = "matv";
          home = ./hosts/bedrock/home.nix;
        };

        raven = mkHost nixpkgs.lib.nixosSystem "aarch64-linux" {
          hostName = "raven";
          modules = [
            ./hosts/raven
            sops
            hm
          ];
          user = "droid";
          home = ./hosts/raven/home.nix;
        };

        # fajita — OnePlus 6T running Mobile NixOS + GNOME Shell Mobile. Built on
        # harbor via aarch64-linux binfmt emulation; flashed to phone over
        # fastboot. Pinned to nixpkgs-gnome49 (GNOME 49.4) to match verdre's
        # mobile-shell-devel-49 overlay (packages/gnome-mobile).
        fajita = inputs.nixpkgs-gnome49.lib.nixosSystem {
          system = "aarch64-linux";
          specialArgs = specialArgs // {
            hostName = "fajita";
            localFajitaProjects = {
              calculator = localFajitaProject "calculator" "d5f662b89325f042a29a42ccbea23067a79404e5";
              bourse = localFajitaProject "bourse" "cb6fb484de2ccee653076e137101d780575a0a95";
              mirador = localFajitaProject "mirador" "409f57ed7b7f8112b1862001cdfb4e5425f34887";
              relay = localFajitaProject "relay" "dd6d219f47a3fcedfdba88f8e98c9776d3c01ea0";
            };
          };
          modules = [
            (import "${inputs.mobile-nixos}/lib/configuration.nix" { device = "oneplus-fajita"; })
            ./hosts/fajita
            inputs.sops-nix.nixosModules.sops
            inputs.home-manager.nixosModules.home-manager
            {
              # Windscribe doesn't ship aarch64 builds — skip on fajita; on the
              # phone use NetworkManager VPN profiles directly if needed.
              nixpkgs.overlays = [
                (import ./overlays { inherit inputs lib; }).modifications
                (import ./overlays { inherit inputs lib; }).additions
              ];
              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;
              home-manager.backupFileExtension = "bkp";
              home-manager.extraSpecialArgs = specialArgs // {
                hostName = "fajita";
              };
              home-manager.users."daniel" = import ./hosts/fajita/home.nix;
            }
          ];
        };

        # vista — 2019 16" MacBook Pro (MacBookPro16,1, Apple T2) repurposed as
        # an always-on headless server (lid shut, no GUI, ethernet, SSH-managed).
        vista = mkNixos {
          hostName = "vista";
          modules = [
            ./hosts/vista
            inputs.nixos-hardware.nixosModules.apple-t2
            inputs.disko.nixosModules.disko
            sops
            hm
          ];
          # Slim headless-server home profile — NOT the full ./home kitchen sink.
          home = ./hosts/vista/home.nix;
        };
      };

      darwinConfigurations = {
        swift = mkDarwin {
          hostName = "swift";
          modules = [ ./hosts/swift ] ++ darwinModules;
          home = ./hosts/swift/home.nix;
        };

        mini = mkDarwin {
          hostName = "mini";
          modules = [ ./hosts/mini ] ++ darwinModules;
          home = ./hosts/mini/home.nix;
        };
      };
    };
}
