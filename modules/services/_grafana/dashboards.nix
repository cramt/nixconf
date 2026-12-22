# Dashboards as Nix rather than exported JSON: the panels share a handful of
# shapes, and a typo'd field fails eval instead of rendering an
# empty panel. Grafana only sees the toJSON output, read-only.
{
  lib,
  domain,
  # myNixOS.services.metrics.server.pushAuthority
  metricsPush,
  # insight-driver's options: the quota thresholds its tasks are scheduled on.
  gate,
}: let
  # No datasource on panels or targets: they fall back to the default, the one
  # provisioned prometheus. Pinning it by uid is what grafana#110740 breaks.

  target = refId: {
    expr,
    legend ? "",
    instant ? false,
    format ? "time_series",
  }: {
    inherit refId expr instant format;
    legendFormat = legend;
    range = !instant;
  };

  # Panels are written without positions; `layout` flows them left to right
  # across Grafana's 24-column grid and wraps, so reordering is just moving a
  # line.
  panel = type: {
    title,
    queries,
    w ? 12,
    h ? 8,
    unit ? "short",
    description ? "",
    min ? null,
    max ? null,
    options ? {},
    fieldConfig ? {},
    transformations ? [],
    # Overrides the dashboard range for this panel alone, e.g. "14d".
    timeFrom ? null,
  }: {
    inherit type title description w h options transformations;
    ${if timeFrom != null then "timeFrom" else null} = timeFrom;
    targets = lib.imap0 (i: target (builtins.elemAt ["A" "B" "C" "D" "E" "F"] i)) queries;
    fieldConfig = lib.recursiveUpdate {
      defaults = {inherit unit;} // lib.optionalAttrs (min != null) {inherit min;} // lib.optionalAttrs (max != null) {inherit max;};
      overrides = [];
    } fieldConfig;
  };

  timeseries = args: panel "timeseries" (args // {
    options = lib.recursiveUpdate {
      legend = {
        displayMode = "list";
        placement = "bottom";
      };
      tooltip.mode = "multi";
    } (args.options or {});
  });

  stat = args: panel "stat" ({h = 4; w = 6;} // args // {
    options = lib.recursiveUpdate {
      reduceOptions.calcs = ["lastNotNull"];
      colorMode = "value";
      graphMode = "none";
      textMode = "value_and_name";
    } (args.options or {});
  });

  bars = args: panel "bargauge" ({h = 10;} // args // {
    options = lib.recursiveUpdate {
      displayMode = "basic";
      orientation = "horizontal";
      reduceOptions.calcs = ["lastNotNull"];
      showUnfilled = true;
      valueMode = "text";
    } (args.options or {});
  });

  # Plumbing labels every cliproxy/prometheus series carries; never worth a
  # table column.
  hiddenColumns = lib.genAttrs ["Time" "__name__" "job" "plugin_id" "auth_index" "provider"] (_: true);

  # Instant queries as one sortable table, labels as columns. Table format plus
  # merge rather than labelsToFields: the latter leaves one frame per series,
  # which grafana renders as a single row and a frame picker.
  table = args @ {
    sortBy ? null,
    sortDesc ? true,
    rename ? {},
    ...
  }:
    panel "table" ({h = 12;} // (removeAttrs args ["sortBy" "sortDesc" "rename"]) // {
      queries = map (q: q // {instant = true; format = "table";}) args.queries;
      transformations = [
        {
          id = "merge";
          options = {};
        }
        {
          id = "organize";
          options = {
            excludeByName = hiddenColumns;
            renameByName = rename;
          };
        }
      ];
      options = lib.optionalAttrs (sortBy != null) {
        sortBy = [
          {
            displayName = sortBy;
            desc = sortDesc;
          }
        ];
      };
    });

  # An account's 7-day surplus over even pace, and the account reset-first
  # routing spends next. Kept in step with the fork's quota gate
  # (cramt/t3code apps/server/src/fork/quota/quotaVerdict.ts).
  surplus = ''cliproxy_quota_remaining_ratio{window="seven_day"} - (cliproxy_quota_reset_timestamp_seconds{window="seven_day"} - time()) / 604800'';
  spentNext = ''bottomk(1, cliproxy_quota_reset_timestamp_seconds{window="seven_day"} and on(email) (cliproxy_quota_remaining_ratio{window="seven_day"} > 0.05))'';

  # A threshold drawn as a dashed line next to the value it gates.
  threshold = name: {
    matcher = {
      id = "byName";
      options = name;
    };
    properties = [
      {
        id = "custom.lineStyle";
        value = {
          fill = "dash";
          dash = [10 10];
        };
      }
      {
        id = "color";
        value = {
          mode = "fixed";
          fixedColor = "red";
        };
      }
    ];
  };

  text = content: {
    type = "text";
    title = "";
    w = 24;
    h = 3;
    options = {
      mode = "markdown";
      inherit content;
    };
  };

  layout = panels:
    (lib.foldl' (acc: p: let
      wraps = acc.x + p.w > 24;
      x = if wraps then 0 else acc.x;
      y = if wraps then acc.y + acc.rowH else acc.y;
      rowH = if wraps then p.h else lib.max acc.rowH p.h;
    in {
      x = x + p.w;
      inherit y rowH;
      id = acc.id + 1;
      out = acc.out ++ [
        ((removeAttrs p ["w" "h"]) // {
          inherit (acc) id;
          gridPos = {
            inherit x y;
            inherit (p) w h;
          };
        })
      ];
    }) {
      x = 0;
      y = 0;
      rowH = 0;
      id = 1;
      out = [];
    }
    panels).out;

  dashboard = {
    uid,
    title,
    time ? "now-24h",
    refresh ? "1m",
    panels,
  }: {
    inherit uid title refresh;
    schemaVersion = 39;
    editable = false;
    tags = ["nixconf"];
    timezone = "browser";
    time = {
      from = time;
      to = "now";
    };
    panels = layout panels;
  };

  # Exclude veth/bridge noise; what's left is each host's real NICs.
  physicalNic = ''device!~"lo|veth.*|docker.*|br-.*|virbr.*|tailscale.*|wg.*"'';
  # Bind mounts and subvolumes of one device otherwise each show up as a row.
  realFs = ''fstype!~"tmpfs|ramfs|overlay|squashfs|fuse.*|vfat|nsfs", mountpoint!~"/nix/store|/var/lib/.*"'';
  # remote_write from every agent lands on the push vhost, so it dwarfs real
  # traffic. metrics.<domain> was that vhost before the push moved to the
  # tailnet, and stays excluded for the history.
  # Backslashes doubled again: a PromQL string literal unescapes once more.
  promRegex = s: lib.replaceStrings ["\\"] ["\\\\"] (lib.escapeRegex s);
  realVhost = ''host!~"${promRegex "metrics.${domain}"}|${promRegex metricsPush}"'';

  # One query over every GPU vendor, each series labelled `gpu`: nvidia from
  # nvidia_gpu_exporter, amdgpu from node_exporter's drm and hwmon collectors,
  # intel from the intel_gpu_top bridge in hardware/intel-gpu.nix. Labelled
  # rather than merged per host so an Optimus laptop (ganymede) shows both
  # cards instead of `or` hiding one. Expressions must already be aggregated
  # down to `instance` (plus whatever the legend adds).
  gpuSeries = vendors:
    lib.concatStringsSep " or " (lib.mapAttrsToList (gpu: expr: ''label_replace(${expr}, "gpu", "${gpu}", "", "")'') vendors);
  gpuQuery = vendors: [
    {
      expr = gpuSeries vendors;
      legend = "{{instance}} {{gpu}}";
    }
  ];
  # hwmon names chips by PCI path, so amdgpu's sensors are picked out by
  # joining on chip_name.
  amdgpuHwmon = metric: ''${metric} * on (instance, chip) group_left node_hwmon_chip_names{chip_name="amdgpu"}'';
