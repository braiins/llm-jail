{ pkgs, antigravity-cli, ... }:

{
  imports = [ ./common.nix ];

  # agy hardcodes ~/.gemini, which is where the jail-private state is mounted
  # (configDirName in tools.nix). With no D-Bus session bus in the guest it
  # stores its OAuth token there too. The rest of its credential files live in
  # $XDG_CONFIG_HOME/antigravity, so point that into the same mount.
  #
  # Pre-trust the workspace so agy doesn't ask "Do you trust the contents of
  # this project?". If settings.json isn't valid JSON, leave it alone: agy
  # reports the error itself.
  #
  # Self-update can't replace a nix-store binary. The opt-out only recognizes
  # "true", not "1".
  llmjail.toolBinary = pkgs.writeShellScript "antigravity-launcher" ''
    export XDG_CONFIG_HOME="$HOME/.gemini/xdg-config"
    export AGY_CLI_DISABLE_AUTO_UPDATE=true

    SETTINGS="$HOME/.gemini/antigravity-cli/settings.json"
    mkdir -p "''${SETTINGS%/*}"
    if [ ! -s "$SETTINGS" ]; then
      (umask 077 && echo '{}' > "$SETTINGS")
    fi
    if (umask 077 && ${pkgs.jq}/bin/jq --arg ws "''${WORKSPACE_DIR:-/workspace}" \
      '.trustedWorkspaces = ((.trustedWorkspaces // []) + [$ws] | unique)' \
      "$SETTINGS" > "$SETTINGS.tmp"); then
      mv "$SETTINGS.tmp" "$SETTINGS"
    else
      rm -f "$SETTINGS.tmp"
    fi

    exec ${pkgs.lib.getExe antigravity-cli} "$@"
  '';
  llmjail.dangerousFlag = "--dangerously-skip-permissions";

  environment.systemPackages = [
    antigravity-cli
  ];
}
