# Fleet OpenTelemetry. Every host runs one collector on 127.0.0.1:4318, and
# shells and user services get OTEL_EXPORTER_OTLP_ENDPOINT pointing at it, so
# anything speaking OTLP lands on luna without per-app wiring:
#
#   metrics -> this host's prometheus (services.metrics), which already
#              remote_writes to luna's. Same path t3code's metrics take.
#   traces  -> Tempo on luna over the tailnet (tailscale0 is trusted, so no
#              credential). Tempo's metrics-generator turns them into
#              span-metric series in luna's prometheus too: request rates and
#              latency histograms per host and span name.
#   logs    -> dropped. Nothing stores them yet; accepting them keeps SDKs
#              from logging export errors.
#
# The agent is local on purpose: Determinate Nix exports synchronously and
# flushes for up to 5s when every `nix` process exits, so dialing luna directly
# stalled each command 5023ms on a host that couldn't reach it (22ms against a
# dead loopback). The agent accepts instantly and queues/retries.
{...}: let
  site = import ../../myLib/site.nix;
  # Pinned, not hashed: OTEL_EXPORTER_OTLP_ENDPOINT and remote agents name
  # these numbers without seeing the port-selector of the host they target.
  agentPort = 4318;
  tempoOtlpPort = 4320;
in {
  flake.nixosModules."services.otel" = {
    config,
    lib,
    ...
  }: let
    cfg = config.myNixOS.services.otel;
    ports = config.port-selector.ports;
    hostName = config.networking.hostName;
    metricsUrl = config.myNixOS.services.metrics.otlpMetricsUrl;
  in {
    options.myNixOS.services.otel = {
      agent.enable =
        lib.mkEnableOption "myNixOS.services.otel.agent"
        // {
          # The agent's metrics need a local prometheus to land in.
          default = config.myNixOS.services.metrics.exporter.enable || config.myNixOS.services.metrics.server.enable;
          defaultText = lib.literalExpression "metrics.exporter.enable || metrics.server.enable";
        };
      tempo = {
        enable = lib.mkEnableOption "myNixOS.services.otel.tempo";
        host = lib.mkOption {
          type = lib.types.str;
          default = "luna";
          description = "Host every agent sends traces to over the tailnet.";
        };
        dataDir = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/tempo-data";
          example = "/pool/tempo";
          description = ''
            Where blocks and WALs live. Bound onto /var/tempo, because Tempo 3
            defaults several paths there (live-store WAL, shutdown markers,
            scheduler work dir) that its config doesn't all expose.
          '';
        };
      };
      otlpEndpoint = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        readOnly = true;
        default =
          if cfg.agent.enable
          then "http://127.0.0.1:${toString agentPort}"
          else null;
        description = "OTLP/HTTP base URL of this host's agent (no /v1/<signal>), null where none runs.";
      };
    };

    config = lib.mkMerge [
      (lib.mkIf cfg.agent.enable {
        port-selector.set-ports.${toString agentPort} = "otel_agent";

        # pam_env, so login shells and the systemd user manager (and with it
        # every user unit) inherit them. System services opt in themselves.
        environment.sessionVariables = {
          OTEL_EXPORTER_OTLP_ENDPOINT = cfg.otlpEndpoint;
          # The agent takes HTTP only; some SDKs default to gRPC.
          OTEL_EXPORTER_OTLP_PROTOCOL = "http/protobuf";
        };

        services.opentelemetry-collector = {
          enable = true;
          settings = {
            receivers.otlp.protocols.http.endpoint = "127.0.0.1:${toString agentPort}";
            processors = {
              batch = {};
              # Insert, not upsert: an app that names itself keeps its name.
              # Prometheus' OTLP receiver turns service.instance.id into
              # `instance`, which the fleet keys on the hostname.
              resource.attributes = [
                {
                  key = "host.name";
                  value = hostName;
                  action = "insert";
                }
                {
                  key = "service.instance.id";
                  value = hostName;
                  action = "insert";
                }
              ];
            };
            exporters =
              {
                "otlphttp/tempo" = {
                  endpoint = "http://${cfg.tempo.host}.${site.tailnet_domain}:${toString tempoOtlpPort}";
                  # Hosts roam off the tailnet and luna reboots; an hour of
                  # retries covers both, and the queue drops past its cap.
                  retry_on_failure.max_elapsed_time = "1h";
                  sending_queue.queue_size = 1000;
                };
                nop = {};
              }
              // lib.optionalAttrs (metricsUrl != null) {
                "otlphttp/prometheus".metrics_endpoint = metricsUrl;
              };
            service = {
              pipelines =
                {
                  traces = {
                    receivers = ["otlp"];
                    processors = ["resource" "batch"];
                    exporters = ["otlphttp/tempo"];
                  };
                  logs = {
                    receivers = ["otlp"];
                    exporters = ["nop"];
                  };
                }
                // lib.optionalAttrs (metricsUrl != null) {
                  metrics = {
                    receivers = ["otlp"];
                    processors = ["resource" "batch"];
                    exporters = ["otlphttp/prometheus"];
                  };
                };
              # Its own metrics would bind :8888 on every host for nothing.
              telemetry.metrics.level = "none";
            };
          };
        };
      })

      (lib.mkIf cfg.tempo.enable {
        assertions = [
          {
            assertion = config.myNixOS.services.metrics.server.enable;
            message = "myNixOS.services.otel.tempo remote_writes span metrics into the local prometheus, so it needs myNixOS.services.metrics.server.";
          }
        ];

        port-selector.set-ports = {
          ${toString tempoOtlpPort} = "tempo_otlp";
          "3200" = "tempo";
          "9095" = "tempo_grpc";
        };

        services.tempo = {
          enable = true;
          settings = {
            server = {
              # Query API stays local: grafana is the only reader.
              http_listen_address = "127.0.0.1";
              http_listen_port = ports.tempo;
              grpc_listen_address = "127.0.0.1";
              grpc_listen_port = ports.tempo_grpc;
            };
            # The one non-local listener; the firewall only lets it in over
            # trusted interfaces (tailscale0, LAN).
            distributor.receivers.otlp.protocols.http.endpoint = "0.0.0.0:${toString tempoOtlpPort}";
            storage.trace = {
              backend = "local";
              wal.path = "/var/tempo/wal";
              local.path = "/var/tempo/blocks";
            };
            metrics_generator = {
              storage = {
                path = "/var/tempo/generator/wal";
                remote_write = [
                  {url = "http://127.0.0.1:${toString ports.prometheus}/api/v1/write";}
                ];
              };
              processor.span_metrics = {
                dimensions = ["host.name"];
                # The default tops out at 16.4s; builds and big substitutions
                # run for minutes, and would all pile into the last bucket.
                histogram_buckets = [0.01 0.05 0.1 0.25 0.5 1 2.5 5 10 30 60 120 300 600 1200 3600];
                # Span names become a label kept for years. Nix names spans
                # after its activities (CamelCase: Build, QueryMissing,
                # SubstitutionGoal, ...), the command (`nix build`,
                # `nix-store`) or the HTTP method, but falls back to free
                # activity text (lowercase prose with store paths), so only
                # the bounded shapes make series. A new traced app adds its
                # span names here.
                filter_policies = [
                  {
                    include = {
                      match_type = "regex";
                      attributes = [
                        {
                          key = "name";
                          value = "^([A-Z][A-Za-z]+|daemon connection|GET|HEAD|POST|PUT|nix(-[a-z]+)?( [a-z-]+)*)$";
                        }
                      ];
                    };
                  }
                ];
              };
            };
            overrides.defaults.metrics_generator.processors = ["span-metrics"];
            usage_report.reporting_enabled = false;
          };
        };

        systemd.tmpfiles.rules = ["d ${cfg.tempo.dataDir} 0700 tempo tempo -"];
        users.users.tempo = {
          isSystemUser = true;
          group = "tempo";
        };
        users.groups.tempo = {};
        systemd.services.tempo = {
          unitConfig.RequiresMountsFor = [cfg.tempo.dataDir];
          serviceConfig = {
            # A static user, so the data dir on another disk keeps its owner.
            DynamicUser = lib.mkForce false;
            User = "tempo";
            Group = "tempo";
            BindPaths = ["${cfg.tempo.dataDir}:/var/tempo"];
          };
        };
      })
    ];
  };
}
