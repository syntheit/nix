{
  pkgs,
  lib,
  config,
  ...
}:

{
  programs.tmux = {
    enable = true;
    terminal = "tmux-256color";
    mouse = true;
    escapeTime = 10; # Low escape-time for responsive neovim mode switching
    historyLimit = 50000;
    baseIndex = 1;
    keyMode = "vi";
    prefix = "C-Space";

    extraConfig = ''
      # True color support
      set -as terminal-features ",xterm-256color:RGB"

      # OSC 52 clipboard — enables copy/paste between tmux and terminal (ghostty)
      set -g set-clipboard on
      set -g allow-passthrough on
      # Force tmux to use the 'c' (clipboard) selection for OSC 52.
      # Mosh 1.4.0 only accepts "52;c;" — other selection types are silently dropped.
      set -ag terminal-overrides ",xterm-256color:Ms=\\E]52;c;%p2%s\\7"

      # Renumber windows when one is closed
      set -g renumber-windows on

      # Status bar — minimal, just session name and window list
      set -g status-style "bg=default,fg=white"
      set -g status-left "#[bold blue]#S #[default]"
      set -g status-left-length 20
      set -g status-right ""
      set -g window-status-current-style "bold"
      set -g window-status-format "#[dim]#I:#W"
      set -g window-status-current-format "#I:#W"

      # Tabs running Claude Code take the chat's name (its pane title, minus the
      # status glyph); the rest keep tmux's default, the running command. A tab
      # renamed by hand keeps that name (`set -wu automatic-rename` to undo).
      set -g automatic-rename-format "#{?#{m:*claude*,#{pane_current_command}},#{=/30/…:#{s/^[^a-zA-Z0-9 ]* //:pane_title}},#{?pane_in_mode,[tmux],#{pane_current_command}}#{?pane_dead,[dead],}}"

      # Pane borders
      set -g pane-border-style "fg=brightblack"
      set -g pane-active-border-style "fg=blue"

      # ── Prefix bindings (Ctrl-Space then key) ──
      bind | split-window -h -c "#{pane_current_path}"
      bind - split-window -v -c "#{pane_current_path}"
      bind c new-window -c "#{pane_current_path}"

      # ── Direct Alt bindings (no prefix needed) ──
      # Pane navigation
      bind -n M-h select-pane -L
      bind -n M-j select-pane -D
      bind -n M-k select-pane -U
      bind -n M-l select-pane -R

      # Splits
      bind -n M-v split-window -h -c "#{pane_current_path}"
      bind -n M-- split-window -v -c "#{pane_current_path}"

      # Windows (tabs)
      bind -n M-t new-window -c "#{pane_current_path}"
      bind -n M-w kill-pane
      bind -n M-1 select-window -t 1
      bind -n M-2 select-window -t 2
      bind -n M-3 select-window -t 3
      bind -n M-4 select-window -t 4
      bind -n M-5 select-window -t 5
      bind -n M-6 select-window -t 6
      bind -n M-7 select-window -t 7
      bind -n M-8 select-window -t 8
      bind -n M-9 select-window -t 9
      bind -n M-0 select-window -t 10
      bind -n M-n next-window
      bind -n M-p previous-window

      # Resize panes
      bind -n M-H resize-pane -L 5
      bind -n M-J resize-pane -D 5
      bind -n M-K resize-pane -U 5
      bind -n M-L resize-pane -R 5

      # Zoom (toggle fullscreen pane)
      bind -n M-f resize-pane -Z

      # Detach
      bind -n M-d detach-client

      # ── Touch-friendly scroll (fajita / mobile) ──
      # Scroll 1 line per wheel tick in copy-mode — prevents 5-line jumps
      # that make touchpad/touch scroll uncontrollably fast.
      bind -Tcopy-mode-vi WheelUpPane   { select-pane; send -N1 -X scroll-up }
      bind -Tcopy-mode-vi WheelDownPane { select-pane; send -N1 -X scroll-down }

      # Direct Alt-binding to enter copy-mode (single OSK chord, no prefix needed)
      bind -n M-u copy-mode

      # Mouse drag copies (OSC 52) but keeps the highlight instead of cancelling
      # on release, so it's visible that the copy happened. q/Esc/click clears.
      bind -Tcopy-mode-vi MouseDragEnd1Pane send -X copy-pipe-no-clear

      # PgUp directly enters copy-mode and scrolls up one page (OSK PgUp tap)
      bind -n PPage copy-mode -u
    '';
  };

  # All sessions share one tmux server, and whichever client starts it decides
  # the login session every pane runs in. If a mosh connection starts it first,
  # panes can't reach the screen, so sudo's Touch ID (pam_tid) says "UI not
  # available" and falls back to the password, even in a local `s` session.
  # Start the server from launchd at login instead, inside the GUI session.
  # -D keeps it in the foreground for launchd; KeepAlive brings it back after a
  # kill-server (while another server holds the socket, -D just exits).
  launchd.agents.tmux-server = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin {
    enable = true;
    config = {
      ProgramArguments = [
        "${config.programs.tmux.package}/bin/tmux"
        "-D"
      ];
      EnvironmentVariables.LANG = "en_US.UTF-8";
      KeepAlive = true;
      RunAtLoad = true;
    };
  };
}
