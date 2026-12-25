{
  lib,
  pkgs,
  vars,
  ...
}:

{
  programs.git = {
    enable = true;
    signing = {
      format = "ssh";
      key = "~/.ssh/mainkey.pub";
      signByDefault = true;
    };
    settings = {
      user.name = vars.user.fullname;
      user.email = vars.user.email;
      gpg.ssh.allowedSignersFile = "~/.config/git/allowed_signers";
      merge.conflictstyle = "diff3"; # show base in merge conflicts (works with delta)
    };
  };

  programs.delta = {
    enable = true;
    enableGitIntegration = true;
    options = {
      navigate = true;
      side-by-side = true;
      line-numbers = true;
    };
  };

  programs.lazygit = {
    enable = true;
    settings = {
      gui.showCommandLog = false;
      git =
        let
          delta = "${pkgs.delta}/bin/delta --paging=never";
        in
        # 0.64 renamed pagers to diffRenderers; fajita's nixpkgs has 0.61. An old
        # key is fatal: lazygit tries to migrate it in this read-only file.
        if lib.versionAtLeast pkgs.lazygit.version "0.64" then
          {
            diffRenderers = [
              {
                colorArg = "always";
                command = delta;
              }
            ];
          }
        else
          {
            pagers = [
              {
                colorArg = "always";
                pager = delta;
              }
            ];
          };
    };
  };

  xdg.configFile."git/allowed_signers".text = ''
    ${vars.user.email} ${vars.user.sshKey} ${vars.user.email}
  '';
}
