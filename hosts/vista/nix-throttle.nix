{ lib, ... }:

# Keep nix builds from freezing vista.
# 2026-12-03 ~15:45 and ~15:50: two agent `nix build`s of fleet checks made vista unresponsive (load 35, IO pressure
# 50-58%, btrfs compressed-write kworkers busy) while memory was fine (10 GB available). The agents' memory caps did not
# help: a nix build's builders and its store writes run in nix-daemon, not in the caller's cgroup. nix-daemon sat in
# background.slice with IOWeight=20, but the NVMe used mq-deadline, which ignores IO weights and the idle IO class, and
# max-jobs 16 with cores 0 let one build fan out to 16 builders of 16 threads each.
{
  # 16 threads: 2 builders x 4 cores leaves most of the CPU to the desktop and the agents. Big builds belong on harbor.
  nix.settings = {
    max-jobs = lib.mkForce 2; # system/ sets "auto"
    cores = lib.mkForce 4;
  };

  # Builds only get CPU and disk time nothing else wants. The IO class needs BFQ (below) to take effect.
  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";

  # BFQ honours IO weights (background.slice IOWeight=20) and the idle IO class; mq-deadline honours neither.
  # The cost is some CPU per IO, which this desktop-class load does not notice.
  boot.kernelModules = [ "bfq" ];
  services.udev.extraRules = ''
    ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="bfq"
  '';
}
