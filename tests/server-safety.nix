# The rollback timer (modules/server-safety/rescue.nix), against the ways it can fail.
{ pkgs, lib, ... }:
{
  name = "server-safety";

  nodes.machine =
    { config, ... }:
    {
      imports = [ ../modules/server-safety ];

      services.serverSafety = {
        enable = true;
        user = "admin";
      };
      users.users.admin.isNormalUser = true;
      services.openssh.enable = true; # makes the host key the rescue sshd shares

      boot.loader.systemd-boot.enable = true;
      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
        memorySize = 2048;
      };
      system.switch.enable = true;

      # Stands in for a new deploy: another unit text, a new service, one failure.
      specialisation.bump.configuration = {
        environment.etc."bumped".text = "yes";
        systemd.services.marker = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };
      # Fails on every start, so each switch exits 4. That must not cause a reboot.
      systemd.services.always-fails = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    base = machine.succeed("readlink -f /run/current-system").strip()
    boot_id = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
    machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {base}")

    def bump():
        new = machine.succeed(f"readlink -f {base}/specialisation/bump").strip()
        machine.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {new}")
        machine.execute(f"{new}/bin/switch-to-configuration switch")
        machine.succeed("test -e /etc/bumped", "systemctl is-active marker")
        return new

    def rolled_back():
        machine.wait_until_succeeds("journalctl -u nixos-rollback -o cat | grep -q 'rolled back'", timeout=400)
        assert machine.succeed("readlink -f /run/current-system").strip() == base
        assert machine.succeed("readlink -f /nix/var/nix/profiles/system").strip() == base
        machine.fail("test -e /etc/bumped")
        machine.fail("systemctl is-active marker")
        machine.fail("test -e /nix/var/nix/gcroots/nixos-rollback")
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id").strip() == boot_id, "it rebooted"

    def clear_log():
        machine.succeed("journalctl --rotate", "journalctl --vacuum-time=1s")

    with subtest("needs root"):
        machine.fail("su admin -c arm-watchdog")

    with subtest("rolls back live, with a failing unit, without a reboot"):
        machine.succeed("arm-watchdog 1")
        bump()
        rolled_back()
        default = machine.succeed("bootctl list --json=short 2>/dev/null || true")
        print(default)

    with subtest("disarming keeps the new system"):
        clear_log()
        machine.succeed("arm-watchdog 1")
        new = bump()
        machine.succeed("disarm-watchdog")
        machine.sleep(75)
        assert machine.succeed("readlink -f /run/current-system").strip() == new
        machine.succeed(f"{base}/bin/switch-to-configuration switch || test $? = 4")

    with subtest("a second arm keeps the first target"):
        clear_log()
        machine.succeed("arm-watchdog 1")
        bump()
        machine.fail("arm-watchdog 1")
        assert machine.succeed("readlink -f /nix/var/nix/gcroots/nixos-rollback").strip() == base
        rolled_back()

    with subtest("waits for a deploy that holds the switch lock"):
        clear_log()
        machine.succeed("arm-watchdog 1")
        bump()
        machine.succeed("systemd-run --unit=holder ${lib.getExe' pkgs.util-linux "flock"} /run/nixos/switch-to-configuration.lock ${pkgs.coreutils}/bin/sleep 95")
        machine.sleep(2)
        machine.succeed("systemctl is-active holder")
        machine.fail("${lib.getExe' pkgs.util-linux "flock"} -n /run/nixos/switch-to-configuration.lock true")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value nixos-rollback.service | grep -q activating", timeout=120)
        machine.fail("disarm-watchdog")
        rolled_back()
        machine.succeed("journalctl -u nixos-rollback -o cat | grep -qi 'lock'")

    with subtest("does not reboot into the new system when the rollback cannot work"):
        clear_log()
        new = bump()
        # A target whose switch always fails, and which never becomes the profile.
        machine.succeed(
            "mkdir -p /tmp/broken/bin",
            "printf '#!/bin/sh\\nexit 1\\n' > /tmp/broken/bin/switch-to-configuration",
            "chmod +x /tmp/broken/bin/switch-to-configuration",
        )
        exe = machine.succeed("grep -o '/nix/store/[^ ]*/bin/nixos-rollback' $(readlink -f $(command -v arm-watchdog))").strip()
        # Skip the 5 minutes of waiting for a lock.
        machine.succeed(f"sed 's/seq 30/seq 1/; s/sleep 10/true/' {exe} > /tmp/rollback", "chmod +x /tmp/rollback")
        machine.fail("/tmp/rollback /tmp/broken")
        machine.sleep(5)
        assert machine.succeed("cat /proc/sys/kernel/random/boot_id").strip() == boot_id, "it rebooted"

    with subtest("the rescue sshd listens"):
        machine.wait_for_open_port(64830)
  '';
}
