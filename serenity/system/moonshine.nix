{
  config,
  pkgs,
  lib,
  ...
}:

let
  # programs.steam.enable installs the wrapper here. Moonshine runs outside a
  # desktop session, so use the absolute path instead of relying on PATH.
  steam = "/run/current-system/sw/bin/steam";

  steamLibrary = "${config.users.users.${config.services.moonshine.user}.home}/.local/share/Steam";

  # Moonshine scans Steam exactly once, in main() before the server binds, and
  # 0.15 has no watcher, no cache and no HTTP route to re-trigger it. Games
  # installed while the daemon is running therefore never show up in Moonlight,
  # which is confusing enough to be worth automating away.
  rescan = pkgs.writeShellScript "moonshine-rescan" ''
    set -eu

    steamapps=${lib.escapeShellArg "${steamLibrary}/steamapps"}

    # Steam rewrites manifests constantly while a game downloads. Let the burst
    # settle; only the set of installed app IDs changes Moonshine's app list.
    ${pkgs.coreutils}/bin/sleep 60

    # A restart takes the session down with it, so wait for the transient unit
    # to disappear instead of cutting off a stream. New events raised during
    # this wait are dropped by systemd, which is why the app set is read after
    # the wait rather than before it.
    while ${pkgs.systemd}/bin/systemctl -q is-active moonshine-session.service; do
      ${pkgs.coreutils}/bin/sleep 30
    done

    for f in "$steamapps"/appmanifest_*.acf; do
      [ -e "$f" ] || continue
      id="''${f##*/appmanifest_}"
      ${pkgs.coreutils}/bin/printf '%s\n' "''${id%.acf}"
    done | ${pkgs.coreutils}/bin/sort > "$STATE_DIRECTORY/current"

    if ${pkgs.coreutils}/bin/cmp -s "$STATE_DIRECTORY/current" "$STATE_DIRECTORY/installed"; then
      exit 0
    fi

    # try-restart so a deliberately stopped Moonshine stays stopped.
    ${pkgs.systemd}/bin/systemctl try-restart moonshine.service
    ${pkgs.coreutils}/bin/mv "$STATE_DIRECTORY/current" "$STATE_DIRECTORY/installed"
  '';

  # Steam only allows one client per user. Stop any host client and wait for it
  # to actually exit. Without the wait the new invocation hands off to the dying
  # instance and exits, which Moonshine reports as a failed launch.
  shutdownBody = ''
    uid="$(${pkgs.coreutils}/bin/id -u)"

    running() {
      ${pkgs.procps}/bin/pgrep -u "$uid" -x steam >/dev/null 2>&1
    }

    if running; then
      ${steam} -shutdown >/dev/null 2>&1 || true

      for _ in {1..30}; do
        running || break
        ${pkgs.coreutils}/bin/sleep 1
      done

      # Last resort if Steam ignored -shutdown.
      if running; then
        ${pkgs.procps}/bin/pkill -u "$uid" -x steam >/dev/null 2>&1 || true
        ${pkgs.coreutils}/bin/sleep 2
      fi
    fi
  '';

  # Used as ExecStopPost. Moonshine's transient unit has TimeoutStopUSec=5s, so
  # this must finish quickly; if it overruns, systemd kills the hook and leaves
  # the Steam process behind, which then blocks the next session with
  # "Unit moonshine-session.service was already loaded".
  steamKill = pkgs.writeShellScript "moonshine-steam-kill" ''
    uid="$(${pkgs.coreutils}/bin/id -u)"

    if ${pkgs.procps}/bin/pgrep -u "$uid" -x steam >/dev/null 2>&1; then
      ${steam} -shutdown >/dev/null 2>&1 || true

      for _ in {1..2}; do
        ${pkgs.procps}/bin/pgrep -u "$uid" -x steam >/dev/null 2>&1 || exit 0
        ${pkgs.coreutils}/bin/sleep 1
      done

      ${pkgs.procps}/bin/pkill -KILL -u "$uid" -x steam >/dev/null 2>&1 || true
    fi
  '';

  # Used as ExecStart so the shutdown wait happens inside the running unit
  # rather than in ExecStartPre. Moonshine 0.15 uses launch_timeout_secs both
  # for the systemd start job and for the post-start failure window, and its
  # HTTP launch timeout is hard-coded to 60s. A long ExecStartPre therefore
  # makes every launch hit that 60s timeout.
  steamLaunch = pkgs.writeShellScript "moonshine-steam-launch" ''
    ${shutdownBody}
    exec ${steam} "$@"
  '';
in
{
  # services.kanata (via hardware.uinput) installs a late udev rule that puts
  # /dev/uinput in the "uinput" group, overriding the "input" group set by
  # Moonshine's own udev rules. Without this the service can read /dev/uhid but
  # not write /dev/uinput, so it fails with "Failed to create gamepad: Failed
  # to create input device: Permission denied" and only mouse/keyboard input
  # reaches the host.
  users.users.raz.extraGroups = [ "uinput" ];

  services.moonshine = {
    enable = true;
    user = "raz";

    # Moonlight/GameStream ports are only opened on private VPN interfaces.
    # ham0 is LogMeIn Hamachi (25.2.11.4), already enabled in
    # common/system/hamachi.nix.
    firewallInterfaces = [
      "ham0"
      "tailscale0"
    ];

    # Force Moonshine's Vulkan encoder onto the NVIDIA driver. This only applies
    # to the server process, not to the games it launches.
    environment.VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/nvidia_icd.json";

    settings = {
      name = "serenity";
      address = "0.0.0.0";

      # NVIDIA GTX 1650 Ti (PCI 01:00.0). Without this Moonshine may pick the
      # AMD Renoir iGPU, splitting compositing and encoding across two GPUs.
      compositor.gpu = "10de:1f95";

      application = [
        {
          title = "Steam";
          command = [
            "${steamLaunch}"
            "steam://open/bigpicture"
          ];
          post_command = [ [ "${steamKill}" ] ];
          # Only the unit start is timed here; Steam itself may take longer to
          # draw its UI.
          launch_timeout_secs = 5;
        }
      ];

      application_scanner = [
        {
          type = "steam";
          library = "$HOME/.local/share/Steam";
          command = [
            "${steamLaunch}"
            "-bigpicture"
            "steam://rungameid/{game_id}"
          ];
          post_command = [ [ "${steamKill}" ] ];
          launch_timeout_secs = 5;
        }
      ];
    };
  };

  # Re-scan trigger. PathChanged fires when Steam adds or removes a manifest in
  # steamapps; the oneshot below decides whether that actually changed the app
  # list. Only the main library is watched; games in secondary libraries need
  # their own path unit (currently there is only one library on this host).
  systemd.paths.moonshine-rescan = {
    description = "Watch the Steam library for changes to the installed app set.";
    wantedBy = [ "multi-user.target" ];
    pathConfig = {
      PathChanged = "${steamLibrary}/steamapps";
      Unit = "moonshine-rescan.service";
    };
  };

  systemd.services.moonshine-rescan = {
    description = "Restart Moonshine when the installed Steam app set changes.";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = rescan;

      # The service may sit waiting for a session to end, which can take hours.
      TimeoutStartSec = "infinity";

      # Remembers the app set that Moonshine was last started with, so download
      # churn does not restart the server over and over.
      StateDirectory = "moonshine-rescan";
    };
  };
}
