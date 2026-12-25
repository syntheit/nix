{
  pkgs,
  lib,
  vars,
  config,
  hostName,
  ...
}:

let

  # Rebuilds restart yabai whenever its config changes, and a fresh yabai
  # re-tiles every window in its own order. `save` records each tiled
  # window's centre before activation; `restore` swaps windows back into
  # those spots once the new yabai is up.
  yabaiLayout = pkgs.writeShellScript "yabai-layout" ''
    f=/tmp/yabai-layout.json
    y=/run/current-system/sw/bin/yabai
    jq=${pkgs.jq}/bin/jq
    case "$1" in
      save)
        $y -m query --windows 2>/dev/null | $jq -c '[.[] | select((."is-floating"|not) and ."has-ax-reference") | {id, space, x: (.frame.x + .frame.w/2), y: (.frame.y + .frame.h/2)}]' > "$f.tmp" \
          && mv "$f.tmp" "$f" ;;
      restore)
        [ -f "$f" ] || exit 0
        for _ in $(seq 1 20); do $y -m query --spaces >/dev/null 2>&1 && break; sleep 0.5; done
        sleep 2
        $jq -c '.[]' "$f" | while read -r w; do
          id=$($jq -r .id <<<"$w"); space=$($jq -r .space <<<"$w")
          target=$($y -m query --windows --space "$space" 2>/dev/null | $jq -r --argjson w "$w" \
            'map(select(.id != $w.id and (."is-floating"|not) and .frame.x <= $w.x and $w.x < .frame.x + .frame.w and .frame.y <= $w.y and $w.y < .frame.y + .frame.h)) | .[0].id // empty')
          [ -n "$target" ] && $y -m window "$id" --swap "$target" 2>/dev/null
        done
        rm -f "$f" ;;
    esac
  '';

  # Keeps a Zen window in its tile across fullscreen (see yabai extraConfig).
  zenTile = pkgs.writeShellScript "yabai-zen-tile" ''
    dir=/tmp/yabai-zen; mkdir -p "$dir"; id=$YABAI_WINDOW_ID
    q() { /run/current-system/sw/bin/yabai -m query "$@"; }
    jq=${pkgs.jq}/bin/jq
    case "$1" in
      save)
        q --windows --window "$id" | $jq -r 'select(."is-floating"|not) | "\(.space) \(.frame.x + .frame.w/2) \(.frame.y + .frame.h/2)"' > "$dir/$id.tmp" \
          && [ -s "$dir/$id.tmp" ] && mv "$dir/$id.tmp" "$dir/$id" ;;
      destroyed)
        [ -f "$dir/$id" ] && mv "$dir/$id" "$dir/pending" ;;
      created)
        p="$dir/pending"
        [ -f "$p" ] && [ $(( $(/bin/date +%s) - $(/usr/bin/stat -f %m "$p") )) -le 3 ] || exit 0
        read -r space x y < "$p"; rm -f "$p"
        target=$(q --windows --space "$space" | $jq -r --argjson id "$id" --argjson x "$x" --argjson y "$y" \
          'map(select(.id != $id and (."is-floating"|not) and .frame.x <= $x and $x < .frame.x + .frame.w and .frame.y <= $y and $y < .frame.y + .frame.h)) | .[0].id // empty')
        [ -n "$target" ] && /run/current-system/sw/bin/yabai -m window "$id" --swap "$target" ;;
    esac
  '';
  daemons = import ./disabled-daemons.nix;

  # Generates a bash for-loop that bootouts + disables every listed launchd
  # job. `scope` is the launchctl domain prefix (e.g. "system" for daemons,
  # "gui/$GUI_UID" for user agents — note the embedded $-var is bash's, not
  # Nix's). The whole target is wrapped in one bash word "${scope}/$entry"
  # so shellcheck stays quiet about word-splitting on $GUI_UID.
  mkDisableLoop = scope: items: ''
    for entry in ${lib.concatStringsSep " " items}; do
      launchctl bootout "${scope}/$entry" 2>/dev/null || true
      launchctl disable "${scope}/$entry" 2>/dev/null || true
    done
  '';

  # Per-host Tailscale IP for the SSH listener. SSH listens only on the
  # Tailscale interface; openFirewall stays off on every other path. Each
  # host's address is the value Tailscale assigned when it joined the
  # tailnet — grab via `tailscale ip -4` after `tailscale up`.
  tailscaleIp =
    {
      swift = "100.78.114.100";
      mini = "100.75.241.25";
    }
    .${hostName};
