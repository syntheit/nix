{
  pkgs,
  inputs,
  hostName,
  ...
}:

{
  # Prisma engines - use nixpkgs engines system-wide instead of per-project flakes
  home.sessionVariables = {
    PRISMA_SCHEMA_ENGINE_BINARY = "${pkgs.prisma-engines}/bin/schema-engine";
    PRISMA_QUERY_ENGINE_BINARY = "${pkgs.prisma-engines}/bin/query-engine";
    PRISMA_QUERY_ENGINE_LIBRARY = "${pkgs.prisma-engines}/lib/libquery_engine.node";
    PRISMA_FMT_BINARY = "${pkgs.prisma-engines}/bin/prisma-fmt";
    PRISMA_ENGINES_CHECKSUM_IGNORE_MISSING = "1";
  };

  home.packages = with pkgs; [
    # CLI tools
    (pkgs.writeShellScriptBin "raven-status" ''exec ssh raven raven-status "$@"'')
    sops
    ssh-to-age
    btop
    fastfetch
    figlet
    pipes
    tmux
    toilet
    mosh
    foyer # foyer-api, for vestal's Systems widget (home/modules/vestal.nix)
    lazygit
    yazi
    tldr
    wget
    tree
    ripgrep
    fd
    unzip
    cowsay
    dig
    bc
    openssl
    traceroute
    usbutils
    pv
    inetutils
    sshfs
    libarchive
    ack
    pciutils
    hwinfo
    lsof
    e2fsprogs
    gnumake
    duf
    plocate
    nixfmt
    nix-output-monitor
    ookla-speedtest
    screen

    # Development
    prisma-engines
    typst
    gh
    jq
    htmlq
    kubectl
    kubernetes-helm
    devenv
    distrobox
    dbeaver-bin
    vscode
    awscli2
    zip
    aws-sam-cli
    claude-code
    yt-dlp
    pnpm
    nodejs
    python3
    go

    # Media
    imagemagick
    ffmpeg-full
    # mantle: cudaSupport only adds the driver runpath to OBS's NVENC probe;
    # without it the NVENC encoders stay hidden. Cached on cache.nixos-cuda.org.
    (if hostName == "mantle" then obs-studio.override { cudaSupport = true; } else obs-studio)
    spotify
    playerctl
    vlc
    qbittorrent
    mousai

    # Graphics & documents
    libreoffice
    # Sweet Home 3D (floor plans, Loyola apartment). The stock launcher breaks on
    # NixOS + Hyprland + NVIDIA: JOGL cannot find libGL (black window), Swing
    # copies the dark GTK theme, and "-cp ... -d64" land in the app's own args,
    # so a file argument is never opened. Rewrite the launcher.
    (pkgs.symlinkJoin {
      name = "sweethome3d-fixed";
      paths = [ sweethome3d.application ];
      postBuild = ''
        rm $out/bin/sweethome3d
        sed -e 's#-Dsun.java2d.opengl=true#-Dsun.java2d.opengl=false -Dswing.defaultlaf=javax.swing.plaf.nimbus.NimbusLookAndFeel -Dawt.useSystemAAFontSettings=on -Dswing.aatext=true#' \
            -e 's# -cp [^ ]*Help.jar##' \
            -e 's# -d64 "\$@"# ''${1:+-open} "\$@"#' \
            -e '/^exec /i export _JAVA_AWT_WM_NONREPARENTING=1\nexport LD_LIBRARY_PATH=${pkgs.libglvnd}/lib:/run/opengl-driver/lib' \
            ${sweethome3d.application}/bin/sweethome3d > $out/bin/sweethome3d
        chmod +x $out/bin/sweethome3d
      '';
    })
    ghostscript
    pdftk
    loupe
    baobab

    # Hyprland & desktop
    hypridle
    hyprpicker
    hyprpolkitagent
    hyprsunset
    grimblast
    satty
    wf-recorder
    slurp
    pavucontrol
    pamixer
    nwg-displays
    networkmanagerapplet
    wl-clipboard
    (pkgs.callPackage ../../packages/hyprland-dynamic-borders { })

    # System & apps
    scrcpy
    tor-browser
    brave
    # The flake's passthru still says `ffmpegSupport`, but nixpkgs' wrapFirefox
    # now reads `withFFmpeg`, so the stock package ships without libavcodec and
    # H.264/AAC media (Instagram, many news sites) silently fails to play.
    (pkgs.wrapFirefox (
      inputs.zen-browser.packages.${pkgs.stdenv.hostPlatform.system}.zen-browser-unwrapped.overrideAttrs
        (old: {
          passthru = old.passthru // {
            withFFmpeg = true;
          };
        })
    ) { pname = "zen-browser"; })
    signal-desktop
    telegram-desktop
    slack
    virt-manager
    papirus-icon-theme
    popsicle
    prismlauncher
    lshw-gui
    parted
    gptfdisk
    cpupower-gui
    jre8
    nautilus
    file-roller
    mission-center
    resources
    gnome-2048
    gnome-calculator
    gnome-disk-utility
    papers
    snapshot
    zathura
    libnotify
    kdePackages.qt6ct
    libsForQt5.qt5ct
    kdePackages.qtwayland
    libsForQt5.qtwayland
    kdePackages.qtstyleplugin-kvantum
    libsForQt5.qtstyleplugin-kvantum
    # ladybird — removed 2026-08-31: marked insecure in nixpkgs (CVE-2026-58592,
    # drive-by RCE via the WebAssembly ESM loader). Re-add once nixpkgs ships a
    # patched build and drops the knownVulnerabilities entry.
    obsidian
  ];
}
