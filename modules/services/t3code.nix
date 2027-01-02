# T3 Code server, fleet side. The service itself is my-nixpkgs'
# nixosModules.t3code (`services.t3code`): the user unit, settings.json merge,
# managed policy, Device panel tools, and declared projects and scheduled
# tasks. Hosts set those directly. This file only adds what's ours:
#  - the port through port-selector, and the caddy vhost
#  - the on-disk SSH key, from op-secrets
#  - home-manager ssh/git config for headless hosts' agents
#  - the CLIProxyAPI usage hub (fed by cli-proxy-api.nix) and OTLP metrics
#
# The `subdomain` vhost skips authelia, because the apps can't get through a
# browser login portal: t3code's own pairing is the boundary there. Off the
# tailnet a client pairs once with a pairing link from Settings; on
# it, the fleet's tailnet trust signs Alex's machines in (t3code-fleet.nix).
#
# We used to compile T3 Connect (Ping's Clerk login + cloud relay) in for the
# off-LAN case. Its relay client downloaded its own cloudflared into
# ~/.t3/tools/, outside Nix, which is why the caddy route replaced it.
#
# No Pi driver: upstream has none (every community PR adding one, e.g.
# pingdotgg/t3code#7211, was closed unmerged). We briefly ran that fork, but
# its orchestrator-v2 broke the hosted client at app.t3.codes, which is built
# from main. The fork also reused migration ids 044-052 for different
# migrations, so a state.sqlite it touched crash-loops upstream ("no such
# column: auto_pull") until `DELETE FROM effect_sql_migrations WHERE
# migration_id >= 44` lets upstream's guarded 044+ replay (done on mars
# 2026-10-02).
{inputs, ...}: {
  flake.nixosModules."services.t3code" = {
    config,
    lib,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.t3code;
    port = config.port-selector.ports.t3code;
    inherit (config.myNixOS.services.metrics) otlpMetricsUrl;
    # op emits the SSH key with no trailing newline, and OpenSSH then
    # refuses to load it ("error in libcrypto: unsupported"), so agents can't
    # auth or sign against GitHub. Re-emit the key with exactly one trailing
    # newline into a stable path that git/ssh point at.
    sshKey = "/home/${cfg.user}/.ssh/id_personal";
    # Gated on every secret t3code reads (myNixOS.secrets.userServices), and
    # the units that only make sense with it up: declare would otherwise run
    # against a server that isn't there and retry forever.
    secretGated = ["t3code" "t3code-declare"];
    geminiKey = config.myNixOS.secrets.googleAiStudioApiKey.path;
    prepareSshKey = pkgs.writeShellApplication {
      name = "t3code-prepare-ssh-key";
      runtimeInputs = [pkgs.coreutils];
      text = ''
        install -d -m700 "/home/${cfg.user}/.ssh"
        umask 077
        printf '%s\n' "$(cat "${config.myNixOS.secrets.personalSshKey.path}")" > "${sshKey}"
      '';
    };
  in {
    imports = [inputs.my-nixpkgs.nixosModules.t3code];

    options.myNixOS.services.t3code = {
      enable = lib.mkEnableOption "myNixOS.services.t3code";
      user = lib.mkOption {
        type = lib.types.str;
        default = "cramt";
        description = "Login user that runs the server. Must be one of this host's home-users.";
      };
      subdomain = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "t3";
        description = "Expose the server as this caddy vhost, behind t3code's own pairing.";
      };
      usageHub = lib.mkOption {
        type = lib.types.nullOr (lib.types.submodule {
          options = {
            url = lib.mkOption {
              type = lib.types.str;
              example = "http://127.0.0.1:8317";
              description = "CLIProxyAPI base URL; t3code appends the management path itself.";
            };
            managementKeyFile = lib.mkOption {
              type = lib.types.str;
              description = "File holding the management key, readable by `user`.";
            };
            label = lib.mkOption {
              type = lib.types.str;
              default = "CLIProxyAPI";
              description = "Name shown under Usage → Limits.";
            };
          };
        });
        default = null;
        description = ''
          CLIProxyAPI hub whose pooled account limits show under Usage →
          Limits. Usage only: agent requests reach the pool through each
          CLI's own config (claude's wrapper), not through this.
        '';
      };
      onDiskSshKey.enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Render the personal SSH key from 1Password to disk for agents to auth and
          sign with. Only for headless hosts: with a desktop session the
          1Password agent already covers this.
        '';
      };
      selfDeploy.enable = lib.mkEnableOption ''
        letting agents `just deploy` this host: ssh to its own name offers the
        on-disk key, which root already accepts (it's one of myLib/keys.nix's)
      '';
      gemini = lib.mkEnableOption ''
        Gemini voice on this server: dictation (gemini-3.5-transcribe) and
        spoken replies (Gemini TTS) with the Google AI Studio key
        (myNixOS.googleAiStudio). Both are fork features, so this needs
        `fork`. Which device dictates or hears replies, and with which voice,
        stays a per-device choice in Settings → Voice
      '';
      voiceDefaults = {
        enable = lib.mkEnableOption ''
          declaring this server as every device's voice: a client that hasn't
          chosen a dictation destination dictates through it with
          `transcription`, and spoken replies and calls through it use
          `replies` (cramt/t3code FORK.md, "Declared defaults")
        '';
        transcription = lib.mkOption {
          type = lib.types.enum ["local" "gemini"];
          default = "local";
          description = ''
            Where declared dictation runs: `local` is the server's own speech
            model (English Parakeet on its GPU, no quota), `gemini` sends audio
            to Google with the AI Studio key (needs `gemini`).
          '';
        };
        replies = lib.mkOption {
          type = lib.types.attrTag {
            kokoro = lib.mkOption {
              description = "Kokoro-82M on this host's GPU (myNixOS.services.kokoro): no quota.";
              type = lib.types.submodule {
                options.voice = lib.mkOption {
                  type = lib.types.enum config.myNixOS.services.kokoro.voices;
                  default = "af_sky"; # picked by ear from all 15 female voices, 2026-12-06
                  description = "Kokoro voice: a/b = American/British, f/m = female/male.";
                };
              };
            };
            gemini = lib.mkOption {
              description = "Gemini TTS with the AI Studio key (needs `gemini`); the free tier allows 10 replies a day.";
              type = lib.types.submodule {
                options = {
                  voice = lib.mkOption {
                    # Gemini's prebuilt voices, as its speech-generation docs list them.
                    type = lib.types.enum [
                      "Zephyr"
                      "Puck"
                      "Charon"
                      "Kore"
                      "Fenrir"
                      "Leda"
                      "Orus"
                      "Aoede"
                      "Callirrhoe"
                      "Autonoe"
                      "Enceladus"
                      "Iapetus"
                      "Umbriel"
                      "Algieba"
                      "Despina"
                      "Erinome"
                      "Algenib"
                      "Rasalgethi"
                      "Laomedeia"
                      "Achernar"
                      "Alnilam"
                      "Schedar"
                      "Gacrux"
                      "Pulcherrima"
                      "Achird"
                      "Zubenelgenubi"
                      "Vindemiatrix"
                      "Sadachbia"
                      "Sadaltager"
                      "Sulafat"
                    ];
                    default = "Kore";
                  };
                  model = lib.mkOption {
                    type = lib.types.enum ["gemini-3.8-flash-tts" "gemini-3.8-flash-lite-tts"];
                    default = "gemini-3.8-flash-tts";
                    description = "Flash Lite answers faster.";
                  };
                };
              };
            };
          };
          default.kokoro = {};
          description = "Voice for spoken replies and calls through this server.";
        };
      };
      fork = lib.mkEnableOption ''
        Alex's T3 Code fork (cramt/t3code, my-nixpkgs' t3code-fork) for this
        host's server and desktop app instead of upstream's nightly. The fork
        adds multiplayer sender names, Android Auto car mode and Gemini
        voice (FORK.md there). Sender names only reach the agent when the
        server runs the fork; upstream's server drops the unknown field
      '';
    };

    config = lib.mkMerge [
      {
        # Whether or not this host runs a server: the desktop app reads the
        # policy too (t3code-remotes turns it on there).
        services.t3code.policy = {
          organization = "nixconf";
          limits.telemetry = lib.mkDefault false;
        };
        # Beta. Locked on in the policy, so the desktop app gets it as well.
        services.t3code.linkedEnvironments.enable = true;
      }

      (lib.mkIf cfg.fork {
        services.t3code.package = pkgs.t3code-fork;
        # After the base overlays (1000), which define upstream's
        # t3code-desktop, and before t3code-remotes' wrapper (1400).
        home-manager.users.${cfg.user}.nixpkgs.overlays = lib.mkOrder 1200 [
          (final: _: {t3code-desktop = final.t3code-fork-desktop;})
        ];
      })

      (lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = cfg.voiceDefaults.enable -> (cfg.voiceDefaults.transcription == "gemini" || cfg.voiceDefaults.replies ? gemini) -> cfg.gemini;
            message = "myNixOS.services.t3code.voiceDefaults declares Gemini, so it needs the key: set myNixOS.services.t3code.gemini.";
          }
          {
            assertion = cfg.voiceDefaults.enable -> cfg.voiceDefaults.replies ? kokoro -> config.myNixOS.services.kokoro.enable;
            message = "myNixOS.services.t3code.voiceDefaults.replies.kokoro needs myNixOS.services.kokoro on this host.";
          }
          {
            assertion = cfg.gemini -> cfg.fork;
            message = "myNixOS.services.t3code.gemini needs fork: upstream's server has no Gemini voice provider and would drop the key.";
          }
          {
            assertion = cfg.selfDeploy.enable -> cfg.onDiskSshKey.enable;
            message = "myNixOS.services.t3code.selfDeploy needs onDiskSshKey: that's the key it logs in to root with.";
          }
        ];

        services.t3code = {
          enable = true;
          inherit (cfg) user;
          inherit port;
          openFirewall = true;
          # Google's agent, as `agy` from nixpkgs (the module pins binaryPath,
          # so t3code never downloads its own copy). Sign-in is per server,
          # from the provider settings.
          providers.antigravity = true;
          preStart = lib.optional cfg.onDiskSshKey.enable (lib.getExe prepareSshKey);
          # Threads that were mid-turn when the server stopped (deploy, crash,
          # reboot) resume with a "continue where you left off" prompt.
          settings = lib.mkMerge [
            {continueThreadsAfterServerUpdate = true;}
            (lib.mkIf cfg.voiceDefaults.enable {
              voice = {
                inherit (cfg.voiceDefaults) transcription;
                replies = let
                  provider = lib.head (lib.attrNames cfg.voiceDefaults.replies);
                in
                  {inherit provider;} // cfg.voiceDefaults.replies.${provider};
              };
            })
            # Spoken replies in Kokoro for any device that picks it, declared or not.
            (lib.mkIf config.myNixOS.services.kokoro.enable {
              speechSynthesisEndpoints.kokoro = config.myNixOS.services.kokoro.url;
            })
            (lib.mkIf (cfg.usageHub != null) {
              usageLimitSources.cliproxy = {
                kind = "cliproxy";
                inherit (cfg.usageHub) label url;
                enabled = true;
              };
            })
          ];
          secretSettings = lib.mkMerge [
            (lib.mkIf (cfg.usageHub != null) {
              "usageLimitSources.cliproxy.managementKey" = cfg.usageHub.managementKeyFile;
            })
            # The same per-environment slot the Settings → Voice key dialog
            # writes, so dictation and spoken replies both find it.
            (lib.mkIf cfg.gemini {"cloudSpeechCredentials.gemini" = geminiKey;})
          ];
          # Metrics only: there's no trace or log backend in the fleet. Without
          # a pinned service.instance.id upstream mints a random UUID per
          # process, so every restart would start a fresh set of series.
          environment = lib.mkIf (otlpMetricsUrl != null) {
            T3CODE_OTLP_METRICS_URL = otlpMetricsUrl;
            T3CODE_OTLP_PROTOCOL = "http/protobuf";
            OTEL_RESOURCE_ATTRIBUTES = "service.instance.id=${config.networking.hostName}";
          };
        };

        # A switch leaves the running server alone. Restarting it kills every
        # agent session on the host mid-turn (six subagents on saturn on
        # 2027-01-02), and a rollback would start the old build against a
        # database the new one already migrated forward, which it refuses
        # ("does not support database migration 192"): luna's t3code looped
        # 1328 times after its 2027-01-01 rollback. A new build goes live on
        # the next restart (reboot, crash, a changed secret setting, or
        # `systemctl --user restart t3code` when no agent is mid-task).
        systemd.user.services.t3code.restartIfChanged = false;

        # Pinned rather than hash-assigned: clients get bookmarked/typed by
        # hand, so the port has to be the same everywhere and stable across
        # renames. 3773 is upstream's own default. Still goes through
        # port-selector so a future service that wants 3773 collides loudly.
        port-selector.set-ports."3773" = "t3code";

        myNixOS.services.caddy.serviceMap = lib.mkIf (cfg.subdomain != null) {
          ${cfg.subdomain} = {
            inherit port;
            forward-auth = false;
          };
        };

        # userServices only gates the start; after rotating the key, restart
        # the user service by hand:
        #   systemctl --user -M cramt@ restart t3code
        myNixOS.googleAiStudio.enable = lib.mkIf cfg.gemini true;
        myNixOS.secrets = {
          googleAiStudioApiKey = lib.mkIf cfg.gemini {userServices = secretGated;};
          # The 1Password item is still named after paseo, which first needed
          # the key on disk; it holds the Personal key (the one in myLib/keys.nix).
          personalSshKey = lib.mkIf cfg.onDiskSshKey.enable {
            reference = "op://Homelab/Paseo/sshPrivateKey";
            owner = "cramt";
            mode = "0600";
            userServices = secretGated;
          };
        };

        home-manager.users.${cfg.user} = {...}: {
          # No 1Password agent or op-ssh-sign on a headless host, so commit
          # signing goes through the on-disk key. GitHub auth is every host's
          # id_github (modules/networking/ssh.nix).
          myHomeManager = lib.mkIf cfg.onDiskSshKey.enable {
            ssh.use1Password = false;
            gpg-agent.enableSshSupport = false;
          };
          programs.ssh.settings."github.com" = lib.mkIf cfg.onDiskSshKey.enable {
            StrictHostKeyChecking = "accept-new";
          };
          # deploy-rs and `just deploy`'s probe both reach the host by its
          # bare name (the default `address` in modules/flake/hosts.nix).
          programs.ssh.settings.${config.networking.hostName} = lib.mkIf cfg.selfDeploy.enable {
            IdentityFile = sshKey;
            IdentitiesOnly = true;
          };
          programs.git.settings.user.signingKey = lib.mkIf cfg.onDiskSshKey.enable (lib.mkForce sshKey);
        };
      })
    ];
  };
}
