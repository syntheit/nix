{
  pkgs ? import <nixpkgs> { },
}:
pkgs.callPackage ./hyprland-dynamic-borders.nix { }
