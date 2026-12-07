# Fleet traces, today just Determinate Nix's: every build, substitution and
# daemon call as spans, stitched across ssh-ng:// remote builds and binary
# cache requests by W3C trace context. Same shape as services.metrics: luna
# stores them (Tempo, read through grafana), every other host pushes.
#
# Nix exports synchronously on its batch thread and flushes for up to 5s when
# every `nix` process exits, so pointing it at luna directly would stall every
# command on a host that can't reach luna. Each host instead runs a collector
# on loopback that accepts instantly and queues/retries towards luna over the
# tailnet (tailscale0 is trusted, so no credential). luna's own nix talks to
# Tempo on loopback, like its prometheus.
{...}: let
  site = import ../../myLib/site.nix;
  # Pinned, not hashed: agents dial luna's port without seeing luna's config.
  otlpPort = 4318;
in {
  flake.nixosModules."services.tracing" = {
    config,
    lib,
    ...
  }: let
    cfg = config.myNixOS.services.tracing;
    ports = config.port-selector.ports;
    hostName = config.networking.hostName;
  in {
    options.myNixOS.services.tracing = {
      agent.enable = lib.mkEnableOption "myNixOS.services.tracing.agent";
      server = {
        enable = lib.mkEnableOption "myNixOS.services.tracing.server";
        host = lib.mkOption {
          type = lib.types.str;
          default = "luna";
          description = "Host the agents forward to over the tailnet.";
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
          if cfg.agent.enable || cfg.server.enable
          then "http://127.0.0.1:${toString otlpPort}"
          else null;
        description = ''
          OTLP/HTTP base URL (no /v1/traces) of this host's trace sink: the
          local agent, or Tempo itself on the server. Null where neither runs.
        '';
      };
    };

    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = !(cfg.agent.enable && cfg.server.enable);
            message = "myNixOS.services.tracing: the server already takes OTLP on ${toString otlpPort}, so it runs no agent.";
          }
        ];
      }

      (lib.mkIf (cfg.otlpEndpoint != null) {
        # opentelemetry-cpp (nix) and most SDKs merge this into the resource,
        # so spans say which host they came from without a contrib collector.
        environment.variables.OTEL_RESOURCE_ATTRIBUTES = "host.name=${hostName}";
        systemd.services.nix-daemon.environment.OTEL_RESOURCE_ATTRIBUTES = "host.name=${hostName}";
      })

      (lib.mkIf cfg.agent.enable {
        port-selector.set-ports.${toString otlpPort} = "otlp_http";
        services.opentelemetry-collector = {
          enable = true;
          settings = {
            receivers.otlp.protocols.http.endpoint = "127.0.0.1:${toString otlpPort}";
            processors.batch = {};
            exporters.otlphttp = {
              endpoint = "http://${cfg.server.host}.${site.tailnet_domain}:${toString otlpPort}";
              # Hosts roam off the tailnet and luna reboots; an hour of retries
              # covers both, and the queue drops the oldest past its cap.
              retry_on_failure.max_elapsed_time = "1h";
              sending_queue.queue_size = 1000;
            };
            service = {
              pipelines.traces = {
                receivers = ["otlp"];
                processors = ["batch"];
                exporters = ["otlphttp"];
              };
              # Its own metrics would bind :8888 on every host for nothing.
              telemetry.metrics.level = "none";
            };
          };
        };
      })

      (lib.mkIf cfg.server.enable {
        port-selector.set-ports = {
          ${toString otlpPort} = "tempo_otlp";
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
            distributor.receivers.otlp.protocols.http.endpoint = "0.0.0.0:${toString otlpPort}";
            storage.trace = {
              backend = "local";
              wal.path = "/var/tempo/wal";
              local.path = "/var/tempo/blocks";
            };
            usage_report.reporting_enabled = false;
          };
        };

        systemd.tmpfiles.rules = ["d ${cfg.server.dataDir} 0700 tempo tempo -"];
        users.users.tempo = {
          isSystemUser = true;
          group = "tempo";
        };
        users.groups.tempo = {};
        systemd.services.tempo = {
          unitConfig.RequiresMountsFor = [cfg.server.dataDir];
          serviceConfig = {
            # A static user, so the data dir on another disk keeps its owner.
            DynamicUser = lib.mkForce false;
            User = "tempo";
            Group = "tempo";
            BindPaths = ["${cfg.server.dataDir}:/var/tempo"];
          };
        };
      })
    ];
  };
}
