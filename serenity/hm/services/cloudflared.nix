# Cloudflare Tunnel "shunkan": public hostnames -> loopback origins on serenity.
#
#   shunkan.app    -> HTTP 127.0.0.1:5566  LearnHarness  (systemd user unit)
#   j.shunkan.app  -> HTTP 127.0.0.1:8096  Jellyfin      (systemd system unit)
#
# Dashboard-managed ("remotely-managed") tunnel: ingress rules live in the
# Cloudflare dashboard, not in the token file, so nothing below needs to change
# when a hostname is added. It runs as a user service next to LearnHarness so
# it can order itself after learnharness.service; Jellyfin is a system service
# that starts at boot, so it needs no ordering here.
#
# One-time setup (Cloudflare dashboard):
#   1. Zero Trust -> Networks -> Tunnels -> Create a tunnel -> Cloudflared.
#   2. Public hostnames (each replaces any pre-existing A/AAAA record; the
#      tunnel creates the proxied CNAME to <uuid>.cfargotunnel.com):
#        shunkan.app    -> HTTP -> 127.0.0.1:5566
#        j.shunkan.app  -> HTTP -> 127.0.0.1:8096
#      Port 8096 is Jellyfin's fixed port (nixarr.jellyfin.port is read-only)
#      and is deliberately *not* opened in the firewall; cloudflared is the
#      only way in. WebSockets need no extra config.
#   3. The tunnel token lives in ~/.config/clouflared/.shunkan-token: the bare
#      token, with *no* trailing newline (cloudflared rejects it otherwise).
#      After rotating it, `systemctl --user restart cloudflared-shunkan`.
#
# Access (Zero Trust -> Access -> Applications) is what authenticates
# LearnHarness users; see the chat notes for the Google SSO / one-time-PIN
# policy. Jellyfin does *not* get an Access application: its native clients
# (Infuse, Swiftfin, Android TV) cannot complete an interactive SSO flow, so
# j.shunkan.app is protected by Jellyfin's own login only. Keep any wildcard
# Access policy for *.shunkan.app scoped so it does not cover j.shunkan.app.
{ pkgs, ... }:

let
  tokenFile = "%h/.config/clouflared/.shunkan-token";
in
{
  systemd.user.services.cloudflared-shunkan = {
    Unit = {
      Description = "Cloudflare Tunnel: shunkan.app + j.shunkan.app";
      After = [ "network.target" "learnharness.service" ];
      Wants = [ "learnharness.service" ];
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };

    Service = {
      ExecStart = "${pkgs.cloudflared}/bin/cloudflared tunnel --no-autoupdate run --token-file ${tokenFile}";
      Restart = "on-failure";
      RestartSec = 10;
    };

    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
