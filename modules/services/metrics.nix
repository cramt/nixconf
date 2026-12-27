# Fleet metrics. The point isn't uptime alerting -- it's keeping a long history
# of what actually ran, so "which services and packages do I never use?" becomes
# a PromQL query instead of a guess. That's why retention is in years and why
# the systemd/process collectors (both off by default upstream) are on.
#
# Push, not pull. Machines aren't always on the home LAN and opening an exporter
# port on a laptop that roams onto untrusted wifi is not on, so nothing is
# scraped across the network: exporters bind to loopback, each host runs
# prometheus in *agent* mode against its own loopback, and the agent
# remote_writes out to the server over the tailnet. That's outbound-only, so
# NAT and firewalls stop mattering and the fleet keeps reporting from anywhere.
# The tailnet is the credential: the write path answers tailnet addresses only
# (myNixOS.tailnet-https), and every node on it is Alex's.
#
# The cost of push is that "was this machine on" is no longer the `up` series --
# every agent scrapes itself, so up==1 whenever it reports at all. Absence *is*
# the signal now: no samples for a host over a window means it was off or
# offline. `absent_over_time(up{instance="saturn"}[1h])` asks it directly.
#
# Known blind spot either way: process-exporter samples /proc on the scrape
# interval, so a binary that runs for ten seconds between scrapes is invisible.
# Answering "did I *ever* run this" properly needs execsnoop/auditd, not polling.
{...}: {
  flake.nixosModules."services.metrics" = {
    config,
    lib,
    ...
  }: let
    cfg = config.myNixOS.services.metrics;
    ports = config.port-selector.ports;
    site = import ../../myLib/site.nix;

    hostName = config.networking.hostName;

    textfileDir = "/run/node-exporter-textfiles";

    runAgent = cfg.exporter.enable && !cfg.server.enable;

    # Fixed rather than port-selector's: agents build the URL from their own
    # config, which can't read the server's port assignments.
    pushPort = 9443;

    # Apps that speak OpenTelemetry push to their own host's prometheus over
    # loopback; agent mode takes OTLP too and forwards it like any scraped
    # sample.
    otlpFlag = "--web.enable-otlp-receiver";

    # Every agent scrapes 127.0.0.1, so without pinning `instance` here every
    # host would report the same target and only be tellable apart by accident.
    localJob = jobName: port: {
      job_name = jobName;
      static_configs = [
        {
          targets = ["127.0.0.1:${toString port}"];
          labels.instance = hostName;
        }
      ];
    };

    # Both the agent and the server scrape these, so a service registers its
    # endpoint once and it lands wherever this host's prometheus runs.
    serviceJobs =
      lib.mapAttrsToList (
        name: job:
          localJob name job.port // {metrics_path = job.path;} // job.extraConfig
      )
      cfg.localJobs;
  in {
    options.myNixOS.services.metrics = {
      exporter = {
        enable = lib.mkEnableOption "myNixOS.services.metrics.exporter";
      };
      localJobs = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            port = lib.mkOption {
              type = lib.types.port;
              description = "Loopback port the endpoint listens on.";
            };
            path = lib.mkOption {
              type = lib.types.str;
              default = "/metrics";
            };
            extraConfig = lib.mkOption {
              type = lib.types.attrs;
              default = {};
              description = "Merged into the scrape_config, e.g. `authorization`.";
            };
          };
        });
        default = {};
        description = ''
          Per-service loopback endpoints, keyed by job name. Set them from the
          service's own module so a disabled service never leaves a dead
          target behind. Inert on hosts with neither an agent nor the server.
        '';
      };
      textfiles = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {};
        example = {insight-driver = "/pool/dev/insight-state/metrics.prom";};
        description = ''
          Prometheus text-format files node_exporter exports, keyed by name.
          Each is symlinked into the textfile collector's directory, so a
          producer writes wherever it already owns, like a user unit's state
          dir. node_exporter runs with ProtectHome, so nothing under /home.
        '';
      };
      otlpMetricsUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        readOnly = true;
        default =
          if runAgent || cfg.server.enable
          then "http://127.0.0.1:${toString ports.prometheus}/api/v1/otlp/v1/metrics"
          else null;
        description = ''
          OTLP/HTTP metrics endpoint of this host's prometheus, null where none
          runs. Point an app's OTLP metrics exporter here; resource attribute
          `service.instance.id` becomes `instance`, so set it to the hostname.
        '';
      };
      server = {
        enable = lib.mkEnableOption "myNixOS.services.metrics.server";
        host = lib.mkOption {
          type = lib.types.str;
          default = "luna";
          description = "Host every agent remote_writes to over the tailnet.";
        };
        pushAuthority = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          default = "${cfg.server.host}.${site.tailnet_domain}:${toString pushPort}";
          description = ''
            host:port the agents write to, which is also the `host` label
            caddy's per-vhost metrics give that traffic.
          '';
        };
        dataDir = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/pool/prometheus";
          description = ''
            Where the TSDB actually lives. Prometheus' stateDir is always a bare
            name under /var/lib, so pointing it at a big disk has to be a bind
            mount; null leaves it on the root filesystem.
          '';
        };
        dataDirDepends = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          example = ["/pool"];
          description = ''
            Mount points the bind source sits on, so the bind is ordered after
            them. Stated rather than derived from config.fileSystems, because
            reading that while defining a member of it is infinite recursion.
          '';
        };
        scrapeInterval = lib.mkOption {
          type = lib.types.str;
          default = "60s";
          description = ''
            Usage questions resolve over weeks, so this trades resolution for
            years of history -- at 60s the fleet writes roughly 75MB/day.
          '';
        };
        retentionTime = lib.mkOption {
          type = lib.types.str;
          default = "2y";
          description = "How long to keep samples. Way past prometheus' 15d default on purpose.";
        };
        retentionSize = lib.mkOption {
          type = lib.types.str;
          default = "200GB";
          description = ''
            Hard cap on the TSDB. Whichever of this and retentionTime bites
            first wins.
          '';
        };
      };
    };

    config = lib.mkMerge [
      {
        # Pinned rather than hash-assigned purely so they're the familiar
        # numbers when curl-ing an exporter by hand; nothing binds off-host.
        port-selector.set-ports = {
          "9100" = "node_exporter";
          "9256" = "process_exporter";
          "9090" = "prometheus";
        };
      }

      (lib.mkIf cfg.exporter.enable {
        services.prometheus.exporters.node = {
          enable = true;
          port = ports.node_exporter;
          # Loopback only: these endpoints are unauthenticated and describe the
          # machine in detail. Nothing off-host ever needs to reach them.
          listenAddress = "127.0.0.1";
          # systemd: which units are loaded/active/failed, and for how long --
          # the direct answer to "is this service enabled but never used".
          # logind: seats and sessions, i.e. was a human actually at the machine.
          # processes: kernel-level process/thread counts, cheap context for the
          # per-binary detail process-exporter provides.
          # drm: amdgpu busy % and VRAM. Temp and power already come from the
          # default hwmon collector, so AMD needs no exporter of its own (nvidia
          # does, see hardware/nvidia.nix). Other drivers it silently skips.
          enabledCollectors =
            ["systemd" "logind" "processes" "drm"]
            ++ lib.optional (cfg.textfiles != {}) "textfile";
          extraFlags =
            ["--collector.systemd.enable-restarts-metrics"]
            ++ lib.optional (cfg.textfiles != {}) "--collector.textfile.directory=${textfileDir}";
        };
        systemd.tmpfiles.rules =
          lib.optional (cfg.textfiles != {}) "d ${textfileDir} 0755 root root -"
          ++ lib.mapAttrsToList (name: path: "L+ ${textfileDir}/${name}.prom - - - - ${path}") cfg.textfiles;

        services.prometheus.exporters.process = {
          enable = true;
          port = ports.process_exporter;
          listenAddress = "127.0.0.1";
          # Group every process by its executable's basename. Cardinality is
          # bounded by the set of distinct binaries that run (a few hundred on a
          # desktop), and the basename is what maps back to a package in the
          # config. Grouping per-PID instead would be unbounded.
          #
          # {{.ExeBase}} is basename(argv[0]), and chromium/electron children
          # and zen's content processes rewrite argv[0] into their whole
          # command line -- so the "basename" lands mid-argument, e.g. inside
          # flaresolverr's --user-data-dir=/tmp/tmpXXXXXXXX. Every launch was a
          # fresh series (~600 on luna in a month). Those two families are
          # named by the first token of the command line instead; everything
          # else keeps ExeBase, whose argv[0] is what makes npm-launched MCP
          # servers and electron's app.asar tellable apart at all.
          settings.process_names = [
            {
              name = "{{.Matches.exe}}";
              cmdline = [''^(?:\S*/)?(?P<exe>[^\s/]+) .*(--type=|-contentproc )''];
            }
            {
              name = "{{.ExeBase}}";
              cmdline = [".+"];
            }
          ];
        };
      })

      (lib.mkIf runAgent {
        services.prometheus = {
          enable = true;
          enableAgentMode = true;
          extraFlags = [otlpFlag];
          port = ports.prometheus;
          listenAddress = "127.0.0.1";
          globalConfig.scrape_interval = cfg.server.scrapeInterval;
          scrapeConfigs =
            [
              (localJob "node" ports.node_exporter)
              (localJob "process" ports.process_exporter)
            ]
            ++ serviceJobs;
          remoteWrite = [
            {url = "https://${cfg.server.pushAuthority}/api/v1/write";}
          ];
        };
      })

      (lib.mkIf cfg.server.enable {
        assertions = [
          {
            assertion = cfg.server.host == hostName;
            message = "myNixOS.services.metrics.server is enabled on ${hostName}, but server.host sends every agent to ${cfg.server.host}.";
          }
        ];

        services.prometheus = {
          enable = true;
          port = ports.prometheus;
          # Caddy's tailnet vhost is the only way in from off-host.
          listenAddress = "127.0.0.1";
          globalConfig.scrape_interval = cfg.server.scrapeInterval;
          retentionTime = cfg.server.retentionTime;
          extraFlags = [
            # The receiving half of the push design; off by default.
            "--web.enable-remote-write-receiver"
            otlpFlag
            # The NixOS module only wires up retention.time, and a time-only
            # bound has no idea how big the fleet's cardinality is.
            "--storage.tsdb.retention.size=${cfg.server.retentionSize}"
          ];
          # The server has no agent, so it scrapes its own loopback exporters
          # directly rather than pushing to itself.
          scrapeConfigs =
            [
              (localJob "node" ports.node_exporter)
              (localJob "process" ports.process_exporter)
              # TSDB size and ingest rate: the cost side of keeping years of it.
              (localJob "prometheus" ports.prometheus)
            ]
            ++ serviceJobs;
        };

        # luna ran pinned at 800 MHz (peaking ~52C) until the 2026-12-09
        # governor fix; from then every loaded hour sat at the 100C Tjmax,
        # throttling ~300 times a second, and nothing said so until btrfs
        # started aborting transactions.
        myNixOS.services.alerts.alertRules.hardware = [
          {
            alert = "CpuAtTjmax";
            expr = ''max by (instance) (node_hwmon_temp_celsius{chip=~".*coretemp.*"}) >= 95'';
            "for" = "10m";
            annotations = {
              summary = "{{ $labels.instance }} CPU has been at {{ $value }}C for 10 minutes";
              description = "Cooling isn't keeping up: check the fan/pump and paste before it starts corrupting things.";
            };
          }
          {
            alert = "CpuThermalThrottling";
            expr = "sum by (instance) (rate(node_cpu_package_throttles_total[5m])) > 1";
            "for" = "15m";
            annotations.summary = "{{ $labels.instance }} is thermally throttling ({{ $value | humanize }}/s)";
          }
        ];

        # A bind mount fails outright if its source is missing, and systemd only
        # ever creates the target -- so without this the mount fails, prometheus'
        # StateDirectory= silently recreates /var/lib/prometheus2 on the root
        # disk, and the TSDB lands exactly where dataDir exists to keep it from.
        # Activation runs tmpfiles before it starts new units, so this closes the
        # gap on switch; /pool/pgsql and /pool/t3code got theirs by hand.
        systemd.tmpfiles.rules = lib.mkIf (cfg.server.dataDir != null) [
          "d ${cfg.server.dataDir} 0700 prometheus prometheus -"
        ];

        fileSystems = lib.mkIf (cfg.server.dataDir != null) {
          "/var/lib/${config.services.prometheus.stateDir}" = {
            device = cfg.server.dataDir;
            fsType = "none";
            options = ["bind"];
            depends = cfg.server.dataDirDepends;
          };
        };

        # The agents' write path, and prometheus' UI for anyone on the tailnet.
        port-selector.set-ports.${toString pushPort} = "metrics-push";
        myNixOS.tailnet-https.ports.${toString pushPort} = ''
          reverse_proxy localhost:${toString ports.prometheus}
        '';
      })
    ];
  };
}
