# EVA01 — POPLAB Signal editorial assistant.
#
# Isolated Hermes alter. After rebuild:
#   1. Fill /home/raz/.config/hermes/.env.eva01 from eva01/env.example
#   2. Log in to openai-codex inside the alter
#   3. Link or recover the cloned Signal account
#   4. Restart hermes-signal-eva01 and hermes-alter-eva01
{ lib, pkgs, ... }:

let
  signalCliVersion = "0.14.11";
  # nixpkgs currently ships 0.14.7, which cannot recover a numberless
  # account with --recovery-key. 0.14.11 is the first packaged release
  # used here that exposes that flag.
  signal-cli = pkgs.stdenv.mkDerivation {
    pname = "signal-cli";
    version = signalCliVersion;
    src = pkgs.fetchurl {
      url = "https://github.com/AsamK/signal-cli/releases/download/v${signalCliVersion}/signal-cli-${signalCliVersion}.tar.gz";
      hash = "sha256-hlPF6ytsp7p1YaGYFCtVNLeqCCRg5AgK+ilolI2WnHc=";
    };
    nativeBuildInputs = [ pkgs.makeWrapper ];
    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin $out/lib
      cp -r lib/. $out/lib/
      install -m 0755 bin/signal-cli $out/bin/signal-cli
      wrapProgram $out/bin/signal-cli \
        --prefix PATH : ${lib.makeBinPath [ pkgs.openjdk25_headless ]} \
        --set JAVA_HOME ${pkgs.openjdk25_headless}
      runHook postInstall
    '';
  };

  signalDataDir = "/var/lib/hermes-eva01/signal-cli";
  signalHttp = "0.0.0.0:18080";
  envFile = "/home/raz/.config/hermes/.env.eva01";
  envExample = ./eva01/env.example;
in
{
  environment.systemPackages = [ signal-cli ];

  # Seed a placeholder env file so the alter can start after rebuild.
  # Raz replaces the empty secret fields on the host; this file is never
  # written back into git.
  system.activationScripts.hermes-eva01-env.text = ''
    install -d -o raz -g users -m 0750 /home/raz/.config/hermes
    if [ ! -f ${envFile} ]; then
      install -o raz -g users -m 0600 ${envExample} ${envFile}
    fi
  '';

  services.hermes-alters.instances.eva01 = {
    enable = true;
    envFile = envFile;
    soulFile = ./eva01/SOUL.md;
    camofox.enable = false;
    extraAfter = [ "hermes-signal-eva01.service" ];
    extraDockerArgs = [ "--add-host=host.docker.internal:host-gateway" ];
    extraEnv = ''
      CODEX_HOME=/data/.codex
      SIGNAL_HTTP_URL=http://host.docker.internal:18080
    '';
    settings = {
      model = {
        provider = "openai-codex";
        # Fastest budget GPT slug in Hermes 0.21.0 DEFAULT_CODEX_MODELS
        # that ChatGPT Plus / Codex OAuth accepts. gpt-5.3-codex-spark is
        # Pro-only; gpt-5.6-sol is the heavier model used by the primary agent.
        default = "gpt-5.6-luna";
      };
      toolsets = [
        "memory"
        "session_search"
        "clarify"
      ];
      platform_toolsets.signal = [
        "memory"
        "session_search"
        "clarify"
      ];
      agent.disabled_toolsets = [
        "terminal"
        "file"
        "browser"
        "web"
        "code_execution"
        "delegation"
        "computer_use"
      ];
      terminal.backend = "local";
      mcp_servers.poplab-payload = {
        url = "\${POPLAB_PAYLOAD_MCP_URL}";
        headers.Authorization = "Bearer \${POPLAB_PAYLOAD_MCP_API_KEY}";
        # Publishing stays closed except for the scheduled tool. The CMS
        # user itself must also be draft-only (Option A).
        tools.exclude = [
          "publish_article"
          "publish"
          "articles_publish"
        ];
      };
    };
  };

  systemd.services.hermes-signal-eva01 = {
    description = "signal-cli HTTP daemon for Hermes alter EVA01";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "simple";
      User = "hermes-eva01";
      Group = "hermes-eva01";
      Restart = "on-failure";
      RestartSec = 5;
      StateDirectory = "hermes-eva01";
      EnvironmentFile = envFile;
    };
    script = ''
      install -d -o hermes-eva01 -g hermes-eva01 -m 0770 ${signalDataDir}
      if [ -z "''${SIGNAL_ACCOUNT:-}" ]; then
        echo "SIGNAL_ACCOUNT is empty in ${envFile}; link or register the Signal account, then restart hermes-signal-eva01."
        exit 0
      fi
      exec ${signal-cli}/bin/signal-cli \
        -d ${signalDataDir} \
        -a "$SIGNAL_ACCOUNT" \
        daemon --http ${signalHttp} --ignore-stories --no-receive-stdout
    '';
  };
}
