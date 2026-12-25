{
  lib,
  pkgs,
  inputs,
  vars,
  hostName,
  config,
  ...
}:
{
  imports = [
    # Cross-platform modules (work on both Linux and Darwin)
    inputs.nix-index-database.homeModules.nix-index
    inputs.stylix.homeModules.stylix
    ./modules/stylix.nix
    ./modules/ghostty.nix
    ./modules/git.nix
    ./modules/neovim.nix
    ./modules/ssh.nix
    ./modules/opencode.nix
    ./modules/agents.nix
    ./shell.nix

    # macOS-specific modules
    ./modules/sketchybar.nix
    ./modules/app-tweaks.nix
    ./modules/vestal.nix
    ./modules/telmo.nix
    ./modules/tmux.nix
    ./modules/eq.nix
    # ./modules/overview.nix  # off for now: 3-finger gestures were annoying; OmniWM trial may replace it
    ./modules/volume-panel.nix
    ./modules/wallpaper-darwin.nix
    ./modules/menubar-blocker.nix
    ./modules/square-corners.nix
    ./modules/caps-led-off.nix
  ];

  home.username = vars.user.name;
  home.homeDirectory = "/Users/${vars.user.name}";

  home.stateVersion = "24.11";

  home.shellAliases = {
    btw = "${pkgs.fastfetch}/bin/fastfetch";
    igrep = "grep -i";
    k = "kubectl";
    highlight = "grep --color=always -e \"^\"";
  };

  home.sessionPath = [
    # GNU coreutils unprefixed (override BSD tools with GNU versions)
    "${pkgs.coreutils}/libexec/gnubin"
    "${pkgs.findutils}/libexec/gnubin"
    "${pkgs.gnugrep}/libexec/gnubin"
    "${pkgs.gnused}/libexec/gnubin"
    "${pkgs.gawk}/libexec/gnubin"
    "/opt/homebrew/bin"
    "/opt/homebrew/sbin"
    "/run/current-system/sw/bin"
  ];

  home.packages = with pkgs; [
    awscli2
    aws-sam-cli
    btop
    claude-code
    coreutils
    sops
    ssh-to-age
    fastfetch
    fd
    ffmpeg
    findutils
    gawk
    gh
    gnugrep
    gnused
    go
    mas
    nodejs
    pnpm
    ripgrep
    foyer
    mosh
    spotify-player
    switchaudio-osx
    yt-dlp
  ];

  programs.yazi = {
    enable = true;
    shellWrapperName = "y";
    settings.mgr = {
      sort_by = "mtime";
      sort_reverse = true;
      sort_dir_first = false;
    };
  };

  # Screenshot to harbor — Shift+Cmd+X triggers interactive selection,
  # uploads to ~/screenshots/<hostName>/ on harbor for Claude Code to read.
  home.file.".local/bin/screenshot-to-harbor" = {
    executable = true;
    text = ''
      #!/bin/bash
      FILE="$(date +%Y%m%d-%H%M%S).png"
      LOCAL="/tmp/$FILE"
      REMOTE="screenshots/${hostName}"

      # Interactive selection screenshot
      screencapture -i "$LOCAL" 2>/dev/null

      # User cancelled the selection
      [ ! -f "$LOCAL" ] && exit 0

      # Ensure remote dir exists and upload; keep the file if harbor is unreachable
      if ssh -o ConnectTimeout=8 harbor "mkdir -p ~/$REMOTE" &&
        scp -q -o ConnectTimeout=8 "$LOCAL" "harbor:~/$REMOTE/$FILE"; then
        rm "$LOCAL"
        osascript -e "display notification \"$FILE uploaded to harbor\" with title \"Screenshot\""
      else
        mkdir -p "$HOME/Pictures/Screenshots"
        mv "$LOCAL" "$HOME/Pictures/Screenshots/"
        osascript -e "display notification \"Upload failed, kept in Pictures/Screenshots\" with title \"Screenshot\""
      fi
    '';
  };

  # Suppress "Last login: ..." message in new terminal windows
  home.file.".hushlogin".text = "";

  programs.home-manager.enable = true;
}