in
{
  imports = [
    ./firewall.nix
    ./telmo-helper.nix
    ./nextdns.nix
    ./tcc.nix
  ];

  config = {
    nixpkgs.config.allowUnfree = true;

    system.primaryUser = vars.user.name;

    # Shared user secrets, same mechanism as the NixOS hosts: sops-nix's darwin
    # module installs them to /run/secrets (a symlink to private/var/run) from
    # a launchd daemon, decrypting with the host's ssh key — both Macs' age keys
    # are already on secrets/shared.yaml in .sops.yaml. Without this, opencode
    # falls back to `opencode auth login` and an auth.json outside Nix.
    sops = {
      defaultSopsFile = ../../secrets/shared.yaml;
      secrets.openrouter_key.owner = vars.user.name;
    };

    # Nix daemon managed by Determinate Systems installer
    nix.enable = false;

    # ── Private GitHub flake inputs ─────────────────────────────────
    # The Determinate nix-daemon fetches git+ssh inputs as root, so it
    # reads /var/root/.ssh/{config,known_hosts,mainkey} — not your user
    # ~/.ssh. The activation script below writes config + known_hosts
    # declaratively. The key itself must be symlinked once per machine
    # (chicken-and-egg: needed for the first build that writes config):
    #
    #   sudo mkdir -p /var/root/.ssh
    #   sudo ln -sf /Users/daniel/.ssh/mainkey /var/root/.ssh/mainkey
    #
    # mainkey (the github account key) has access to NR-Product/deus and malli-nix.
    # Switched away from PAT+netrc because PATs expire silently; SSH
    # deploy keys don't. (See flake.nix:102-110 for the rationale.)

    # Determinate's /etc/nix/nix.conf has `!include nix.custom.conf`.
    # We use this to fast-fail flaky downloads from Determinate's own
    # cache (HTTP/2 framing errors) so nix falls through to
    # cache.nixos.org instead of retrying for minutes.
    environment.etc."nix/nix.custom.conf".text = ''
      connect-timeout = 5
      download-attempts = 2
      narinfo-cache-negative-ttl = 3600
    '';

    # Root SSH for daemon flake fetches. /var/root/.ssh isn't an /etc
    # path so environment.etc doesn't apply — keep the activation
    # script. mainkey itself must be symlinked once per machine:
    #   sudo mkdir -p /var/root/.ssh
    #   sudo ln -sf /Users/daniel/.ssh/mainkey /var/root/.ssh/mainkey
    system.activationScripts.preActivation.text = ''
      # Record the tiling layout before a possible yabai restart (restored
      # at the end of postActivation).
      launchctl asuser "$(id -u -- ${vars.user.name})" /usr/bin/sudo -u ${vars.user.name} ${yabaiLayout} save || true

      install -d -m 0700 /var/root/.ssh
      cat > /var/root/.ssh/config <<'SSHCFG'
      Host github-deus
        User git
        HostName github.com
        IdentityFile /var/root/.ssh/mainkey
        IdentitiesOnly yes
      SSHCFG
      chmod 0600 /var/root/.ssh/config

      # Pre-populate github.com host key so the daemon never blocks on
      # an interactive "are you sure" prompt during a flake fetch.
      if ! grep -q '^github.com ' /var/root/.ssh/known_hosts 2>/dev/null; then
        ssh-keyscan -t ed25519,rsa github.com 2>/dev/null \
          >> /var/root/.ssh/known_hosts || true
        chmod 0644 /var/root/.ssh/known_hosts
      fi

      # Raise per-process file descriptor limit for the CURRENT boot.
      # macOS defaults to 256, which Nix evaluation blows through the
      # moment it has to fetch an input or rebuild the lazy-trees libgit2
      # tarball-cache (both open many fds at once) → "Too many open files"
      # → the eval thread pool tears down → "cannot enqueue a work item
      # while the thread pool is shutting down". 65536 stays under the
      # kern.maxfilesperproc ceiling (92160). This only bumps the live
      # launchd default; the LaunchDaemon below makes it survive reboots.
      launchctl limit maxfiles 65536 65536 2>/dev/null || true
    '';

    # `launchctl limit maxfiles` does NOT persist across reboots — every
    # boot resets the systemwide default back to 256, so a rebuild that
    # happens to refetch an input exhausts fds until the next activation
    # (chicken-and-egg: the rebuild that raises the limit is the one that
    # fails). This RunAtLoad daemon re-applies the limit at every boot so
    # the terminal → shell → sudo → nix chain inherits 65536 from the
    # start. Labelled limit.maxfiles per the well-known macOS convention.
    launchd.daemons.limit-maxfiles = {
      serviceConfig = {
        Label = "limit.maxfiles";
        ProgramArguments = [
          "launchctl"
          "limit"
          "maxfiles"
          "65536"
          "65536"
        ];
        RunAtLoad = true;
        ServiceIPC = false;
      };
    };

    # Daily GC of generations older than 7 days, like the NixOS hosts
    # (modules/disk-hygiene.nix). nix-darwin's nix.gc needs nix.enable, which
    # Determinate owns; Determinate's own GC only frees dead paths when the disk
    # runs low and never deletes generations, so the store only grew (58
    # generations on swift, 28 on mini, 2026-11-02). A run missed while asleep
    # happens at wake.
    launchd.daemons.nix-gc = {
      serviceConfig = {
        Label = "org.nixos.nix-gc";
        ProgramArguments = [
          "/nix/var/nix/profiles/default/bin/nix-collect-garbage"
          "--delete-older-than"
          "7d"
        ];
        StartCalendarInterval = [
          {
            Hour = 3;
            Minute = 30;
          }
        ];
        ProcessType = "Background";
        LowPriorityIO = true;
        StandardOutPath = "/var/log/nix-gc.log";
        StandardErrorPath = "/var/log/nix-gc.log";
      };
    };

    # Keep the machine reachable for as long as someone is connected, on battery
    # too. `pmset ttyskeepawake` is not enough: it only counts sessions that own
    # a tty (so `ssh host <cmd>`, which shows up as "sshd-session: user@notty",
    # never counts), and a tty stops counting once it has been idle longer than
    # the sleep timer — which is 1 minute on swift's battery. mosh is invisible
    # to it either way: `s`/`m`/`v` (home/shell.nix) reach swift over mosh, whose
    # ssh connection exits the moment mosh-server takes over. So watch for both
    # kinds of session directly and hold an idle-sleep assertion while any lives.
    # An abandoned mosh-server would hold it forever, hence the client-side
    # MOSH_SERVER_NETWORK_TMOUT in home/shell.nix.
    # `caffeinate -i` blocks system sleep only: the display still sleeps and
    # locks on schedule, and closing the lid still sleeps the machine.
    launchd.daemons.ssh-keepawake = {
      serviceConfig = {
        Label = "ssh.keepawake";
        ProgramArguments = [
          "/bin/sh"
          "-c"
          ''
            # One long-lived caffeinate, started when a session appears and
            # killed when the last one goes. Re-running `caffeinate -t 60` in a
            # loop instead leaves a sub-second gap between assertions every
            # minute, and powerd sleeps an already-idle machine the moment the
            # assertion drops — swift slept at 19:33 on 2026-09-22 with a live
            # mosh session for exactly that reason.
            pid=""
            cleanup() { [ -n "$pid" ] && kill "$pid" 2>/dev/null; exit 0; }
            trap cleanup TERM INT EXIT
            while :; do
              if /usr/bin/pgrep -f 'sshd(-session)?: .*@|mosh-server' >/dev/null 2>&1; then
                if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
                  /usr/bin/caffeinate -i &
                  pid=$!
                fi
              elif [ -n "$pid" ]; then
                kill "$pid" 2>/dev/null
                pid=""
              fi
              sleep 20
            done
          ''
        ];
        RunAtLoad = true;
        KeepAlive = true;
      };
    };

    system.defaults = {
      dock = {
        autohide = true;
        autohide-delay = 1000.0; # Effectively hide the dock permanently
        autohide-time-modifier = 0.0;
        static-only = true;
        show-recents = false;
        minimize-to-application = true;
        mineffect = "scale";
      };

      finder = {
        AppleShowAllFiles = true;
        AppleShowAllExtensions = true;
        FXEnableExtensionChangeWarning = false;
        FXPreferredViewStyle = "Nlsv"; # List view
        ShowPathbar = true;
        ShowStatusBar = true;
      };

      NSGlobalDomain = {
        KeyRepeat = 2;
        InitialKeyRepeat = 10;
        ApplePressAndHoldEnabled = false;
        AppleInterfaceStyle = "Dark";
        AppleShowAllFiles = true;
        AppleShowAllExtensions = true;
        "com.apple.swipescrolldirection" = true;
      };

      loginwindow = {
        LoginwindowText = "Caspian/Ionian/Aegean";
        GuestEnabled = false;
      };

      trackpad = {
        Clicking = true;
        TrackpadRightClick = true;
        TrackpadThreeFingerDrag = false;
      };

      WindowManager = {
        EnableStandardClickToShowDesktop = false;
      };

      # Privacy & telemetry defaults
      CustomUserPreferences = {
        # Disable Mission Control vertical 3/4-finger swipe (overview app claims it).
        # Re-enable native horizontal 3/4-finger swipe-between-spaces.
        "com.apple.AppleMultitouchTrackpad" = {
          TrackpadThreeFingerVertSwipeGesture = 0;
          TrackpadThreeFingerHorizSwipeGesture = 2;
          TrackpadFourFingerHorizSwipeGesture = 2;
        };
        "com.apple.driver.AppleBluetoothMultitouch.trackpad" = {
          TrackpadThreeFingerVertSwipeGesture = 0;
          TrackpadThreeFingerHorizSwipeGesture = 2;
          TrackpadFourFingerHorizSwipeGesture = 2;
        };
        # Disable personalized ads
        "com.apple.AdLib" = {
          allowApplePersonalizedAdvertising = false;
          allowIdentifierForAdvertising = false;
        };
        # Disable Siri
        "com.apple.assistant.support" = {
          "Assistant Enabled" = false;
        };
        "com.apple.Siri" = {
          StatusMenuVisible = false;
          UserHasDeclinedEnable = true;
          VoiceTriggerUserEnabled = false;
        };
        # Crash reporter — don't send to Apple
        "com.apple.CrashReporter" = {
          DialogType = "none";
        };
        # Disable Safari search suggestions (sends queries to Apple)
        "com.apple.Safari" = {
          UniversalSearchEnabled = false;
          SuppressSearchSuggestions = true;
          SendDoNotTrackHTTPHeader = true;
        };
        # Disable Siri/Spotlight suggestions
        "com.apple.lookup.shared" = {
          LookupSuggestionsDisabled = true;
        };
        # Disable Game Center
        "com.apple.gamed" = {
          Disabled = true;
        };
      };

      # Keep Apple Intelligence models from re-downloading: point their asset
      # types at a dead local URL (same trick as github:omlahore/RemoveMacAI,
      # which forces it via a profile; here it's a plain system default).
      CustomSystemPreferences."com.apple.MobileAsset" = lib.genAttrs (map
        (t: "DownloadServerBaseURLOverride-com.apple.MobileAsset.UAF.${t}")
        [
          "FM.GenerativeModels"
          "FM.Visual"
          "FM.CodeLM"
          "Photos.SpatialPhotosRelive"
          "Photos.MagicCleanup"
        ]
      ) (_: "https://127.0.0.1:9/blocked/");
    };

    # Firewall: block incoming, stealth mode (don't respond to probes)
    networking.applicationFirewall.enable = true;
    networking.applicationFirewall.enableStealthMode = true;
    # Unsigned store binaries that listen; see modules/darwin/firewall.nix.
    matv.darwin.firewallAllowedApps = [ "${pkgs.mosh}/bin/mosh-server" ];

    # Apple's Remote Login (stock sshd_config: password + keyboard-interactive on
    # every interface) stays off; sshd-tailscale below is the only SSH server.
    services.openssh.enable = false;

    # SSH — Tailscale-only, key-only. AcceptEnv matches Apple's stock sshd so
    # the client's UTF-8 locale reaches the shell (else LC_CTYPE=C).
    environment.etc."ssh/sshd_tailscale_config".text = ''
      Port 22
      ListenAddress ${tailscaleIp}
      AuthorizedKeysCommand /bin/cat /etc/ssh/nix_authorized_keys.d/%u
      AuthorizedKeysCommandUser _sshd
      # Drop sessions whose client vanished (lid closed, network change)
      # after ~3 min. TCP keepalive alone takes 2+ h on macOS, and a dead
      # session keeps ssh.keepawake holding the machine awake.
      ClientAliveInterval 60
      ClientAliveCountMax 3
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      UsePAM no
      Subsystem sftp /usr/libexec/sftp-server
      AcceptEnv LANG LC_*
    '';

    launchd.daemons.sshd-tailscale = {
      serviceConfig = {
        Label = "org.nixos.sshd-tailscale";
        ProgramArguments = [
          "/usr/sbin/sshd"
          "-D"
          "-f"
          "/etc/ssh/sshd_tailscale_config"
        ];
        RunAtLoad = true;
        KeepAlive = true;
      };
    };

    # Generic names for mDNS/Bonjour — hides real hostname from local network
    networking.computerName = "Mac";
    networking.localHostName = "Mac";

    system.keyboard = {
      enableKeyMapping = true;
      remapCapsLockToControl = false;
      remapCapsLockToEscape = false;
    };

    services.yabai = {
      enable = true;
      package = pkgs.yabai;
      config = {
        layout = "bsp";
        # external_bar reserves 38px at the top of every display for sketchybar
        # (matches sketchybar's `--bar height=38` in home/modules/sketchybar.nix).
        # Without this, managed windows extend underneath the sticky bar and
        # the bar visually overlays their top edge.
        external_bar = "all:38:0";
        window_gap = 0;
        top_padding = 1;
        bottom_padding = 0;
        left_padding = 0;
        right_padding = 0;
        window_shadow = "off";
        mouse_modifier = "fn";
        mouse_action1 = "move";
        mouse_action2 = "resize";
        mouse_drop_action = "swap";
        # mouse_follows_focus stays off: with it (and the old autoraise) on,
        # fn+N to an empty space bounced back to the current one. autofocus
        # focuses the window under the cursor without raising it, as Hyprland.
        mouse_follows_focus = "off";
        focus_follows_mouse = "autofocus";
        active_window_opacity = "1.0";
        normal_window_opacity = "1.0";
      };
      extraConfig = ''
        # Load scripting addition (requires sudoers entry below)
        # Full path: yabai's own PATH puts its store path first, and only
        # /run/current-system/sw/bin/yabai is NOPASSWD in sudoers.d/yabai, so
        # a bare `sudo yabai` asked for a password on every rebuild.
        sudo /run/current-system/sw/bin/yabai --load-sa
        yabai -m signal --add event=dock_did_restart action="sudo /run/current-system/sw/bin/yabai --load-sa"

        # Notify overview daemon on space change (for composite cache)
        yabai -m signal --add event=space_changed action="pkill -SIGUSR2 -x overview"

        # Window rules
        yabai -m rule --add app="^System Preferences$" manage=off
        yabai -m rule --add app="^System Settings$" manage=off
        yabai -m rule --add app="^Calculator$" manage=off
        yabai -m rule --add app="^Archive Utility$" manage=off
        yabai -m rule --add app="^Finder$" title="(Copy|Move|Delete|Connect)" manage=off
        yabai -m rule --add title="^vestal$" manage=off

        # Spotify → scratchpad (floating overlay)
        yabai -m rule --add app="^Spotify$" scratchpad=spotify

        # Zen replaces its window on entering and leaving (non-native)
        # fullscreen, and yabai inserts the new one as second_child, so Zen
        # hopped sides. Remember each Zen window's tile; when one is destroyed
        # and another appears within 3s, swap it back into that tile.
        yabai -m signal --add app="^Zen$" event=window_focused action="${zenTile} save"
        yabai -m signal --add app="^Zen$" event=window_moved action="${zenTile} save"
        yabai -m signal --add app="^Zen$" event=window_resized action="${zenTile} save"
        yabai -m signal --add app="^Zen$" event=window_destroyed action="${zenTile} destroyed"
        yabai -m signal --add app="^Zen$" event=window_created action="${zenTile} created"
      '';
    };

    environment.etc."sudoers.d/yabai".text = ''
      ${vars.user.name} ALL=(root) NOPASSWD: /run/current-system/sw/bin/yabai --load-sa
    '';

    environment.etc."sudoers.d/privacy".text = ''
      ${vars.user.name} ALL=(root) NOPASSWD: /usr/bin/killall VDCAssistant, /usr/bin/killall AppleCameraAssistant
    '';

    # One sudo per rebuild: darwin-rebuild's sudo and the one brew runs for
    # casks (under `sudo -u` from activation, where Touch ID can't prompt)
    # share a single timestamp instead of one per tty/session.
    environment.etc."sudoers.d/timestamp".text = ''
      Defaults:${vars.user.name} timestamp_type=global
    '';

    programs.zsh.enable = true;
    environment.shells = [ pkgs.zsh ];

    users.users.${vars.user.name} = {
      name = vars.user.name;
      home = "/Users/${vars.user.name}";
      shell = pkgs.zsh;
      openssh.authorizedKeys.keys = [
        vars.user.sshLogin
      ];
    };

    system.activationScripts.postActivation.text = ''
            set_default() {
              sudo -u ${vars.user.name} defaults write "$@"
            }

            GUI_UID="$(id -u "${vars.user.name}")"

            # ================================================================
            # UI defaults (not animations — keep those)
            # ================================================================
            set_default NSGlobalDomain _HIHideMenuBar -bool true
            set_default NSGlobalDomain AppleMenuBarVisibleInFullscreen -bool false
            set_default NSGlobalDomain AppleReduceTransparency -bool true

            # Finder: quittable like a normal app. Desktop stays enabled — its hidden
            # window anchors macOS focus on every space and prevents yabai's empty-space
            # bounce-back to space 1 (see commit 93813a6).
            set_default com.apple.finder QuitMenuItem -bool true

            # Don't write .DS_Store on network/USB volumes
            defaults write com.apple.desktopservices DSDontWriteNetworkStores -bool true
            defaults write com.apple.desktopservices DSDontWriteUSBStores -bool true

            # Don't reopen windows on login
            defaults write com.apple.loginwindow TALLogoutSavesState -bool false
            defaults write com.apple.loginwindow LoginwindowLaunchesRelaunchApps -bool false

            # Disable Spotlight shortcut (Cmd+Space) — complex nested dict not supported declaratively
            set_default com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 64 "{enabled = 0; value = { parameters = (32, 49, 1048576); type = 'standard'; }; }"

            killall Dock 2>/dev/null || true
            killall SystemUIServer 2>/dev/null || true
            killall Finder 2>/dev/null || true

            # ================================================================
            # Privacy & Telemetry defaults
            # ================================================================
            set_default com.apple.assistant.support "Siri Data Sharing Opt-In Status" -int 2
            # Opt out of sending Siri/Search query metadata to Apple (2 = declined; CIS "Help Apple Improve Search")
            set_default com.apple.assistant.support "Search Queries Data Sharing Status" -int 2
            defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist" AutoSubmit -bool false 2>/dev/null || true
            defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist" ThirdPartyDataSubmit -bool false 2>/dev/null || true
            defaults write /Library/Preferences/SystemConfiguration/com.apple.captive.control Active -bool false

            # Disable software update auto-downloads
            defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
            defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
            defaults write /Library/Preferences/com.apple.SoftwareUpdate ConfigDataInstall -int 0
            defaults write /Library/Preferences/com.apple.SoftwareUpdate CriticalUpdateInstall -int 0
            defaults write /Library/Preferences/com.apple.SoftwareUpdate ScheduleFrequency -int 0
            defaults write com.apple.commerce AutoUpdate -bool false

            /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u

            # ================================================================
            # Power management: no powernap, no hibernation. sms/lessbright are
            # battery-specific — no-op on the mac mini, harmless to keep.
            # ================================================================
            pmset -a powernap 0
            pmset -a hibernatemode 0
            pmset -a sms 0
            pmset -a lessbright 0
            rm -f /var/vm/sleepimage 2>/dev/null || true

            # An active tty — which an ssh login is — blocks idle sleep. This is the
            # macOS default; set it explicitly so a machine that once had it turned
            # off doesn't silently drop ssh sessions. On the MacBook it only covers
            # idle sleep: closing the lid still sleeps.
            pmset -a ttyskeepawake 1 || true
      ${lib.optionalString (hostName == "mini") ''
        # The mini is always-on infrastructure (aarch64 builder, ssh target), so
        # it never system-sleeps. Its display never sleeps either: Sunshine
        # (hosts/mini/remote-desktop.nix) gets no frames from a sleeping display
        # and hangs at startup until it wakes. Screen lock is untouched.
        pmset -a sleep 0 || true
        pmset -a displaysleep 0 || true
        pmset -a disksleep 0 || true
        pmset -a womp 1 || true
      ''}

            # TCC grants: modules/darwin/tcc.nix (start of postActivation).

            # Bounce yabai/skhd only when their launchd plist actually changed.
            # Yabai keeps no on-disk bsp state, so each restart rebuilds the tree
            # from macOS's AX window enumeration — which doesn't preserve prior
            # geometry and reliably swaps two-window splits. Hashing the plist
            # catches both nixpkgs binary-path bumps and yabai/skhd config edits;
            # in the common no-op rebuild case, the running daemon is left alone.
            mkdir -p /var/db/nix-darwin
            RESTART_SVCS=()
            for svc in yabai skhd; do
              PLIST="/Users/${vars.user.name}/Library/LaunchAgents/org.nixos.$svc.plist"
              HASH_FILE="/var/db/nix-darwin/$svc.plist.sha"
              NEW_HASH=$(shasum "$PLIST" 2>/dev/null | awk '{print $1}')
              OLD_HASH=$(cat "$HASH_FILE" 2>/dev/null || true)
              if [ "$NEW_HASH" != "$OLD_HASH" ]; then
                RESTART_SVCS+=("$svc")
                echo "$NEW_HASH" > "$HASH_FILE"
              fi
            done

            if [ ''${#RESTART_SVCS[@]} -gt 0 ]; then
              for svc in "''${RESTART_SVCS[@]}"; do
                launchctl bootout "gui/$GUI_UID/org.nixos.$svc" 2>/dev/null || true
              done
              sleep 1
              for svc in "''${RESTART_SVCS[@]}"; do
                launchctl bootstrap "gui/$GUI_UID" "/Users/${vars.user.name}/Library/LaunchAgents/org.nixos.$svc.plist" 2>/dev/null || true
              done
            fi

            # Re-prime yabai without restarting it. The earlier Dock killall
            # unloads the scripting addition, so window_shadow=off etc. stop
            # applying; --load-sa re-injects it into the new Dock. rule --apply
            # re-evaluates rules against existing windows so Spotify reattaches
            # to its scratchpad without being relaunched.
            #
            # Two-step dance because:
            # - launchctl asuser puts us in daniel's Aqua session bootstrap
            #   (where Dock's mach port and /tmp/yabai_daniel.socket live), but
            #   leaves the process as root.
            # - sudo -u daniel drops to daniel's UID so the yabai socket is
            #   reachable and the inner sudo matches daniel's NOPASSWD entry
            #   from environment.etc."sudoers.d/yabai".
            if pgrep -qx yabai; then
              for _ in 1 2 3 4 5 6 7 8 9 10; do
                pgrep -qx Dock && break
                sleep 1
              done
              sleep 1
              launchctl asuser "$GUI_UID" /usr/bin/sudo -u ${vars.user.name} /usr/bin/sudo -n /run/current-system/sw/bin/yabai --load-sa \
                || echo "[activation] yabai --load-sa failed (exit $?)"
              # Re-assert window_shadow. nix-darwin emits the config block BEFORE
              # extraConfig, so at yabai startup `window_shadow <val>` runs while
              # the SA isn't loaded yet and silently no-ops on existing windows.
              # Setting it again after --load-sa forces yabai to sweep every
              # managed window. Value is read from services.yabai.config so this
              # stays in sync if you ever flip it.
              launchctl asuser "$GUI_UID" /usr/bin/sudo -u ${vars.user.name} /run/current-system/sw/bin/yabai -m config window_shadow ${config.services.yabai.config.window_shadow} \
                || echo "[activation] yabai window_shadow refresh failed (exit $?)"
              launchctl asuser "$GUI_UID" /usr/bin/sudo -u ${vars.user.name} /run/current-system/sw/bin/yabai -m rule --apply \
                || echo "[activation] yabai rule --apply failed (exit $?)"
              launchctl asuser "$GUI_UID" /usr/bin/sudo -u ${vars.user.name} ${yabaiLayout} restore \
                || echo "[activation] yabai layout restore failed (exit $?)"
            fi

            # ================================================================
            # Re-enable daemons that were previously disabled but are required.
            # launchctl's disable override persists across reboots even after the
            # daemon is removed from the bootout loop below — so we explicitly
            # enable them here to undo any historical disable.
            #   - mediaremoted: routes media keys (F7/F8/F9) to Now Playing apps
            #   - rapportd: provides com.apple.CompanionLink XPC, which mediaremoted
            #     needs for event registration; without it mediaremoted's XPC server
            #     enters a degraded state where every client gets Code=1 errors
            #   - softwareupdated / mobile.softwareupdated: backs the Software Update
            #     settings pane. Without it, "Check Now" hangs and the extension
            #     process crashes ("failed to check with helper application").
            #   - adid: CoreADI's anisette provider (not an ad ID). Without it akd
            #     fails every Apple ID sign-in (AKAnisetteError -8025): App Store,
            #     Xcode accounts and signing.
            #   - commerce, appstoreagent, amsaccountsd, amsondevicestoraged,
            #     storekitagent: the App Store's own agents. With them off it shows
            #     a blank window ("Could not create top level dependencies": the
            #     com.apple.commerce and com.apple.xpc.amsaccountsd lookups fail).
            # ================================================================
            for daemon in com.apple.mediaremoted com.apple.rapportd com.apple.softwareupdated com.apple.mobile.softwareupdated com.apple.adid; do
              sudo launchctl enable system/"$daemon" 2>/dev/null || true
              sudo launchctl bootstrap system "/System/Library/LaunchDaemons/$daemon.plist" 2>/dev/null || true
            done
            # User agents paired with softwareupdated (update prompts/badges), then
            # the App Store's.
            for agent in com.apple.SoftwareUpdateNotificationManager com.apple.softwareupdate_notify_agent \
              com.apple.commerce com.apple.appstoreagent com.apple.amsaccountsd com.apple.amsondevicestoraged com.apple.storekitagent; do
              launchctl enable "gui/$GUI_UID/$agent" 2>/dev/null || true
              launchctl bootstrap "gui/$GUI_UID" "/System/Library/LaunchAgents/$agent.plist" 2>/dev/null || true
            done
            # Kickstart rcd to flush stale Code=1 connection state to mediaremoted
            launchctl kickstart -k "gui/$GUI_UID/com.apple.rcd" 2>/dev/null || true

            # ================================================================
            # SYSTEM DAEMONS TO DISABLE
            # ================================================================
            ${mkDisableLoop "system" daemons.systemDaemons}

            # ================================================================
            # USER AGENTS TO DISABLE
            # ================================================================
            ${mkDisableLoop "gui/$GUI_UID" daemons.userAgents}

            # ================================================================
            # Disable Adobe background services
            # ================================================================
            for f in /Library/LaunchAgents/com.adobe.*.plist; do
              sudo launchctl unload -w "$f" 2>/dev/null || true
            done
            for f in /Library/LaunchDaemons/com.adobe.*.plist; do
              sudo launchctl unload -w "$f" 2>/dev/null || true
            done
            for f in /Users/${vars.user.name}/Library/LaunchAgents/com.adobe.*.plist; do
              launchctl unload -w "$f" 2>/dev/null || true
            done
            killall "ACCFinderSync" "Core Sync" "Creative Cloud" "Adobe Desktop Service" "CCXProcess" 2>/dev/null || true
            # Disable Adobe Finder Sync extension (Finder re-spawns it after killall)
            pluginkit -e ignore -i com.adobe.accmac.ACCFinderSync 2>/dev/null || true

            # ================================================================
            # Disable Spotlight indexing
            # ================================================================
            mdutil -a -i off 2>/dev/null || true
            ${mkDisableLoop "system" daemons.spotlightDaemons}
            ${mkDisableLoop "gui/$GUI_UID" daemons.spotlightAgents}

            # Lock Siri vocabulary folder
            rm -rf /Users/${vars.user.name}/Library/Assistant/SiriVocabulary 2>/dev/null || true
            mkdir -p /Users/${vars.user.name}/Library/Assistant/SiriVocabulary
            chflags uchg /Users/${vars.user.name}/Library/Assistant/SiriVocabulary

            # Kill Shortcuts
            rm -rf /Users/${vars.user.name}/Library/Shortcuts/ 2>/dev/null || true
            killall BackgroundShortcutRunner ShortcutsViewService ShortcutsMacHelper 2>/dev/null || true
    '';

    launchd.user.agents.notunes = {
      serviceConfig = {
        ProgramArguments = [ "/Applications/noTunes.app/Contents/MacOS/noTunes" ];
        KeepAlive = true;
        RunAtLoad = true;
      };
    };

    fonts.packages = with pkgs; [
      nerd-fonts.jetbrains-mono
      inter
      dm-sans
    ];

    environment.systemPackages = with pkgs; [
      vim
      git
      yabai
      skhd
      sketchybar
      jq
      nixfmt
      sqlite
    ];

    system.stateVersion = 5;
  };
}
