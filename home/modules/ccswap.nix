# ccswap: switch between saved Claude accounts without logging in again.
# https://github.com/errhythm/ccswap
#
# In a chat: `/account` and `/account 2` (kit's mod). In a shell: `ccswap add`
# saves the login in use, `ccswap list` shows usage.
#
# It handles logins, so it is pinned to a commit that was read first
# (2026-12-25). Read what changed before bumping it: the login code is
# src/ccswap/{switcher,oauth,credentials,fsutil}.py. Its own Claude Code mod
# stays off: it can stop ccswap halfway through renewing a login, which signs
# that account out. Same reason never to interrupt it by hand.
#
# Log in to each account on each machine. A login copied between machines
# (`ccswap export`) stops working on one when the other renews it.
{
  lib,
  pkgs,
  ...
}:
let
  ccswap = pkgs.python3Packages.buildPythonApplication {
    pname = "ccswap";
    version = "1.13.0";
    pyproject = true;
    src = pkgs.fetchFromGitHub {
      owner = "errhythm";
      repo = "ccswap";
      rev = "cac44683900fe7f8735245ce9136cebb877ad560";
      hash = "sha256-4w1DL/Q5aBTSRuq/CYWPBVt+Xxsgr0Z+17nXnYZ2dwA=";
    };
    build-system = [ pkgs.python3Packages.hatchling ];
    dependencies = with pkgs.python3Packages; [
      textual
      truststore
    ];
    doCheck = false; # the suite drives real-looking keychains and terminals
    pythonImportsCheck = [ "ccswap" ];
    makeWrapperArgs = [
      "--set"
      "DO_NOT_TRACK"
      "1"
    ];
    meta.mainProgram = "ccswap";
  };

  # Everything it would do unasked. Auto-switching is off by default.
  settings = pkgs.writeText "ccswap-settings.json" (
    builtins.toJSON {
      telemetry.enabled = false;
      updates.check = false;
      ui.starPrompt = false;
      history.enabled = false;
    }
  );
in
{
  home.packages = [ ccswap ];

  # ccswap writes this file too (`ccswap config set`), so merge, as agents.nix
  # does with Claude's settings.
  home.activation.ccswapSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ccswap_dir=${
      if pkgs.stdenv.hostPlatform.isDarwin then
        ''"$HOME/.claude-swap-backup"''
      else
        ''"''${XDG_DATA_HOME:-$HOME/.local/share}/claude-swap"''
    }
    run mkdir -p -m 700 "$ccswap_dir"
    [ -s "$ccswap_dir/settings.json" ] || run sh -c 'umask 077; echo "{}" > "$1"' _ "$ccswap_dir/settings.json"
    run sh -c 'umask 077; ${pkgs.jq}/bin/jq -s ".[0] * .[1]" "$1" ${settings} > "$1.tmp" && mv "$1.tmp" "$1"' _ "$ccswap_dir/settings.json"
  '';
}
