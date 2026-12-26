# EVA01 — POPLAB Signal editorial assistant.
#
# Isolated Hermes alter. After rebuild:
#   1. Fill /home/raz/.config/hermes/.env.eva01 from eva01/env.example
#   2. Log in to openai-codex inside the alter
#   3. Link or recover the cloned Signal account as hermes-eva01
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

  signalUser = "hermes-eva01";
  signalStateDir = "/var/lib/hermes-eva01-signal";
  signalDataDir = "${signalStateDir}/signal-cli";
  signalServiceName = "hermes-signal-eva01";
  alterNetwork = "hermes-alter-eva01";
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

  systemd.tmpfiles.rules = [
    "d ${signalStateDir} 0770 ${signalUser} ${signalUser} -"
    "d ${signalDataDir} 0770 ${signalUser} ${signalUser} -"
  ];

  services.hermes-alters.instances.eva01 = {
    enable = true;
    rootless = true;
    envFile = envFile;
    soulFile = ./eva01/SOUL.md;
    camofox.enable = false;
    extraAfter = [ "${signalServiceName}.service" ];
    extraEnv = ''
      CODEX_HOME=/data/.codex
      SIGNAL_HTTP_URL=http://${signalServiceName}:8080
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

  # Keep the unauthenticated signal-cli HTTP daemon on the EVA01 Docker
  # network only. The Nix-built signal-cli binary does not chown or drop
  # privileges at startup, so the container can start as the host
  # hermes-eva01 UID:GID with no sudo and no root entrypoint.
  systemd.services.${signalServiceName} = {
    description = "signal-cli HTTP daemon for Hermes alter EVA01";
    wantedBy = [ "multi-user.target" ];
    after = [
      "docker.service"
      "hermes-alter-eva01-network.service"
    ];
    requires = [
      "docker.service"
      "hermes-alter-eva01-network.service"
    ];
    path = [
      pkgs.docker-client
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "simple";
      Restart = "on-failure";
      RestartSec = 5;
      StateDirectory = "hermes-eva01-signal";
      StateDirectoryMode = "0770";
      EnvironmentFile = envFile;
    };
    preStart = ''
      docker rm --force ${signalServiceName} 2>/dev/null || true
      # systemd StateDirectory owns this path as root because the unit has no
      # User=. install -d leaves an existing directory's owner unchanged.
      # Refuse redirected entries before any privileged chown or chmod.
      for path in ${signalStateDir} ${signalDataDir}; do
        if [ -L "$path" ] || { [ -e "$path" ] && [ ! -d "$path" ]; }; then
          echo "refusing non-directory or symlink: $path" >&2
          exit 1
        fi
      done
      install -d -m 0770 ${signalStateDir} ${signalDataDir}
      for path in ${signalStateDir} ${signalDataDir}; do
        if [ -L "$path" ] || [ ! -d "$path" ]; then
          echo "refusing non-directory or symlink: $path" >&2
          exit 1
        fi
      done
      chown -R --no-dereference ${signalUser}:${signalUser} ${signalStateDir}
      chmod 0770 ${signalStateDir} ${signalDataDir}
    '';
    script = ''
      if [ -z "''${SIGNAL_ACCOUNT:-}" ]; then
        echo "SIGNAL_ACCOUNT is empty in ${envFile}; link or register the Signal account, then restart ${signalServiceName}."
        exit 0
      fi
      exec docker run --rm \
        --name ${signalServiceName} \
        --network ${alterNetwork} \
        --user "$(id -u ${signalUser}):$(id -g ${signalUser})" \
        --security-opt=no-new-privileges:true \
        --cap-drop=ALL \
        --read-only \
        --tmpfs /tmp:rw,nosuid,nodev,noexec \
        --volume /nix/store:/nix/store:ro \
        --volume ${signalStateDir}:/data \
        --env HOME=/data \
        --env SIGNAL_ACCOUNT \
        ubuntu:24.04 \
        ${signal-cli}/bin/signal-cli \
          -d /data/signal-cli \
          -a "$SIGNAL_ACCOUNT" \
          daemon --http 0.0.0.0:8080 --ignore-stories --no-receive-stdout
    '';
    preStop = ''
      docker stop -t 10 ${signalServiceName} || true
    '';
  };
}
