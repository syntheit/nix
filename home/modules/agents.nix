# agents — Claude Code setup shared by every host.
#
# Skills, global rules and mods live in syntheit/kit, a private repo that is
# itself a plugin marketplace. Claude Code fetches it over SSH and updates it in
# the background, so changing a skill is commit + push, not a rebuild
# (`kit-sync` does it right away). This module points each host at it and sets
# the settings every host shares.
#
# settings.json is runtime-owned (/model, /config, project trust and plugin
# state are written back to it), so it is merged, not linked: the keys below
# win, everything else is left alone.
{
  lib,
  pkgs,
  ...
}:
let
  kitUrl = "git@github.com:syntheit/kit.git";

  claudeManaged = pkgs.writeText "claude-managed.json" (
    builtins.toJSON {
      extraKnownMarketplaces.syntheit = {
        source = {
          source = "git";
          url = kitUrl;
        };
        autoUpdate = true;
      };
      enabledPlugins = {
        "kit@syntheit" = true;
        # Replaced by kit's design skill. It ran a downloaded binary, not covered
        # by its pin, after every edit in every repo.
        "impeccable@syntheit" = false;
      };
      # No Claude attribution anywhere: no Co-Authored-By trailer in commits,
      # no "Generated with Claude Code" in PRs, no session link.
      attribution = {
        commit = "";
        pr = "";
        sessionUrl = false;
      };
      # Every interactive session shows up on the phone, under its /rename name.
      remoteControlAtStartup = true;
      # Transcripts older than this are deleted, and with them /resume. The
      # default is 30 days.
      cleanupPeriodDays = 365;
    }
  );

  # Update kit on every host now and show what each one runs (`-n`: only show).
  # Hosts that are off or unreachable are reported and skipped; rerun later.
  kitHosts = [
    "mantle"
    "ledger"
    "vista"
    "harbor"
    "swift"
    "mini"
    "raven"
    "fajita"
  ];
  # Note to another Claude session's tmux pane on any host (SendMessage can't
  # see sessions on other hosts without Remote Control). `tmux-msg` for usage.
  tmux-msg = pkgs.writeShellApplication {
    name = "tmux-msg";
    runtimeInputs = with pkgs; [
      tmux
      openssh
      gawk
      gnugrep
      gnused
      coreutils
      util-linux # column
    ];
    text = builtins.readFile ./tmux-msg.sh;
  };

  kit-sync = pkgs.writeShellApplication {
    name = "kit-sync";
    runtimeInputs = with pkgs; [
      coreutils
      git
    ];
    text = ''
      # install is a no-op once installed and update a failure before, so run
      # both. Expands on the target.
      # shellcheck disable=SC2016
      update='set -e
        claude plugin marketplace update syntheit >/dev/null 2>&1 ||
          claude plugin marketplace add ${kitUrl} >/dev/null
        claude plugin install kit@syntheit >/dev/null 2>&1 || true
        claude plugin update kit@syntheit >/dev/null
      '
      # Last line of each host's output: "<claude version> <kit commit>".
      # shellcheck disable=SC2016
      report='set -e
        v=$(claude --version)
        k=$(jq -r ".plugins[\"kit@syntheit\"][0].version // \"none\"" ~/.claude/plugins/installed_plugins.json)
        echo "''${v%% *} $k"'
      if [ "''${1:-}" = -n ]; then
        shift
        run=$report
      else
        run="$update$report"
      fi
      latest=$(git ls-remote ${kitUrl} HEAD | cut -c1-12) || latest=
      hosts=("$@")
      [ ''${#hosts[@]} -gt 0 ] || hosts=(${lib.concatStringsSep " " kitHosts})
      out=$(mktemp -d)
      trap 'rm -rf "$out"' EXIT
      self=$(uname -n)
      self=''${self%%.*}
      for h in "''${hosts[@]}"; do
        if [ "$h" = "$self" ]; then
          ''${SHELL:-sh} -lc "$run" >"$out/$h" 2>&1 && touch "$out/$h.ok" &
        else
          ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" "exec \''${SHELL:-sh} -lc '$run'" \
            >"$out/$h" 2>&1 && touch "$out/$h.ok" &
        fi
      done
      wait
      fail=0
      for h in "''${hosts[@]}"; do
        if [ -e "$out/$h.ok" ]; then
          read -r claude kit < <(tail -n 1 "$out/$h")
          if [ -z "$latest" ]; then
            state="(latest unknown)"
          elif [ "$kit" = "$latest" ]; then
            state=
          else
            state="behind, latest is $latest"
          fi
          printf '✓ %-8s claude %-9s kit %s %s\n' "$h" "$claude" "$kit" "$state"
        else
          fail=1
          echo "✗ $h: $(tail -n 1 "$out/$h")"
        fi
      done
      [ "$run" = "$report" ] ||
        echo "New sessions use the update; in an open session run /reload-plugins."
      exit "$fail"
    '';
  };
in
{
  imports = [ ./ccswap.nix ];

  home.packages = [
    kit-sync
    tmux-msg
  ];

  home.activation.agentsConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    claude_settings="$HOME/.claude/settings.json"
    run mkdir -p "$HOME/.claude"
    [ -s "$claude_settings" ] || run sh -c "echo '{}' > \"$claude_settings\""
    # The i-have-adhd plugin is replaced by the kit's rules.md. The marketplace
    # entry is dropped first: merging would mix the old source's keys into it.
    run sh -c '${pkgs.jq}/bin/jq -s "(.[0] | del(.extraKnownMarketplaces.syntheit)) * .[1]
        | del(.enabledPlugins[\"i-have-adhd@i-have-adhd\"], .extraKnownMarketplaces[\"i-have-adhd\"])" \
      "$1" ${claudeManaged} > "$1.tmp" && mv "$1.tmp" "$1"' _ "$claude_settings"
  '';
}