in {
  fleet = dashboard {
    uid = "fleet";
    title = "Fleet";
    time = "now-7d";
    panels = [
      (text ''
        Agents push to luna, so a host's `up` is 1 whenever it reports at all. **Missing data means the host was off.**
        ganymede, eros and mercury don't appear until they have `/etc/opnix-token`.
      '')
      (bars {
        title = "Last seen";
        description = "How long since each host last pushed a sample. Looks back 30 days.";
        unit = "s";
        w = 8;
        h = 7;
        queries = [
          {
            expr = ''time() - max by (instance) (max_over_time(timestamp(up{job="node"})[30d:1m]))'';
            legend = "{{instance}}";
            instant = true;
          }
        ];
        options.displayMode = "lcd";
      })
      (bars {
        title = "Hours online in range";
        unit = "h";
        w = 8;
        h = 7;
        queries = [
          {
            expr = ''count_over_time(up{job="node"}[$__range:5m]) / 12'';
            legend = "{{instance}}";
            instant = true;
          }
        ];
      })
      (bars {
        title = "Filesystem used";
        unit = "percent";
        min = 0;
        max = 100;
        w = 8;
        h = 7;
        queries = [
          {
            expr = "100 * (1 - node_filesystem_avail_bytes{${realFs}} / node_filesystem_size_bytes{${realFs}})";
            legend = "{{instance}} {{mountpoint}}";
            instant = true;
          }
        ];
        options.displayMode = "gradient";
        fieldConfig.defaults.thresholds = {
          mode = "absolute";
          steps = [
            {
              color = "green";
              value = null;
            }
            {
              color = "orange";
              value = 80;
            }
            {
              color = "red";
              value = 95;
            }
          ];
        };
      })
      (timeseries {
        title = "CPU busy";
        unit = "percent";
        min = 0;
        max = 100;
        queries = [
          {
            expr = ''100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[$__rate_interval])))'';
            legend = "{{instance}}";
          }
        ];
      })
      (timeseries {
        title = "Memory used";
        unit = "percent";
        min = 0;
        max = 100;
        queries = [
          {
            expr = "100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)";
            legend = "{{instance}}";
          }
        ];
      })
      (timeseries {
        title = "Load (1m)";
        queries = [
          {
            expr = "node_load1";
            legend = "{{instance}}";
          }
        ];
      })
      (timeseries {
        title = "Network";
        description = "Receive above the axis, transmit below.";
        unit = "Bps";
        queries = [
          {
            expr = "sum by (instance) (rate(node_network_receive_bytes_total{${physicalNic}}[$__rate_interval]))";
            legend = "{{instance}} rx";
          }
          {
            expr = "-sum by (instance) (rate(node_network_transmit_bytes_total{${physicalNic}}[$__rate_interval]))";
            legend = "{{instance}} tx";
          }
        ];
      })
      (timeseries {
        title = "GPU busy";
        description = "Intel is its busiest engine. The Pi's vc4 doesn't report.";
        unit = "percent";
        min = 0;
        max = 100;
        queries = gpuQuery {
          nvidia = "100 * max by (instance) (nvidia_smi_utilization_gpu_ratio)";
          amd = "max by (instance) (node_drm_gpu_busy_percent)";
          intel = "100 * max by (instance) (intel_gpu_engine_busy_ratio)";
        };
      })
      (timeseries {
        title = "VRAM used";
        description = "Intel iGPUs carve theirs out of system RAM, so they aren't here.";
        unit = "percent";
        min = 0;
        max = 100;
        queries = gpuQuery {
          nvidia = "100 * sum by (instance) (nvidia_smi_memory_used_bytes) / sum by (instance) (nvidia_smi_memory_total_bytes)";
          amd = "100 * sum by (instance) (node_drm_memory_vram_used_bytes) / sum by (instance) (node_drm_memory_vram_size_bytes)";
        };
      })
      (timeseries {
        title = "GPU temperature";
        description = "Edge temperature on AMD (hwmon temp1); junction runs hotter.";
        unit = "celsius";
        queries = gpuQuery {
          nvidia = "max by (instance) (nvidia_smi_temperature_gpu)";
          amd = "max by (instance) (${amdgpuHwmon ''node_hwmon_temp_celsius{sensor="temp1"}''})";
        };
      })
      (timeseries {
        title = "GPU power";
        unit = "watt";
        min = 0;
        queries = gpuQuery {
          nvidia = "sum by (instance) (nvidia_smi_power_draw_watts)";
          # Older amdgpu exposes power1_average, newer power1_input; max picks
          # whichever this kernel has without double counting.
          amd = "max by (instance) (${amdgpuHwmon ''max by (instance, chip, sensor) ({__name__=~"node_hwmon_power_(average_)?watt"})''})";
          intel = ''sum by (instance) (intel_gpu_power_watts{domain="gpu"})'';
        };
      })
      (timeseries {
        title = "GPU core clock";
        unit = "hertz";
        min = 0;
        queries = gpuQuery {
          nvidia = "max by (instance) (nvidia_smi_clocks_current_graphics_clock_hz)";
          amd = ''1e6 * max by (instance) (${amdgpuHwmon ''node_hwmon_freq_freq_mhz{sensor="sclk"}''})'';
          intel = ''max by (instance) (intel_gpu_frequency_hertz{kind="actual"})'';
        };
      })
      (timeseries {
        title = "GPU fan";
        description = "Share of max RPM on AMD, so zero-RPM idle reads 0. NVIDIA reports its target speed.";
        unit = "percent";
        min = 0;
        max = 100;
        queries = gpuQuery {
          nvidia = "100 * max by (instance) (nvidia_smi_fan_speed_ratio)";
          amd = "100 * max by (instance) (${amdgpuHwmon "(node_hwmon_fan_rpm / node_hwmon_fan_max_rpm)"})";
        };
      })
      (timeseries {
        title = "Video engines";
        description = "Hardware encode/decode: NVENC/NVDEC on NVIDIA, QuickSync's video and video-enhance engines on Intel. AMD's VCN isn't exposed.";
        unit = "percent";
        min = 0;
        max = 100;
        w = 24;
        queries = [
          {
            expr = gpuSeries {
              nvidia = ''label_replace(100 * max by (instance) (nvidia_smi_utilization_encoder_ratio), "engine", "encode", "", "") or label_replace(100 * max by (instance) (nvidia_smi_utilization_decoder_ratio), "engine", "decode", "", "")'';
              intel = ''100 * max by (instance, engine) (intel_gpu_engine_busy_ratio{engine=~"video.*"})'';
            };
            legend = "{{instance}} {{gpu}} {{engine}}";
          }
        ];
      })
    ];
  };

  # The reason the metrics stack exists: evidence for pruning nixconf.
  # Span metrics Tempo's metrics-generator derives from Determinate Nix's
  # traces (services/otel.nix): the CLI as service "nix", builds and
  # substitutions mostly in the daemon as "nix-daemon".
  nix = let
    calls = span: extra: ''traces_spanmetrics_calls_total{service=~"nix|nix-daemon", span_name=~"${span}"${extra}}'';
    rate = span: ''sum by (host_name) (rate(${calls span ""}[$__rate_interval]))'';
    quantile = q: span: ''histogram_quantile(${q}, sum by (host_name, le) (rate(traces_spanmetrics_latency_bucket{service=~"nix|nix-daemon", span_name=~"${span}"}[$__rate_interval])))'';
    errors = ''status_code="STATUS_CODE_ERROR"'';
  in
    dashboard {
      uid = "nix";
      title = "Nix";
      time = "now-7d";
      panels = [
        (text ''
          What Determinate Nix did on each host: builds, substitutions, downloads, and which `nix` commands ran. Span metrics derived from traces, so data only starts at the first deploy with `services.otel`.
          For a single slow build, open **Explore → Tempo** and search `{resource.host.name="<host>" && name="Build"}`.
        '')
        (stat {
          title = "Builds in range";
          queries = [{expr = ''sum(increase(${calls "Build" ""}[$__range]))''; instant = true;}];
        })
        (stat {
          title = "Substitutions in range";
          queries = [{expr = ''sum(increase(${calls "Substitute" ""}[$__range]))''; instant = true;}];
        })
        (stat {
          title = "Failed builds in range";
          queries = [{expr = ''sum(increase(${calls "Build" ", ${errors}"}[$__range])) or vector(0)''; instant = true;}];
        })
        (stat {
          title = "Commands in range";
          queries = [{expr = ''sum(increase(${calls "nix.*" ""}[$__range]))''; instant = true;}];
        })
        (timeseries {
          title = "Builds per minute";
          description = "Local and offloaded builds, attributed to the host that asked for them.";
          unit = "short";
          queries = [{expr = "60 * ${rate "Build"}"; legend = "{{host_name}}";}];
        })
        (timeseries {
          title = "Substitutions per minute";
          unit = "short";
          queries = [{expr = "60 * ${rate "Substitute"}"; legend = "{{host_name}}";}];
        })
        (timeseries {
          title = "Build duration p50 / p95";
          unit = "s";
          queries = [
            {expr = quantile "0.5" "Build"; legend = "p50 {{host_name}}";}
            {expr = quantile "0.95" "Build"; legend = "p95 {{host_name}}";}
          ];
        })
        (timeseries {
          title = "Substitution duration p95";
          unit = "s";
          queries = [{expr = quantile "0.95" "Substitute"; legend = "{{host_name}}";}];
        })
        (bars {
          title = "Commands run";
          description = "Root span per invocation: `nix <subcommand>`, or the legacy tool (`nix-store`, `nix-env`).";
          w = 12;
          queries = [
            {
              expr = ''sort_desc(sum by (span_name) (increase(${calls "nix.*" ""}[$__range])))'';
              legend = "{{span_name}}";
              instant = true;
            }
          ];
        })
        (bars {
          title = "Time spent per activity";
          description = "Summed span time over the range. Nested spans overlap (a Build sits inside Builds and Realise), so the rows don't add up.";
          unit = "s";
          w = 12;
          queries = [
            {
              expr = ''sort_desc(sum by (span_name) (increase(traces_spanmetrics_latency_sum{service=~"nix|nix-daemon", span_name!~"nix.*"}[$__range])))'';
              legend = "{{span_name}}";
              instant = true;
            }
          ];
        })
        (timeseries {
          title = "Errors per minute by activity";
          unit = "short";
          w = 24;
          queries = [
            {
              expr = ''60 * sum by (span_name, host_name) (rate(traces_spanmetrics_calls_total{service=~"nix|nix-daemon", ${errors}}[$__rate_interval]))'';
              legend = "{{host_name}} {{span_name}}";
            }
          ];
        })
      ];
    };

  # triskaidekaphile (the build pool's scheduler) and the deploys it builds:
  # what tk_run_* and deploy_duration_seconds say, one point per run. Each
  # gauge is pushed once at a run's end, so every query takes it over
  # [$__interval]: one point at the run, not a five-minute plateau.
  triskaidekaphile = let
    once = metric: "max_over_time(${metric}[$__interval])";
    runs = ''purpose!="test"'';
    points = {
      defaults.custom = {
        drawStyle = "points";
        pointSize = 8;
      };
    };
    spans = ''service="triskaidekaphile"'';
  in
    dashboard {
      uid = "triskaidekaphile";
      title = "triskaidekaphile";
      time = "now-7d";
      panels = [
        (text ''
          Every `tri build` and `just deploy` builds through triskaidekaphile (iets evaluates, triskaidekaphile builds across the build pool while it evaluates). Each run pushes its numbers when it ends; each deploy pushes its phases, labelled by `builder` (`tri`, or `nix` with `just builder=nix deploy`).
          For one run's jobs, open **Explore → Tempo** and search `{resource.service.name="triskaidekaphile" && name="TkRun"}`. Runs are also kept as JSON in `~/.local/state/triskaidekaphile/runs/` on the machine that ran them.
        '')
        (stat {
          title = "Runs in range";
          queries = [{expr = ''sum(count_over_time(tk_run_duration_seconds{${runs}}[$__range])) or vector(0)''; instant = true;}];
        })
        (stat {
          title = "Failed runs in range";
          queries = [{expr = ''sum(count_over_time(tk_run_duration_seconds{${runs}, ok="false"}[$__range])) or vector(0)''; instant = true;}];
        })
        (stat {
          title = "Deploys in range";
          queries = [{expr = ''sum by (builder) (count_over_time(deploy_duration_seconds{phase="total"}[$__range]))''; legend = "{{builder}}"; instant = true;}];
        })
        (stat {
          title = "Machines that joined mid-run";
          description = "Away when a run started and taken in when they answered.";
          queries = [{expr = ''sum(sum_over_time(tk_run_executors{state="joined"}[$__range])) or vector(0)''; instant = true;}];
        })
        (timeseries {
          title = "Deploy time by builder";
          description = "The whole `just deploy` after the reachability probe: tri's build, then deploy-rs's evaluation, copy and activation.";
          unit = "s";
          fieldConfig = points;
          queries = [{expr = once ''deploy_duration_seconds{phase="total", builder!="selftest", tri_ok!="false"}''; legend = "{{builder}} {{instance}}";}];
        })
        (timeseries {
          title = "Deploy phases";
          unit = "s";
          fieldConfig = points;
          queries = [{expr = once ''deploy_duration_seconds{phase!="total", builder!="selftest", tri_ok!="false"}''; legend = "{{builder}} {{phase}}";}];
        })
        (timeseries {
          title = "Run time";
          description = "From the process's start (evaluation included) to the last output home.";
          unit = "s";
          fieldConfig = points;
          queries = [{expr = once ''tk_run_duration_seconds{${runs}}''; legend = "{{purpose}} {{instance}}";}];
        })
        (timeseries {
          title = "Time before the first job";
          description = "Describing machines, planning, and the evaluation's head start.";
          unit = "s";
          fieldConfig = points;
          queries = [{expr = ''${once ''tk_run_before_jobs_seconds{${runs}}''} + on (instance, cmd, purpose, ok) ${once "tk_run_first_job_seconds"}''; legend = "{{purpose}} {{instance}}";}];
        })
        (timeseries {
          title = "Actual over expected, per kind";
          description = "Summed job time over what the planner expected. 1 is a perfect estimate; above it, jobs ran longer than planned (a slow disk shows up as substitutions far above 1).";
          unit = "short";
          fieldConfig = points;
          queries = [{expr = ''sum by (class) (${once ''tk_run_class_duration_seconds{${runs}}''}) / sum by (class) (${once ''tk_run_class_expected_seconds{${runs}}''})''; legend = "{{class}}";}];
        })
        (timeseries {
          title = "Jobs per run, per kind";
          unit = "short";
          fieldConfig = points;
          queries = [{expr = ''sum by (class) (${once ''tk_run_class_jobs{${runs}}''})''; legend = "{{class}}";}];
        })
        (bars {
          title = "Job time per machine in range";
          description = "Summed job time per executor and kind: where the pool's work went.";
          unit = "s";
          queries = [
            {
              expr = ''sort_desc(sum by (executor, class) (sum_over_time(tk_run_class_duration_seconds{${runs}}[$__range])))'';
              legend = "{{executor}} {{class}}";
              instant = true;
            }
          ];
        })
        (bars {
          title = "Staging time per machine in range";
          description = "Time spent getting inputs onto an executor before its job could start.";
          unit = "s";
          queries = [
            {
              expr = ''sort_desc(sum by (executor) (sum_over_time(tk_run_class_stage_seconds{${runs}}[$__range])))'';
              legend = "{{executor}}";
              instant = true;
            }
          ];
        })
        (timeseries {
          title = "Job duration p50 / p95, per kind";
          description = "From the per-job spans (Tempo's span metrics).";
          unit = "s";
          w = 24;
          queries = [
            {
              expr = ''histogram_quantile(0.5, sum by (span_name, le) (rate(traces_spanmetrics_latency_bucket{${spans}, span_name=~"Tk(Build|Substitute|Fetch|Import|Prefetch)"}[$__rate_interval])))'';
              legend = "p50 {{span_name}}";
            }
            {
              expr = ''histogram_quantile(0.95, sum by (span_name, le) (rate(traces_spanmetrics_latency_bucket{${spans}, span_name=~"Tk(Build|Substitute|Fetch|Import|Prefetch)"}[$__rate_interval])))'';
              legend = "p95 {{span_name}}";
            }
          ];
        })
      ];
    };

  # The home line from inside the house (services/network-probes.nix), next to
  # who was filling it (ingress-shaping's cake qdisc, internet-only bytes).
  network = let
    smokeQuantile = q: ''histogram_quantile(${q}, sum by (instance, host, le) (rate(smokeping_response_duration_seconds_bucket[$__rate_interval])))'';
    shaper = metric: ''rate(node_qdisc_${metric}_total{device=~"ifb-.*", kind="cake"}[$__rate_interval])'';
  in
    dashboard {
      uid = "network";
      title = "Network";
      panels = [
        (text ''
          Pings every second from saturn, luna and mars to the FritzBox and three internet anchors; DNS probed through MagicDNS, dnsmasq and the FritzBox every 15s.
          **Reading a spike:** FritzBox fine but internet bad means the line is full, so check *Internet ingress* for who filled it. FritzBox bad too means the LAN or the router itself.
        '')
        (timeseries {
          title = "Latency p95";
          unit = "s";
          queries = [{expr = smokeQuantile "0.95"; legend = "{{instance}} → {{host}}";}];
        })
        (timeseries {
          title = "Packet loss";
          unit = "percentunit";
          min = 0;
          queries = [
            {
              expr = ''1 - sum by (instance, host) (rate(smokeping_response_duration_seconds_count[$__rate_interval])) / sum by (instance, host) (rate(smokeping_requests_total[$__rate_interval]))'';
              legend = "{{instance}} → {{host}}";
            }
          ];
        })
        (timeseries {
          title = "Internet ingress per host";
          description = "Bytes through each host's cake shaper: internet only, LAN copies excluded. The line is ~2.1 Gbit; each shaper caps its own host at 90% of that, so two hosts together can still overfill it (luna's 1G NIC caps it lower anyway).";
          unit = "bps";
          queries = [{expr = "8 * ${shaper "bytes"}"; legend = "{{instance}}";}];
        })
        (timeseries {
          title = "Shaper drops per second";
          description = "cake dropping to keep its queue short. Steady drops mean that host is at its cap.";
          unit = "short";
          queries = [{expr = shaper "drops"; legend = "{{instance}}";}];
        })
        (timeseries {
          title = "DNS lookup time";
          unit = "s";
          queries = [{expr = ''probe_dns_lookup_time_seconds{job=~"dns-.*"}''; legend = "{{instance}} {{job}}";}];
        })
        (timeseries {
          title = "DNS failures";
          description = "Probes that timed out (5s) or didn't get NOERROR.";
          unit = "short";
          min = 0;
          queries = [{expr = ''1 - probe_success{job=~"dns-.*"}''; legend = "{{instance}} {{job}}";}];
        })
        (timeseries {
          title = "Latency p50 / max bucket";
          description = "p50 is the baseline; the upper bucket shows the worst ping in each interval.";
          unit = "s";
          w = 24;
          queries = [
            {expr = smokeQuantile "0.5"; legend = "p50 {{instance}} → {{host}}";}
            {expr = smokeQuantile "1"; legend = "max {{instance}} → {{host}}";}
          ];
        })
      ];
    };

  usage = dashboard {
    uid = "usage";
    title = "Usage audit";
    time = "now-30d";
    refresh = "";
    panels = [
      (text ''
        Evidence for pruning nixconf. **Blind spots:** process-exporter polls every 60s, so short-lived CLIs (`rg`, `jq`, ...) never show up.
        Interpreted apps group under their runtime (`python3.14`, `node`, `app.asar` for electron). For web services, caddy's per-vhost access logs on luna are the stronger signal.
      '')
      (table {
        title = "Days since each process last ran";
        description = "Only covers the dashboard range. A process that never ran in that range doesn't appear at all.";
        unit = "d";
        w = 12;
        h = 16;
        sortBy = "Days since";
        rename.Value = "Days since";
        queries = [
          {
            expr = "(time() - max by (instance, groupname) (max_over_time(timestamp(namedprocess_namegroup_num_procs > 0)[$__range:1h]))) / 86400";
          }
        ];
      })
      (bars {
        title = "CPU-hours by process";
        # The 1h subquery halves a 30d load (~10s to ~5s on luna) over ~5.7k
        # groups, and keeps the same ranking; it only drops each session's
        # final partial hour, reading 5-10% low.
        description = "Sampled hourly, so totals read 5-10% low. The ranking is accurate.";
        unit = "h";
        w = 12;
        h = 16;
        queries = [
          {
            expr = "topk(30, sum by (instance, groupname) (increase(namedprocess_namegroup_cpu_seconds_total[$__range:1h]))) / 3600";
            legend = "{{instance}} {{groupname}}";
            instant = true;
          }
        ];
      })
      (bars {
        title = "Requests by vhost";
        description = "Includes the constant background of scanners that hits every public vhost. Low numbers here don't mean nobody uses it.";
        w = 12;
        h = 12;
        queries = [
          {
            expr = "sort_desc(sum by (host) (increase(caddy_http_requests_total{${realVhost}}[$__range])))";
            legend = "{{host}}";
            instant = true;
          }
        ];
      })
      (bars {
        title = "Resident memory now";
        unit = "bytes";
        w = 12;
        h = 12;
        queries = [
          {
            expr = ''topk(20, sum by (instance, groupname) (namedprocess_namegroup_memory_bytes{memtype="resident"}))'';
            legend = "{{instance}} {{groupname}}";
            instant = true;
          }
        ];
      })
    ];
  };

  luna = dashboard {
    uid = "luna";
    title = "luna services";
    panels = [
      (stat {
        title = "Arr health issues";
        description = "Open warnings in each app's System > Status page.";
        queries = [
          {
            expr = ''label_replace(sum by (job) ({__name__=~"(sonarr|radarr|prowlarr|bazarr)_system_health_issues"}), "app", "$1", "job", "exportarr-(.*)")'';
            legend = "{{app}}";
          }
        ];
        w = 8;
        fieldConfig.defaults.thresholds = {
          mode = "absolute";
          steps = [
            {
              color = "green";
              value = null;
            }
            {
              color = "orange";
              value = 1;
            }
          ];
        };
      })
      (stat {
        title = "Missing";
        queries = [
          {
            expr = "sum(sonarr_episode_missing_total)";
            legend = "episodes";
          }
          {
            expr = "sum(radarr_movie_missing_total)";
            legend = "movies";
          }
          {
            expr = "sum(bazarr_subtitles_missing_total)";
            legend = "subtitles";
          }
        ];
        w = 8;
      })
      (stat {
        title = "Indexers";
        queries = [
          {
            expr = "sum(prowlarr_indexer_enabled_total)";
            legend = "enabled";
          }
          {
            expr = "sum(prowlarr_indexer_unavailable)";
            legend = "unavailable";
          }
        ];
        w = 8;
        fieldConfig.overrides = [
          {
            matcher = {
              id = "byName";
              options = "unavailable";
            };
            properties = [
              {
                id = "thresholds";
                value = {
                  mode = "absolute";
                  steps = [
                    {
                      color = "green";
                      value = null;
                    }
                    {
                      color = "orange";
                      value = 1;
                    }
                  ];
                };
              }
            ];
          }
        ];
      })
      (timeseries {
        title = "GPU utilisation";
        description = "Encoder/decoder busy means Jellyfin is transcoding on NVENC.";
        unit = "percentunit";
        min = 0;
        max = 1;
        queries = [
          {
            expr = "nvidia_smi_utilization_gpu_ratio";
            legend = "gpu";
          }
          {
            expr = "nvidia_smi_utilization_encoder_ratio";
            legend = "encoder";
          }
          {
            expr = "nvidia_smi_utilization_decoder_ratio";
            legend = "decoder";
          }
        ];
      })
      (timeseries {
        title = "GPU memory, temperature, power";
        queries = [
          {
            expr = "nvidia_smi_memory_used_bytes / nvidia_smi_memory_total_bytes * 100";
            legend = "vram %";
          }
          {
            expr = "nvidia_smi_temperature_gpu";
            legend = "°C";
          }
          {
            expr = "nvidia_smi_power_draw_watts";
            legend = "W";
          }
        ];
      })
      (timeseries {
        title = "Requests by vhost";
        unit = "reqps";
        queries = [
          {
            expr = "sum by (host) (rate(caddy_http_requests_total{${realVhost}}[$__rate_interval]))";
            legend = "{{host}}";
          }
        ];
      })
      (timeseries {
        title = "5xx by vhost";
        unit = "reqps";
        queries = [
          {
            expr = ''sum by (host) (rate(caddy_http_request_duration_seconds_count{code=~"5..", ${realVhost}}[$__rate_interval]))'';
            legend = "{{host}}";
          }
        ];
      })
      (timeseries {
        title = "p95 response time by vhost";
        description = "Long-lived streams (jellyfin playback, t3 websockets) inflate this. Compare a vhost against itself over time.";
        unit = "s";
        queries = [
          {
            expr = "histogram_quantile(0.95, sum by (host, le) (rate(caddy_http_request_duration_seconds_bucket{${realVhost}}[$__rate_interval])))";
            legend = "{{host}}";
          }
        ];
      })
      (timeseries {
        title = "Arr root folder free space";
        unit = "bytes";
        queries = [
          {
            expr = ''{__name__=~"(sonarr|radarr)_rootfolder_freespace_bytes"}'';
            legend = "{{path}}";
          }
        ];
      })
    ];
  };

  claude = let
    # Anthropic's reset time wobbles by a second between polls (21:59:59 vs
    # 22:00:00); unrounded, every wobble would split a window into two bars.
    # Grafana's date units want milliseconds.
    resetAtMs = selector: "round(cliproxy_quota_reset_timestamp_seconds${selector} / 60) * 60 * 1000";

    byName = name: properties: {
      matcher = {
        id = "byName";
        options = name;
      };
      inherit properties;
    };

    windowNames = {
      id = "mappings";
      value = [
        {
          type = "value";
          options = {
            five_hour.text = "5-hour";
            seven_day.text = "7-day";
          };
        }
      ];
    };

    remainingThresholds = {
      mode = "absolute";
      steps = [
        {
          color = "red";
          value = null;
        }
        {
          color = "orange";
          value = 0.2;
        }
        {
          color = "green";
          value = 0.5;
        }
      ];
    };

    # Every sample within one quota window carries the same reset time, so a
    # state timeline over it draws each window as one bar, open to reset.
    windowTimeline = {
      title,
      window,
      timeFrom,
      format,
    }:
      panel "state-timeline" {
        inherit title timeFrom;
        description = "One bar per quota window, labelled with when it resets. Bars that end together compete for the same days.";
        w = 24;
        h = 6;
        unit = "time:${format}";
        queries = [
          {
            expr = resetAtMs ''{window="${window}"}'';
            legend = "{{email}}";
          }
        ];
        options = {
          mergeValues = true;
          showValue = "always";
          alignValue = "left";
          rowHeight = 0.8;
          legend.showLegend = false;
        };
        fieldConfig.defaults = {
          color = {
            mode = "fixed";
            fixedColor = "#a9744f";
          };
          custom = {
            fillOpacity = 70;
            lineWidth = 2;
          };
        };
      };
  in dashboard {
    uid = "claude-pool";
    title = "Claude pool";
    panels = [
      (panel "table" {
        title = "Quota";
        description = "Remaining share of each window, as Anthropic reports it.";
        w = 16;
        h = 7;
        queries = map (q: q // {instant = true; format = "table";}) [
          {expr = "cliproxy_quota_remaining_ratio";}
          {expr = resetAtMs "";}
          {expr = "cliproxy_quota_reset_timestamp_seconds - time()";}
        ];
        transformations = [
          {
            id = "merge";
            options = {};
          }
          {
            id = "organize";
            options = {
              excludeByName = hiddenColumns // {instance = true;};
              renameByName = {
                "Value #A" = "Remaining";
                "Value #B" = "Resets";
                "Value #C" = "In";
              };
              indexByName = {
                email = 0;
                window = 1;
                "Value #A" = 2;
                "Value #B" = 3;
                "Value #C" = 4;
              };
            };
          }
        ];
        options.sortBy = [
          {
            displayName = "email";
            desc = false;
          }
        ];
        fieldConfig.overrides = [
          (byName "window" [windowNames])
          (byName "Remaining" [
            {
              id = "unit";
              value = "percentunit";
            }
            {
              id = "min";
              value = 0;
            }
            {
              id = "max";
              value = 1;
            }
            {
              id = "thresholds";
              value = remainingThresholds;
            }
            {
              id = "custom.cellOptions";
              value = {
                type = "gauge";
                mode = "basic";
              };
            }
          ])
          (byName "Resets" [
            {
              id = "unit";
              value = "time:ddd MM/DD HH:mm";
            }
          ])
          (byName "In" [
            {
              id = "unit";
              value = "dtdurations";
            }
          ])
        ];
      })
      (table {
        title = "Credentials";
        w = 8;
        h = 7;
        sortBy = "email";
        sortDesc = false;
        queries = [{expr = "cliproxy_credentials";}];
        fieldConfig.overrides = [
          (byName "Value" [
            {
              id = "custom.hidden";
              value = true;
            }
          ])
          (byName "instance" [
            {
              id = "custom.hidden";
              value = true;
            }
          ])
        ];
      })
      (windowTimeline {
        title = "7-day windows";
        window = "seven_day";
        timeFrom = "14d";
        format = "MM/DD HH:mm";
      })
      (windowTimeline {
        title = "5-hour windows";
        window = "five_hour";
        timeFrom = "48h";
        format = "HH:mm";
      })
      # The same surplus the insight gate decides on, per account: what's left
      # minus the share of the window still to run. A trailing "used vs allowed
      # over the range" pool line read negative while an account sat on quota
      # it was about to lose, which is when the batches rightly start.
      # "spent next" is the account cli-proxy-api's reset-first routing sends
      # new sessions to (soonest 7-day reset with any left), the gate's own
      # query.
      (timeseries {
        title = "Pace";
        description = "Per account: 7-day share left minus the share of the window still to run, in account-weeks. Above 0 is banked, below is burning faster than the week allows. \"spent next\" is the account new sessions go to; insight batches start when it's above the gate's threshold.";
        w = 24;
        fieldConfig.defaults.decimals = 2;
        queries = [
          {
            expr = surplus;
            legend = "{{email}}";
          }
          {
            expr = "sum(${surplus} and on(email) ${spentNext})";
            legend = "spent next";
          }
          {
            expr = "vector(0)";
            legend = "even pace";
          }
          {
            expr = "vector(${toString gate.minSlack})";
            legend = "batch threshold";
          }
        ];
        fieldConfig.overrides = [
          (threshold "even pace")
          (threshold "batch threshold")
          {
            matcher = {
              id = "byName";
              options = "spent next";
            };
            properties = [
              {
                id = "custom.lineWidth";
                value = 3;
              }
              {
                id = "custom.lineStyle";
                value = {
                  fill = "dot";
                  dash = [2 6];
                };
              }
            ];
          }
        ];
      })
      (timeseries {
        title = "Quota remaining";
        description = "How fast each window burns down.";
        unit = "percentunit";
        min = 0;
        max = 1;
        w = 24;
        queries = [
          {
            expr = "cliproxy_quota_remaining_ratio";
            legend = "{{email}} {{window}}";
          }
        ];
      })
      (timeseries {
        title = "Requests by model";
        unit = "reqps";
        w = 24;
        queries = [
          {
            expr = "sum by (model) (rate(cliproxy_requests_total[$__rate_interval]))";
            legend = "{{model}}";
          }
        ];
      })
      (timeseries {
        title = "Tokens by model";
        description = "Every token type summed, cache reads included, so this is mostly context being re-read.";
        unit = "suffix: tok/s";
        w = 24;
        fieldConfig.defaults.custom = {
          stacking.mode = "normal";
          fillOpacity = 30;
        };
        queries = [
          {
            expr = ''sum by (model) (rate(cliproxy_tokens_total{type="total"}[$__rate_interval]))'';
            legend = "{{model}}";
          }
        ];
      })
      # Not stacked: `reasoning` is a slice of `output`, and cache reads run
      # ~250x output, so a log axis is what keeps output visible next to them.
      (timeseries {
        title = "Tokens by type";
        unit = "suffix: tok/s";
        w = 24;
        fieldConfig.defaults.custom.scaleDistribution = {
          type = "log";
          log = 10;
        };
        queries = [
          {
            expr = ''sum by (type) (rate(cliproxy_tokens_total{type=~"input|output|reasoning|cache_creation|cache_read"}[$__rate_interval]))'';
            legend = "{{type}}";
          }
        ];
      })
      (bars {
        title = "Tokens in range";
        w = 12;
        queries = [
          {
            expr = "sort_desc(sum by (model, type) (increase(cliproxy_tokens_total[$__range])))";
            legend = "{{model}} {{type}}";
            instant = true;
          }
        ];
      })
      (timeseries {
        title = "Failures by status";
        unit = "reqps";
        w = 12;
        h = 10;
        queries = [
          {
            expr = "sum by (code, email) (rate(cliproxy_failures_total[$__rate_interval]))";
            legend = "{{code}} {{email}}";
          }
        ];
      })
      (timeseries {
        title = "Latency by model";
        unit = "s";
        w = 24;
        queries = [
          {
            expr = "histogram_quantile(0.5, sum by (model, le) (rate(cliproxy_request_duration_seconds_bucket[$__rate_interval])))";
            legend = "{{model}} p50";
          }
          {
            expr = "histogram_quantile(0.95, sum by (model, le) (rate(cliproxy_request_duration_seconds_bucket[$__rate_interval])))";
            legend = "{{model}} p95";
          }
        ];
      })
    ];
  };

  # progress-engine's insight batches (modules/services/insight-driver.nix):
  # the quota the gate decides on, when batches ran, and what they bought. Built
  # to tune minSlack/minFiveHour against what a batch really burns.
  insight = let
    # Stats here read the latest value as an instant query. These series only
    # change per gate check or batch, and a narrow panel's range step over 7
    # days is coarser than prometheus' 5m lookback, so a series younger than
    # one step renders "No data".
    latest = args: stat (args // {queries = map (q: q // {instant = true;}) args.queries;});
  in dashboard {
    uid = "insight-driver";
    title = "Insight driver";
    time = "now-7d";
    panels = [
      (latest {
        title = "Running";
        w = 4;
        queries = [{expr = "insight_driver_running";}];
        options.textMode = "value";
        fieldConfig.defaults.mappings = [
          {
            type = "value";
            options = {
              "0" = {
                text = "idle";
                color = "text";
              };
              "1" = {
                text = "batch running";
                color = "green";
              };
            };
          }
        ];
      })
      (latest {
        title = "Gate surplus";
        description = "7-day surplus over even pace of the account spent next, minus the threshold; a batch needs it above 0.";
        w = 4;
        queries = [{expr = "sum(${surplus} and on(email) ${spentNext}) - ${toString gate.minSlack}";}];
        options.textMode = "value";
        fieldConfig.defaults = {
          decimals = 2;
          thresholds = {
            mode = "absolute";
            steps = [
              {
                color = "red";
                value = null;
              }
              {
                color = "green";
                value = 0;
              }
            ];
          };
        };
      })
      (latest {
        title = "Milestone abilities";
        unit = "none";
        w = 4;
        queries = [
          {
            expr = "insight_driver_milestone_abilities";
            legend = "{{milestone}}";
          }
        ];
      })
      (latest {
        title = "Stopped";
        description = "Waiting for a human: read escalations.md, then run the driver's resume.";
        w = 4;
        queries = [{expr = "insight_driver_stopped";}];
        options.textMode = "value";
        fieldConfig.defaults.mappings = [
          {
            type = "value";
            options = {
              "0" = {text = "no"; color = "green";};
              "1" = {text = "yes"; color = "red";};
            };
          }
        ];
      })
      (latest {
        title = "Failures in a row";
        description = "Two stops the driver until a human looks.";
        w = 4;
        queries = [{expr = "insight_driver_consecutive_failures";}];
        options.textMode = "value";
        fieldConfig.defaults.thresholds = {
          mode = "absolute";
          steps = [
            {
              color = "green";
              value = null;
            }
            {
              color = "orange";
              value = 1;
            }
            {
              color = "red";
              value = 2;
            }
          ];
        };
      })
      (timeseries {
        title = "7-day surplus vs threshold";
        description = "What's left minus the share of the window still to run, for the account the proxy spends next.";
        queries = [
          {
            expr = "sum(${surplus} and on(email) ${spentNext})";
            legend = "surplus";
          }
          {
            expr = "vector(${toString gate.minSlack})";
            legend = "threshold";
          }
        ];
        fieldConfig.overrides = [(threshold "threshold")];
      })
      (timeseries {
        title = "5-hour headroom vs threshold";
        unit = "percentunit";
        min = 0;
        max = 1;
        queries = [
          {
            expr = ''max(cliproxy_quota_remaining_ratio{window="five_hour"} and on(email) ${spentNext})'';
            legend = "spent next's 5-hour";
          }
          {
            expr = "vector(${toString gate.minFiveHour})";
            legend = "threshold";
          }
        ];
        fieldConfig.overrides = [(threshold "threshold")];
      })
      (timeseries {
        title = "Quota while batches run";
        description = "The shaded steps are batches; the drop in each quota line across one is what a batch costs.";
        unit = "percentunit";
        min = 0;
        max = 1;
        w = 24;
        h = 10;
        queries = [
          {
            expr = "cliproxy_quota_remaining_ratio";
            legend = "{{email}} {{window}}";
          }
          {
            expr = "insight_driver_running";
            legend = "batch running";
          }
        ];
        fieldConfig.overrides = [
          {
            matcher = {
              id = "byName";
              options = "batch running";
            };
            properties = [
              {
                id = "custom.fillOpacity";
                value = 15;
              }
              {
                id = "custom.lineWidth";
                value = 0;
              }
              {
                id = "custom.lineInterpolation";
                value = "stepAfter";
              }
              {
                id = "color";
                value = {
                  mode = "fixed";
                  fixedColor = "green";
                };
              }
            ];
          }
        ];
      })
      (timeseries {
        title = "Milestone progress";
        w = 24;
        queries = [
          {
            expr = "insight_driver_milestone_abilities";
            legend = "{{milestone}}";
          }
        ];
      })
      (latest {
        title = "Last batch";
        w = 24;
        queries = [
          {
            expr = "insight_driver_last_batch";
            legend = "batch";
          }
          {
            expr = "insight_driver_last_batch_duration_seconds / 3600";
            legend = "hours";
          }
          {
            expr = "insight_driver_last_batch_abilities_gained";
            legend = "gained {{scope}}";
          }
          {
            expr = "insight_driver_last_batch_commits";
            legend = "commits";
          }
        ];
        fieldConfig.defaults.decimals = 1;
      })
      (bars {
        title = "Batches by outcome";
        w = 24;
        h = 6;
        queries = [
          {
            expr = "insight_driver_batches_total";
            legend = "{{outcome}}";
            instant = true;
          }
        ];
      })
    ];
  };

  # Pushed over OTLP by each t3code server into its host's prometheus
  # (services/t3code.nix). OTLP names series by unit, so timers land as
  # `_milliseconds_bucket` and unitless gauges gain `_ratio`.
  t3code = let
    t3 = ''job="t3code/t3code-server"'';
    p = q: metric: by: ''histogram_quantile(${q}, sum by (${by}le) (rate(${metric}_milliseconds_bucket{${t3}}[$__rate_interval])))'';
  in
    dashboard {
      uid = "t3code";
      title = "T3 Code";
      time = "now-7d";
      panels = [
        (text ''
          Every t3code server (luna, saturn) pushes its metrics to the host's prometheus. A run is one agent turn, start to finish.
          `group` splits the server's process tree: claude/codex are agent CLIs, terminal is shells, other is everything else (mostly the tools agents call).
        '')
        (bars {
          title = "Runs in range";
          w = 8;
          queries = [
            {
              expr = ''sum by (instance, outcome) (increase(t3_runs_total{${t3}}[$__range]))'';
              legend = "{{instance}} {{outcome}}";
              instant = true;
            }
          ];
          fieldConfig.defaults.decimals = 0;
        })
        (bars {
          title = "Runs in range by model";
          w = 8;
          queries = [
            {
              expr = ''sum by (provider, modelFamily) (increase(t3_runs_total{${t3}}[$__range]))'';
              legend = "{{provider}} {{modelFamily}}";
              instant = true;
            }
          ];
          fieldConfig.defaults.decimals = 0;
        })
        (bars {
          title = "Delegated vs top-level runs";
          description = "delegated=true is a subagent run another thread started.";
          w = 8;
          queries = [
            {
              expr = ''sum by (delegated) (increase(t3_runs_total{${t3}}[$__range]))'';
              legend = "delegated={{delegated}}";
              instant = true;
            }
          ];
          fieldConfig.defaults.decimals = 0;
        })
        (timeseries {
          title = "Runs finished per hour";
          queries = [
            {
              expr = ''sum by (instance, outcome) (increase(t3_runs_total{${t3}}[1h]))'';
              legend = "{{instance}} {{outcome}}";
            }
          ];
        })
        (timeseries {
          title = "Run duration";
          unit = "ms";
          queries = [
            {
              expr = p "0.5" "t3_run_duration" "instance, ";
              legend = "{{instance}} p50";
            }
            {
              expr = p "0.9" "t3_run_duration" "instance, ";
              legend = "{{instance}} p90";
            }
          ];
        })
        (timeseries {
          title = "Run queue wait (p90)";
          description = "Requested to started: time a run sat behind another on the same thread.";
          unit = "ms";
          queries = [
            {
              expr = p "0.9" "t3_run_queue_wait" "instance, ";
              legend = "{{instance}}";
            }
          ];
        })
        (timeseries {
          title = "Turn start latency (p90)";
          description = "How long the provider adapter takes to start a turn, not how long the turn runs.";
          unit = "ms";
          queries = [
            {
              expr = p "0.9" "t3_provider_turn_duration" "provider, ";
              legend = "{{provider}}";
            }
          ];
        })
        (timeseries {
          title = "Memory by process group";
          unit = "bytes";
          options.tooltip.sort = "desc";
          fieldConfig.defaults.custom = {
            stacking.mode = "normal";
            fillOpacity = 30;
          };
          queries = [
            {
              expr = ''sum by (instance, group) (t3_process_group_resident_bytes{${t3}})'';
              legend = "{{instance}} {{group}}";
            }
          ];
        })
        (timeseries {
          title = "CPU by process group";
          description = "100 is one full core.";
          unit = "percent";
          options.tooltip.sort = "desc";
          fieldConfig.defaults.custom = {
            stacking.mode = "normal";
            fillOpacity = 30;
          };
          queries = [
            {
              expr = ''sum by (instance, group) (t3_process_group_cpu_percent{${t3}})'';
              legend = "{{instance}} {{group}}";
            }
          ];
        })
        (timeseries {
          title = "Processes by group";
          queries = [
            {
              expr = ''sum by (instance, group) (t3_process_group_count{${t3}})'';
              legend = "{{instance}} {{group}}";
            }
          ];
        })
        (timeseries {
          title = "Server memory";
          unit = "bytes";
          queries = [
            {
              expr = ''t3_server_resident_bytes{${t3}}'';
              legend = "{{instance}} rss";
            }
            {
              expr = ''t3_server_heap_used_bytes{${t3}}'';
              legend = "{{instance}} heap";
            }
          ];
        })
        (timeseries {
          title = "Event loop";
          description = "Utilization is the share of time the loop was busy. A saturated loop is what makes the UI feel stuck.";
          unit = "percentunit";
          max = 1;
          queries = [
            {
              expr = ''t3_server_event_loop_utilization_ratio{${t3}}'';
              legend = "{{instance}} utilization";
            }
            {
              expr = ''t3_server_cpu_utilization_ratio{${t3}}'';
              legend = "{{instance}} cpu";
            }
          ];
        })
        (timeseries {
          title = "Event loop delay (max)";
          unit = "ms";
          queries = [
            {
              expr = ''t3_server_event_loop_delay_max_milliseconds{${t3}}'';
              legend = "{{instance}}";
            }
          ];
        })
        (timeseries {
          title = "Slowest RPC methods (p95)";
          unit = "ms";
          options.tooltip.sort = "desc";
          queries = [
            {
              expr = "topk(8, ${p "0.95" "t3_rpc_request_duration" "method, "})";
              legend = "{{method}}";
            }
          ];
        })
        (timeseries {
          title = "Failed RPCs";
          # Not outcome!="success": every subscription a client drops ends as
          # an interrupt, which would bury the real failures.
          queries = [
            {
              expr = ''sum by (instance, method) (rate(t3_rpc_requests_total{${t3}, outcome="failure"}[$__rate_interval]))'';
              legend = "{{instance}} {{method}}";
            }
          ];
          unit = "reqps";
        })
        (timeseries {
          title = "Git commands";
          unit = "ops";
          queries = [
            {
              expr = ''sum by (instance, outcome) (rate(t3_git_commands_total{${t3}}[$__rate_interval]))'';
              legend = "{{instance}} {{outcome}}";
            }
          ];
        })
        (timeseries {
          title = "Git command duration (p95)";
          unit = "ms";
          queries = [
            {
              expr = p "0.95" "t3_git_command_duration" "instance, ";
              legend = "{{instance}}";
            }
          ];
        })
      ];
    };

  # Phones (modules/phone/metrics.nix): whatever reports phone_battery_*, so a
  # second phone shows up without touching this. They push on Wi-Fi only and
  # backfill later, so the right edge of a graph is often hours behind.
  phone = let
    # node_* series from phones only; hosts have the same names.
    phones = expr: "(${expr}) and on (instance) phone_battery_cycles";
    # Stats read the last value pushed rather than the last 5 minutes: on
    # mobile data a phone's newest sample can be days old.
    latest = args: stat (args // {queries = map (q: q // {instant = true; expr = "last_over_time((${q.expr})[3d:1m])";}) args.queries;});
    # tun is the Tailscale app's VPN, whose traffic also crosses Wi-Fi or
    # mobile; counting it too would count it twice.
    byKind = metric: ''sum by (instance, kind) (label_replace(label_replace(rate(${metric}{device=~"wlan.*|ccmni.*"}[$__rate_interval]),"kind", "Wi-Fi", "device", "wlan.*"), "kind", "mobile", "device", "ccmni.*"))'';
    transferred = range: kind: ''sum by (instance) (increase(node_network_receive_bytes_total{device=~"${kind}"}[${range}])) + sum by (instance) (increase(node_network_transmit_bytes_total{device=~"${kind}"}[${range}]))'';
  in dashboard {
    uid = "phone";
    title = "Phone";
    panels = [
      (text ''
        Phones push only on Wi-Fi. On mobile data the agent holds samples (up to 3 days) and sends them once back on Wi-Fi, so **an empty right edge means not on Wi-Fi yet**, not missing data. Stats show the last value that arrived.
      '')
      (latest {
        title = "Battery";
        w = 4;
        unit = "percent";
        queries = [{expr = "100 * phone_battery_capacity_ratio"; legend = "{{instance}}";}];
      })
      (stat {
        title = "Last push";
        description = "How long since the phone last delivered samples. Hours here usually just means mobile data.";
        w = 4;
        unit = "s";
        queries = [
          {
            expr = "time() - max by (instance) (max_over_time(timestamp(phone_battery_cycles)[3d:1m]))";
            legend = "{{instance}}";
            instant = true;
          }
        ];
      })
      (latest {
        title = "Battery temperature";
        w = 4;
        unit = "celsius";
        queries = [{expr = "phone_battery_temperature_celsius"; legend = "{{instance}}";}];
      })
      (latest {
        title = "Charge cycles";
        w = 4;
        queries = [{expr = "phone_battery_cycles"; legend = "{{instance}}";}];
      })
      (latest {
        title = "/data used";
        w = 4;
        unit = "percent";
        queries = [{expr = phones ''100 * (1 - node_filesystem_avail_bytes{mountpoint="/data"} / node_filesystem_size_bytes{mountpoint="/data"})''; legend = "{{instance}}";}];
      })
      (latest {
        title = "Up for";
        w = 4;
        unit = "s";
        queries = [{expr = phones "node_time_seconds - node_boot_time_seconds"; legend = "{{instance}}";}];
      })
      (timeseries {
        title = "Battery level";
        unit = "percent";
        min = 0;
        max = 100;
        queries = [
          {expr = "100 * phone_battery_capacity_ratio"; legend = "{{instance}}";}
          {expr = "100 * phone_battery_plugged"; legend = "{{instance}} plugged in";}
        ];
        fieldConfig.overrides = [
          {
            matcher = {
              id = "byRegexp";
              options = ".* plugged in";
            };
            properties = [
              {
                id = "custom.drawStyle";
                value = "bars";
              }
              {
                id = "custom.fillOpacity";
                value = 15;
              }
              {
                id = "custom.lineWidth";
                value = 0;
              }
            ];
          }
        ];
      })
      (timeseries {
        title = "Battery power";
        description = "Voltage × current. Positive is the battery being drained (how this MediaTek phone signs current_now unplugged), negative is charging.";
        unit = "watt";
        queries = [{expr = "phone_battery_voltage_volts * phone_battery_current_amperes"; legend = "{{instance}}";}];
      })
      (timeseries {
        title = "Temperatures";
        unit = "celsius";
        queries = [
          {expr = "phone_battery_temperature_celsius"; legend = "{{instance}} battery";}
          {expr = phones ''max by (instance) (node_thermal_zone_temp{type=~"cpu-.*"})''; legend = "{{instance}} CPU (hottest core)";}
          {expr = phones ''max by (instance) (node_thermal_zone_temp{type=~"md[0-9]+"})''; legend = "{{instance}} modem";}
          {expr = phones ''max by (instance) (node_thermal_zone_temp{type="board_ntc"})''; legend = "{{instance}} board";}
        ];
      })
      (timeseries {
        title = "CPU busy and memory used";
        unit = "percent";
        min = 0;
        max = 100;
        queries = [
          {expr = phones ''100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[$__rate_interval])))''; legend = "{{instance}} CPU";}
          {expr = phones "100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)"; legend = "{{instance}} memory";}
        ];
      })
      (timeseries {
        title = "Network";
        description = "Received up, sent down. The VPN's own interface is left out: its traffic is already in Wi-Fi or mobile.";
        unit = "Bps";
        queries = [
          {expr = byKind "node_network_receive_bytes_total"; legend = "{{instance}} {{kind}} rx";}
          {expr = "-${byKind "node_network_transmit_bytes_total"}"; legend = "{{instance}} {{kind}} tx";}
        ];
      })
      (bars {
        title = "Transferred in range";
        unit = "bytes";
        h = 8;
        queries = [
          {expr = transferred "$__range" "ccmni.*"; legend = "{{instance}} mobile"; instant = true;}
          {expr = transferred "$__range" "wlan.*"; legend = "{{instance}} Wi-Fi"; instant = true;}
        ];
      })
      (timeseries {
        title = "Battery full charge";
        description = "What the fuel gauge thinks a full charge holds. Falling slowly is the battery wearing.";
        unit = "short";
        timeFrom = "90d";
        queries = [{expr = "phone_battery_charge_full_ampere_hours"; legend = "{{instance}} Ah";}];
      })
    ];
  };
}
