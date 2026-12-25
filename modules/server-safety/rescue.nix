{
  config,
  lib,
  pkgs,
  ...
}:

# Dead man's switch (arm-watchdog / disarm-watchdog) + rescue sshd on :64830.
let
  cfg = config.services.serverSafety;

  # Runs from a systemd-run unit, not one of the config's own: a switch stops
  # and restarts units it finds changed, so a rollback inside a normal service
  # killed itself halfway after every nixpkgs bump.
  rollback = pkgs.writeShellApplication {
    name = "nixos-rollback";
    runtimeInputs = [
      config.nix.package
      config.systemd.package
      pkgs.coreutils
      pkgs.psmisc
    ];
    # No errexit: a failed step must not skip the ones after it.
    bashOptions = [
      "nounset"
      "pipefail"
    ];
    text = ''
      target=$1
      profile=/nix/var/nix/profiles/system
      export HOME=/root NIXOS_NO_CHECK=1
      echo "rolling back to $target"

      nix-env -p "$profile" --set "$target" || echo "WARNING: system profile not set"
      # A hung deploy still holds the switch lock; nixos-rebuild runs it in this unit.
      systemctl stop nixos-rebuild-switch-to-configuration.service 2>/dev/null || true

      # Make the target the boot default first, waiting up to 5 minutes for the lock.
      boot_ok=0
      for i in $(seq 30); do
        if "$target/bin/switch-to-configuration" boot; then
          boot_ok=1
          break
        fi
        if [ "$i" = 18 ]; then fuser -k /run/nixos/switch-to-configuration.lock || true; fi
        sleep 10
      done

      rc=0
      "$target/bin/switch-to-configuration" switch || rc=$?
      if [ "$(readlink -f /run/current-system)" = "$target" ]; then
        case $rc in
          0 | 2 | 4) # 2: an activation snippet failed, 4: some unit failed
            rm -f ${gcRoot}
            echo "rolled back (exit $rc)"
            exit 0
            ;;
        esac
      fi

      # Reboot only if that is sure to start the target.
      if [ "$boot_ok" = 1 ] && [ "$(readlink -f "$profile")" = "$target" ]; then
        echo "live switch incomplete (exit $rc), the target is the boot default: rebooting"
        systemctl reboot
      else
        echo "rollback FAILED, not rebooting: that could start the new system again"
        exit 1
      fi
    '';
  };
  # Keeps the target from being garbage collected while armed.
  gcRoot = "/nix/var/nix/gcroots/nixos-rollback";

  command =
    name: text:
    pkgs.writeShellApplication {
      inherit name text;
      runtimeInputs = [
        config.systemd.package
        pkgs.coreutils
      ];
    };
in
{
  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      # Dead man's switch: arm before risky rebuilds, disarm after verifying access.
      (command "arm-watchdog" ''
        [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
        minutes=''${1:-10}
        state=$(systemctl show -p ActiveState --value nixos-rollback.service)
        if systemctl is-active -q nixos-rollback.timer || [ "$state" = active ] || [ "$state" = activating ]; then
          echo "Already armed or rolling back; the first target is kept. Disarm first." >&2
          exit 1
        fi
        target=$(readlink -f /run/current-system)
        ln -sfn "$target" ${gcRoot}
        systemd-run --collect --unit=nixos-rollback --on-active="''${minutes}m" \
          --timer-property=AccuracySec=1s --property=Type=oneshot \
          ${lib.getExe rollback} "$target"
        systemctl is-active -q nixos-rollback.timer || { echo "NOT armed" >&2; exit 1; }
        echo "Watchdog armed: back to $target in $minutes minutes."
        echo "Keep the new config with: sudo disarm-watchdog"
        echo "It does not survive a reboot and does not undo database migrations."
      '')
      (command "disarm-watchdog" ''
        [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
        state=$(systemctl show -p ActiveState --value nixos-rollback.service)
        if [ "$state" = active ] || [ "$state" = activating ]; then
          echo "A rollback is running, not stopping it: journalctl -fu nixos-rollback" >&2
          exit 1
        fi
        systemctl stop nixos-rollback.timer 2>/dev/null || true
        rm -f ${gcRoot}
        echo "Watchdog disarmed. Config is permanent."
      '')
    ];

    # Rescue SSH — independent of services.openssh, reachable over Tailscale on port 64830.
    # If main sshd or tunnel breaks, this still works.
    systemd.services.sshd-rescue = {
      description = "Rescue SSH daemon";
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      restartIfChanged = false;
      serviceConfig = {
        ExecStart = "${pkgs.openssh}/bin/sshd -D -f /etc/ssh/sshd_rescue_config";
        Restart = "always";
        RestartSec = "5s";
      };
    };

    environment.etc."ssh/sshd_rescue_config".text = ''
      Port 64830
      PidFile /run/sshd-rescue.pid
      HostKey /etc/ssh/ssh_host_ed25519_key
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
      AllowUsers ${cfg.user}
      StrictModes yes
    ''
    # With memory tiers on: no PAM → no pam_systemd → the login shell stays in
    # this service's cgroup (hostcritical.slice) instead of the user slice,
    # which may be the thing that's out of memory. Without PAM, sshd refuses
    # accounts whose password field is locked ("!"), so the user needs a real
    # password hash (harbor's matv has one).
    + lib.optionalString cfg.memory.enable ''
      UsePAM no
    '';
  };
}
