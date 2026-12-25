# LearnHarness (raz-edition AppImage) in headless server mode.
#
# Runs as a systemd *user* service under raz's user manager (linger is enabled
# in serenity/configuration.nix), like orca/opencode, so it inherits the real
# user environment and keeps its profile in raz's home
# (~/.config/LearnHarness -- server mode and the desktop app share data/keys).
#
# Server mode has *no login*: with a non-loopback --host, chats, settings and
# API keys are exposed to anyone who can reach the port. So it binds loopback
# only; the only way in is the Cloudflare Tunnel + Access in
# serenity/hm/services/cloudflared.nix.
#
# AppImage is wrapped with appimageTools.wrapType2 (FHS env), the same pattern
# as common/hm/programs/{pencil,responsively}. Upstream launcher:
#   learnharness --headless [--host <address>] [--port <1-65535>] [--pid-file <path>]
{ pkgs, lib, ... }:

let
  pname = "learnharness";
  version = "0.6.1-raz.6";

  # Loopback origin for the Cloudflare Tunnel; nothing else listens here.
  port = 5566;

  src = pkgs.fetchurl {
    url = "https://github.com/Razkaroth/learnharness/releases/download/raz-6/LearnHarness-x86_64.AppImage";
    # sha256 from the release asset digest.
    hash = "sha256-NRmDzkCfypSA7sD0OifJEyqNMi0vYMZwrV7T6tPiy1M=";
  };

  learnharness = pkgs.appimageTools.wrapType2 {
    inherit pname version src;

    meta = with lib; {
      description = "LearnHarness AppImage wrapper";
      homepage = "https://github.com/Razkaroth/learnharness";
      sourceProvenance = with sourceTypes; [ binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
      mainProgram = pname;
    };
  };
in
{
  home.packages = [ learnharness ];

  systemd.user.services.learnharness = {
    Unit = {
      Description = "LearnHarness server (headless, loopback)";
      After = [ "network.target" ];
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };

    Service = {
      ExecStart = "${learnharness}/bin/learnharness --headless --host 127.0.0.1 --port ${toString port}";
      # Demo verification (src/agent/subagents/headless.ts) falls back to a
      # system Chrome when the Electron browser-service is unavailable — as it
      # is in server mode (ELECTRON_RUN_AS_NODE). Its built-in candidates only
      # look at /usr/bin, so point CHROME_PATH at the Nix store Chromium.
      #
      # 0.6.x adds a DNS-rebinding Host gate on /api/* in browser-only mode
      # (src/server/desktop-access.ts); localhost/IPs pass, any public name
      # must be listed here or every tunnel request gets 403.
      Environment = [
        "CHROME_PATH=${pkgs.chromium}/bin/chromium"
        "LH_ALLOWED_HOSTS=shunkan.app"
      ];
      Restart = "on-failure";
      RestartSec = 5;
      # Server mode handles SIGTERM itself (drains for up to 3s); don't let
      # systemd wait the default 90s on lingering SSE connections.
      TimeoutStopSec = 15;
    };

    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
