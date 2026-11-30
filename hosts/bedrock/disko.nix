{
  # RackNerd KVM VPS, legacy BIOS boot: GPT with a 1M BIOS boot partition for
  # GRUB's core image, the rest ext4 on /. No swap partition (zramSwap instead).
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/vda";
    content = {
      type = "gpt";
      partitions = {
        boot = {
          size = "1M";
          type = "EF02";
          priority = 1;
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
