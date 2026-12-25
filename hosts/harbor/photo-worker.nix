_:

# construct's photo worker: edits raws with Adobe DNG Converter under Wine and
# finishes batches (the_construct, app/server/modules/photos/worker). It takes
# its jobs from construct on raven and gives way to everything else here.
#
# The program is a built link next to its Wine prefix, so new worker code needs
# no rebuild of this host: rsync the worker folder to ~/construct-photos/worker,
# run `nix build --impure --out-link ../env -f env.nix` in it, then
# `systemctl --user restart construct-photos`.
let
  dir = "/home/matv/construct-photos";
in
{
  # The user manager runs without a login, so the worker is back after a reboot.
  users.users.matv.linger = true;

  home-manager.users.matv.systemd.user.services.construct-photos = {
    Unit = {
      Description = "construct photo worker (raw edits, finished batches)";
      ConditionPathExists = "${dir}/env/bin/construct-photos";
      StartLimitIntervalSec = 0; # raven can be away for a while: keep trying
    };
    Service = {
      ExecStart = "${dir}/env/bin/construct-photos";
      Environment = [
        "PHOTOS_MAX_LOAD=14" # takes no job while the load is over this
        "CONSTRUCT_URL=http://raven:4322"
        "CONSTRUCT_WORKER_TOKEN_FILE=/home/matv/.config/construct/photos-token"
      ];
      CPUQuota = "250%";
      CPUWeight = "idle";
      Nice = 19;
      IOWeight = 10;
      MemoryHigh = "4G";
      MemoryMax = "6G";
      KillMode = "mixed"; # it hears the stop, Wine does not
      Restart = "on-failure";
      RestartSec = 60;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
