{ pkgs }:

# Runs the old dev.sh launcher instead of nuketown's portal-ada.
# This opens a tmux window for the chosen project and starts the agent
# with `pi --approve` in the right pane.
pkgs.writeShellScriptBin "dev" ''
  ${builtins.readFile ./dev.sh}
''
