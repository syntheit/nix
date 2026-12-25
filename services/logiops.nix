{
  pkgs,
  lib,
  hostName,
  ...
}:
# Not on vista — it has no MX Vertical, and logid's udev "restart on any
# Logitech device" rule just adds noise around the HTPC's USB mouse.
lib.mkIf (hostName != "vista") {
  # Logitech HID++ device configuration (logid)
  # Remaps the MX Vertical top button to F20 (toggle Spotify workspace via Hyprland)
  environment.systemPackages = [ pkgs.logiops ];

  # Restart logid when the MX Vertical appears (logid starts before the mouse is
  # ready and gives up after 5 tries without exiting). The mouse connects over
  # Bluetooth, so we must match both transports:
  #   - USB / receiver: a parent USB device carries ATTRS{idVendor}=="046d".
  #   - Bluetooth: a virtual `uhid` device with no USB parent (so no idVendor).
  #     Its HID parent is named BUS:VID:PID — bus 0005 = Bluetooth, 046D = Logitech.
  # --no-block keeps udev from synchronously waiting on (and killing) systemctl.
  services.udev.extraRules = ''
    ACTION=="add|bind", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="046d", RUN+="${pkgs.systemd}/bin/systemctl --no-block restart logid.service"
    ACTION=="add|bind", SUBSYSTEM=="hidraw", KERNELS=="0005:046D:*", RUN+="${pkgs.systemd}/bin/systemctl --no-block restart logid.service"
  '';

  environment.etc."logid.cfg".text = ''
    devices: (
      {
        name: "MX Vertical Advanced Ergonomic Mouse";
        buttons: (
          {
            cid: 0xfd;
            action = {
              type: "Keypress";
              keys: ["KEY_F20"];
            };
          }
        );
      }
    );
  '';

  systemd.services.logid = {
    description = "Logitech Configuration Daemon";
    wantedBy = [ "multi-user.target" ];
    after = [ "multi-user.target" ];
    restartIfChanged = true;
    serviceConfig = {
      ExecStart = "${pkgs.logiops}/bin/logid -c /etc/logid.cfg";
      Restart = "always";
      RestartSec = 3;
    };
  };
}
