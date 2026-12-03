# Same slim headless profile as conduit. It stays in hosts/conduit/home.nix:
# moving it changes conduit's system path, and conduit must not change.
{ ... }:

{
  imports = [
    ../conduit/home.nix
    ../../home/modules/tmux.nix
  ];
}
