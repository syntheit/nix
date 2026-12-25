{
  lib,
  pkgs,
  inputs,
  vars,
  extraLibs,
  config,
  ...
}:
{
  imports = [
    inputs.nix-index-database.homeModules.nix-index
    inputs.stylix.homeModules.stylix  # Load Stylix library
    ./modules/stylix.nix              # Load Stylix configuration
    ./modules/ssh.nix
    ./modules/tmux.nix
    ./modules/git.nix
    ./modules/neovim.nix
    ./modules/packages.nix
    ./modules/opencode.nix
    ./modules/agents.nix
    ./modules/hyprland.nix
    ./modules/screen-lock.nix
    ./modules/vestal.nix
    ./modules/telmo.nix
    ./modules/power-entries.nix
    ./modules/ghostty.nix
    ./modules/thunderbird.nix
    ./modules/mime-apps.nix
    ./modules/services.nix
    ./modules/zen.nix
    ./modules/spotify-cache.nix
    ./modules/dev-caches.nix
    ./modules/dunst.nix
    ./modules/wallpaper.nix
    ./modules/zed.nix
    ./modules/raven-scrcpy.nix
    ./modules/mac-mini-desktop.nix
    ./shell.nix
  ];

  home.username = "${vars.user.name}";
  home.homeDirectory = "/home/${vars.user.name}";

  home.stateVersion = "24.11";

  home.shellAliases = {
    btw = "${pkgs.fastfetch}/bin/fastfetch";
    igrep = "grep -i";
    hms = "home-manager switch";
    k = "kubectl";
    highlight = "grep --color=always -e \"^\"";
    deploy-conduit = "nixos-rebuild switch --flake ~/nix#conduit --target-host conduit --sudo";
  };

  programs.home-manager.enable = true;
}
