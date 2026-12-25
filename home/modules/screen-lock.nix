{
  config,
  hostName,
  lib,
  pkgs,
  ...
}:

# Lock and monitor sleep on mantle.
#   Super+L        lock and put the monitors to sleep; press again to wake them.
#                  While locked nothing else wakes them: Hyprland's
#                  misc.{key_press,mouse_move}_enables_dpms are off by default.
#   1 hour idle    monitors sleep without locking; any input wakes them.
let
  screenLock = pkgs.writeShellScript "screen-lock" ''
    hyprctl=${config.wayland.windowManager.hyprland.package}/bin/hyprctl
    idle_woke="$XDG_RUNTIME_DIR/screen-lock.idle-woke"
    # Set while this script has the monitors asleep. Hyprland's own dpmsStatus
    # can't tell: a monitor that drops off DisplayPort in its sleep is replaced
    # by a FALLBACK output that reports being on.
    asleep="$XDG_RUNTIME_DIR/screen-lock.asleep"

    # One at a time: a press that lands while another is still running is dropped.
    exec 9>"$XDG_RUNTIME_DIR/screen-lock.lock"
    ${pkgs.util-linux}/bin/flock -n 9 || exit 0

    monitors() {
      case "$1" in
        off) ${pkgs.coreutils}/bin/touch "$asleep" ;;
        on) ${pkgs.coreutils}/bin/rm -f "$asleep" ;;
      esac
      $hyprctl dispatch "hl.dsp.dpms({ action = \"$1\" })" > /dev/null
    }
    locked() { [ "$($hyprctl locked)" = true ]; }

    # Also restarts a crashed hyprlock (misc.allow_session_lock_restore). A
    # password typed blind unlocks too, so the monitors come back on after it.
    start_hyprlock() {
      ${pkgs.procps}/bin/pgrep -u "$UID" -x hyprlock > /dev/null && return
      { ${pkgs.hyprlock}/bin/hyprlock && monitors on; } 9>&- &
    }

    # Never sleeps an unlocked session. `hyprctl locked` turns true when hyprlock
    # asks for the lock, so a new one gets a second to draw first.
    lock() {
      if ! locked; then
        start_hyprlock
        for _ in $(${pkgs.coreutils}/bin/seq 50); do
          locked && break
          ${pkgs.coreutils}/bin/sleep 0.1
        done
        ${pkgs.coreutils}/bin/sleep 1
      fi
      locked && monitors off
    }

    case "$1" in
      lock) lock ;;
      toggle)
        # Super already woke idle monitors a moment ago: don't lock on the L.
        if [ -n "$(${pkgs.findutils}/bin/find "$idle_woke" -newermt '-2 seconds' 2> /dev/null)" ]; then
          ${pkgs.coreutils}/bin/rm -f "$idle_woke"
        elif [ -e "$asleep" ]; then
          monitors on
          if locked; then start_hyprlock; fi
        else
          lock
        fi
        ;;
      idle) monitors off ;;
      resume)
        if ! locked; then
          monitors on
          ${pkgs.coreutils}/bin/touch "$idle_woke"
        fi
        ;;
    esac
  '';
in
lib.mkIf (hostName == "mantle") {
  wayland.windowManager.hyprland.settings = {
    config.misc.allow_session_lock_restore = true;
    bind = [
      {
        _args = [
          "SUPER + L"
          (lib.generators.mkLuaInline "hl.dsp.exec_cmd(${lib.generators.toLua { } "${screenLock} toggle"})")
          {
            # Works on the lock screen, and while the Mac mini window has the keyboard.
            locked = true;
            dont_inhibit = true;
          }
        ];
      }
    ];
  };

  # Apps that ask to keep the screen on (video players, games) stop the timer.
  services.hypridle = {
    enable = true;
    settings = {
      # `loginctl lock-session`, which is Lock in telmo's menus.
      general.lock_cmd = "${screenLock} lock";
      listener = [
        {
          timeout = 3600;
          on-timeout = "${screenLock} idle";
          on-resume = "${screenLock} resume";
        }
      ];
    };
  };
  # A hypridle restart (any rebuild that changes it) must not kill the lock screen.
  systemd.user.services.hypridle.Service.KillMode = "process";
}
