# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Common Commands

```bash
# Deploy everything in `.#deployTargets`: infra (tofu), hosts (deploy-rs) and
# phones (arcanix-rebuild), each reached over the tailnet, skipping offline ones
# (a skipped host is still built and catches up by itself later, see Catch-up).
# Runs from any host, on or off the LAN; the local machine is just another target.
just deploy
just deploy luna phobos     # ...or narrow to named targets
just deploy infra           # ...or just the Cloudflare infra (a bare deploy applies it first)
just jobs=8 cores=8 deploy  # ...or lift the default nproc/4 x 2 build cap
just on=luna deploy         # ...or have luna do the building: ships the flake (dirty tree included) and runs the deploy there

# Apply system config to the current host only, no network
nh os switch

# Shortcut recipes (via just)
just update           # Merge the newest CI-green commit of the `update` branch into main and push.
                      # update.yml runs `just hard_update` every 6h on that branch (main merged in
                      # first) and prebuilds it into the hestia cache, so this never means building uncached.
                      # Warns when the branch tip is red or still building.
just hard_update      # Bump tack pins in place (builds whatever isn't cached)
just update_pins [pin...]  # Update .tack pins only (all, or the named ones)

# Rescue/reinstall an x86 host: flash the generic installer USB, boot the host off
# it (it comes up as `installer`, root ssh with the fleet keys, joins the home wifi
# from PSKs baked on at flash time, never the store), then push the
# host's config from here. mode=mount (default) repairs in place, mode=disko wipes.
nix run .#flash-installer
just install ganymede [addr] [mode]

# Rescue stick with a brain: rosinante (images/rosinante) is a full fleet-module
# live ISO. cramt autologins with `claude` (pool), the general shell, ~/nixconf
# cloned (or the baked snapshot offline), tailscale as rosinante, op-secrets
# from the token flash-rosinante bakes on next to the wifi. Root ssh works too,
# so `just install <host> rosinante` targets it like the installer.
nix run .#flash-rosinante

# Infrastructure (uses 1Password for secrets)
just tf <args>        # Run OpenTofu on the Cloudflare infra (just tf plan); `just deploy` applies it

# Pins (tack, .tack/pins.toml; the flake has no inputs of its own)
nix run .#tack -- look                    # What's ahead upstream
nix run .#tack -- add <name> <url>        # New pin (flake by default; type = "fetch" for a plain tree)
nix run .#tack -- patch add <pin> <pr-url> # Apply an unmerged PR to a pin; `tack update` drops it once merged
nix run .#tack -- undo                    # Roll the last tack change back
```

## Architecture

### Flake Structure

The flake uses `flake-parts`. `flake.nix` is a minimal wrapper around `flake-parts.lib.mkFlake` whose entire module list is `inputs.import-tree ./modules` — **every `.nix` file under `modules/` is auto-imported as a flake-parts module**. There is no central import list; dropping a file into `modules/` is enough to wire it in.

The flake-parts plumbing lives in `modules/flake/`:

| File | Purpose |
|------|---------|
| `modules/flake/lib.nix` | Instantiates `myLib` and exposes it as `_module.args.myLib` to all flake modules |
| `modules/flake/hosts.nix` | Discovers hosts by reading `hosts/`, declares the `nixosHosts` option (hostname → `{ config; nixpkgs; tailnetAddress; builder; ... }`) and builds `flake.nixosConfigurations` via `myLib.mkSystem` |
| `modules/flake/deploy.nix` | Derives `flake.deploy` (deploy-rs nodes) from `nixosHosts`, and declares `deployTargets`: every `just deploy` target as a tagged union (`infra` / `nixos` / `phone`), each contributed by its owning module (`infra.nix`, here, `phones.nix`). A name can only carry one tag |
| `modules/flake/systems.nix` | The `systems` list for `perSystem` |
| `modules/flake/packages.nix` | `perSystem` packages: every `packages/<name>` plus images, `flash-<host>` SD flashers (eros, mercury, venus) , the x86 `installer-iso` / `flash-installer` USB and the `rosinante-iso` / `flash-rosinante` rescue USB (`images/rosinante`) |
| `modules/flake/hm-modules.nix` | Typed accumulator options (`hmModules.default/features/bundles`) wired into `flake.homeManagerModules` once, to avoid freeform merge conflicts |

The flake defines NixOS systems for hosts: `saturn`, `mars`, `luna`, `eros`, `ganymede`, `callisto`, `mercury`, `venus`. There is no host list — `modules/flake/hosts.nix` reads `hosts/`, so **every directory under `hosts/` is a NixOS host and a `just deploy` target**. To add one, create the folder. Everything else is derived from its name: the entrypoint (`configuration.nix`), `networking.hostName`, the user's `home.nix`, and the deploy address.

A host only needs `hosts/<name>/host.nix` when it deviates from that; it takes `nixpkgs` (build from a vendor cache, as `eros` does with `nixpkgs-rpi`), and `builder` (join the build pool, below).

### myLib (`myLib/default.nix`)

A thin helper exposing `mkSystem { config, nixpkgs ? inputs.nixpkgs }`, which calls `nixpkgs.lib.nixosSystem` and imports `outputs.nixosModules.default` and every other `outputs.nixosModules.*` entry.

### Module System Pattern

There is **no automatic enable-option wrapping**. Each module file is a flake-parts module that *manually* registers itself into the appropriate output and declares its own `enable` option guarded by `lib.mkIf`. The directory a file lives in is organizational; the namespace it lands in is whatever the file declares.

**NixOS modules** — a file sets `flake.nixosModules."<category>.<name>"` and declares `options.myNixOS.<...>`:

```nix
{ ... }: {
  flake.nixosModules."services.foo" = { config, lib, ... }: let
    cfg = config.myNixOS.services.foo;
  in {
    options.myNixOS.services.foo.enable = lib.mkEnableOption "myNixOS.services.foo";
    config = lib.mkIf cfg.enable { /* ... */ };
  };
}
```

Conventionally: `services/*.nix` → `myNixOS.services.<name>`, `bundles/*.nix` → `myNixOS.bundles.<name>`, and `features`/`hardware`/`networking`/`security`/`virtualization`/`desktop` files → `myNixOS.<name>`. `modules/base/` files (`nixos-default.nix`, `portselector.nix`) are unconditional base config / `nixosModules.default`.

**Home Manager modules** — a file contributes to the typed accumulators from `hm-modules.nix` and declares `options.myHomeManager.<...>`:
- `modules/hm-base/*` → `hmModules.default` (always imported)
- `modules/hm-features/<name>.nix` → `hmModules.features.<name>` → `myHomeManager.<name>.enable`
- `modules/hm-bundles/<name>.nix` → `hmModules.bundles.<name>` → `myHomeManager.bundles.<name>.enable`

### Host Structure

Each host in `hosts/<name>/` has:
- `configuration.nix` — top-level NixOS config; enables `myNixOS.*` options
- `home.nix` — Home Manager config for the user; enables `myHomeManager.*` options. Picked up automatically as `home-users.cramt.userConfig`
- `hardware-configuration.nix` — auto-generated hardware config
- `host.nix` — *optional* flake-level knobs (`nixpkgs`, `builder`, `ciRunner`)
- `ssh_host_ed25519_key.pub` — the host key; required for build pool members
- `monitors.nix` — monitor layout (used for kernel `video=` params and wayland config)
- `ssh.pub.nix` — host SSH public key

SSH keys are not per-host: `myLib/keys.nix` is the single source, defaulted into
`home-users.*.authorizedKeys` (which is also where root's keys come from, and therefore
what makes `just deploy` able to reach a host at all). Its `pq` key is a hybrid ML-DSA-44 + Ed25519 one that the 1Password agent can't hold, so `modules/networking/ssh.nix` renders the private half from `op://Homelab/SSH Key - PQ` to every home user's `~/.ssh/id_mldsa44_ed25519` (OpenSSH's default path) through op-secrets. GitHub takes no post-quantum keys yet, so github.com gets its own `github` key (ECDSA P-384, `op://Homelab/SSH Key - GitHub`), rendered the same way to `~/.ssh/id_github` and used there with `IdentitiesOnly`.

### Key Subsystems

- **Theming**: `stylix` (dark theme, Iosevka Nerd Font). Configured in `modules/bundles/nixos-general.nix`. The `stylixAsset` option accepts an image or `.mp4` (first frame is extracted).
- **Secrets**: 1Password via the official `op` CLI. Every host carries the service-account token at `/etc/opnix-token` (the name predates the switch; the `flash-*` images bake it in), and `op-secrets.service` renders each `myNixOS.secrets.<name>` to its read-only `.path` under `/var/lib/op-secrets` (`modules/security/secrets.nix` + `op-secrets.sh`). Each module declares the secrets it reads behind its own enable, so a host renders only what it runs; `services = [...]` on a secret orders those system units after the render and try-restarts them when its value changes. User units go in `userServices` instead: they get a `ConditionFileNotEmpty` gate plus a `.path` unit that starts them once the file lands, never a wait, because switch-to-configuration blocks on user start jobs before it starts any system unit (op-secrets included). A failed read keeps the last good value and the unit retries with backoff. `op` comes from my-nixpkgs' `_1password-cli`, which has the armv7l build nixpkgs lacks. (opnix was dropped because its SDK runs 1Password's core as interpreted WASM off x86_64/aarch64, and venus couldn't finish a sign-in.)
- **Tailnet**: every host runs tailscale (`myNixOS.services.tailscale`, on by default) on Tailscale's own control server; the tailnet itself (ACL, MagicDNS, HTTPS) is `infra/tailscale.nix`, applied with the rest of `just deploy infra`. MagicDNS names are `<host>.tailaf2719.ts.net` (`myLib/site.nix`'s `tailnet_domain`); `tailscale0` is trusted like the LAN. Nodes join as `tag:fleet` with the OAuth client secret in `op://Homelab/Tailscale/nodeAuthKey`, which never expires; terraform uses a second client (`oauthClientId`/`oauthClientSecret`) in the same item. A host that also needs work's tailnet gets `myNixOS.services.work-tailnet`: a second tailscaled in userspace mode (`tailscale-work` CLI, shields up) beside the fleet one, both up at once. It has no interface or DNS, so only ssh reaches work: the hosts in `sshHosts` get a `ProxyCommand tailscale-work nc`, so plain `ssh mirrodin` works. mars has it.
- **Port assignment**: `modules/base/portselector.nix` provides a `port-selector` NixOS option that deterministically assigns ports to services by hashing their names, with manual overrides via `set-ports`.
- **T3 Code fleet**: `myLib/t3code-fleet.nix` lists every host running a T3 Code server (luna, saturn, ganymede, mars, callisto). Each one links to all the others, and the fleet's `trustedClients` (never luna) use every server without pairing, both through my-nixpkgs' `services.t3code.tailnet` (the fork's tailnet trust: tailscaled says who a connection is, no shared secret). Off the tailnet, clients pair the upstream way, with a pairing link from Settings on a trusted machine. The phone's Tailscale app node is trusted by `tag:t3-client` (`infra/tailscale.nix`), since it re-registers under a new name on every enrollment. The phone's app (the fork's build, `myArcanix.t3code`, `modules/phone/t3code.nix`) gets every server from its Android managed configuration and mints its own session at each through that trust, so it comes up signed in with no secret on the phone. Peers link over the tailnet at `https://<host>.tailaf2719.ts.net` (Tailscale's certs via `myNixOS.tailnet-https`, which caddy fetches from tailscaled; tailnet source IPs only). Browsers off the tailnet still go through luna's caddy as `t3-<host>.<domain>`, and `<port>.t3-<host>.<domain>` reaches that host's localhost previews through its passkey-gated gateway on 38774 (`modules/services/t3code-fleet.nix`). A new server host goes in that list, or the build fails. Its first deploy as a server restarts its tailscaled (tailnet-https), which cuts a tailnet deploy and magic-rolls it back, so push that one over the LAN: `nix run -f "$(just _nixpkgs)" deploy-rs -- --skip-checks --hostname <lan-ip> --ssh-opts "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" .#<host>`.
- **M365 Copilot**: `myNixOS.services.m365-copilot-proxy` (luna) wraps the work tenant's Copilot as an OpenAI API on localhost. cli-proxy-api routes `m365/<model>` to it for Claude Code (the `m365` agent, T3's Claude picker). `pi.user` adds pi on the same proxy with a `generate_image` tool (`modules/services/m365-pi-image.ts`, the proxy's `/v1/images/generations`) and turns on T3's Pi provider, which is the reliable route for image generation. Copilot sometimes draws inside an agent's chat turn anyway; the proxy then writes the PNG to its `imageDir` (`/var/lib/m365-copilot-proxy-images`, world-readable, 30-day cleanup) and the reply links that path instead of inlining 1.8 MB of base64.
- **Build pool**: hosts whose `host.nix` sets `builder = { maxJobs; ... }` offload builds to each other over `ssh-ng://nix-ssh@<host>.tailaf2719.ts.net` (the tailnet, so it works off the LAN), authenticating with their SSH host keys (`modules/networking/build-pool.nix`). A timer probes the peers every 15s and the daemon reads `/run/build-pool/machines`, so powered-off members cost nothing: Lix retries a dead builder on every derivation. Members today: saturn, luna, ganymede, callisto. To add one, commit `ssh-keyscan -t ed25519 <host>` as its `ssh_host_ed25519_key.pub` and give it a `builder`.
- **Nix implementation**: Determinate Nix (`inputs.nix-src`, `pkgs.determinate-nix`) is `nix.package`, root daemon included, on every platform nix-src builds for (x86_64/aarch64). Just its source, nix-src's own `packages.<system>.default` on its own pinned nixpkgs (ours breaks its wasmtime and tests). Never the closed `determinate-nixd`. The pin follows release tags (`v{version}`), so `just update` bumps it.
- **Catch-up**: a host that was offline during `just deploy` applies that deploy when it's back (`myNixOS.services.catch-up`, on by default, `modules/services/catch-up.nix`). `just deploy` builds the hosts it skips too, copies each closure to luna (`site.catch_up`), roots it in `/nix/var/nix/gcroots/catch-up/<host>` and writes `<deploy start time> <store path>` to `/var/lib/catch-up-server/records/<host>` with `catch-up-record` (root on luna only). It clears the records of the hosts it does deploy. Every other host polls `https://luna.tailaf2719.ts.net:9444` 30s after boot and every 5 minutes, copies the path from harmonia behind the same vhost (never evaluates or builds) and activates it. It only acts on a record newer than the system profile symlink's mtime, so any later switch, `nh os switch` included, wins. If activation fails or luna isn't reachable within `confirmTimeout`, or the run dies half way, it goes back to the previous system, and that record is never retried: `catch-up.service` stays failed until the next deploy. Not deploy-rs's `activate-rs`, whose rollback can't return to a system `nh` installed. `nix build .#checks.x86_64-linux.catch-up` is its VM test; CI doesn't run it. Phones have no catch-up.
- **OTel**: `myNixOS.services.otel` (`modules/services/otel.nix`). Every host with a metrics agent runs an `opentelemetry-collector` on `127.0.0.1:4318` (except venus: a 171 MB binary on 512 MB with nothing there speaking OTLP, and nixpkgs' recipe doesn't cross-build), and shells and user units get `OTEL_EXPORTER_OTLP_ENDPOINT` pointing at it, so any OTLP app lands on luna with no per-app wiring. The agent stamps `host.name`/`service.instance.id` (= `instance`) and routes metrics into the host's own prometheus (which remote_writes to luna's), traces to Tempo on luna's `:4320` over the tailnet, and drops logs. Determinate Nix exports its traces there through `/etc/nix/otlp.conf` (an `!include`: nixpkgs' sandboxed nix.conf check fails on the export warning). luna runs Tempo (`otel.tempo`, data on `/pool/tempo`, 14-day retention, grafana datasource), whose metrics-generator writes `traces_spanmetrics_*` per `host_name`/`span_name` into luna's prometheus. Span names make series kept for years, so only an allowlist (Nix's activity names, `nix <subcommand>`, HTTP methods) passes; a new traced app adds its names to `filter_policies`. Nix never dials luna directly: its exit flush blocks up to 5s on an unreachable collector (5023ms vs 22ms measured).
- **Felix**: Alex's Lix fork (`github:cramt/felix`, local checkout `~/code/felix`) is `nix.package` only on venus, because nix-src doesn't build for armv7l and Felix's package.nix cross-builds. A Lix security release therefore means rebasing Felix for venus and bumping the input. Its pin is `frozen` at a rev, so `just update` never bumps it. Bump it by hand with `just update_pins felix` after `felix/bench.py` passes.
- **Binary cache**: hestia (`inputs.hestia`, our fork `cramt/hestia-beta`'s `main`: Mic92's v4 beta, the only line with the OCI backend, plus our open upstream PRs), not cachix. Every CI leg pushes what it built, closure included, to `ghcr.io/cramt/nixconf/hestia` (a public package) and skips paths an upstream cache signed. hestia only serves through a local daemon, so luna (`site.hestia.host` in `myLib/site.nix`) runs `hestia serve --read-only` per CI runner system (x86_64 on 37515, aarch64 on 37516). The small hosts and the phone substitute from those over the tailnet, at priority 30 (`modules/services/hestia-cache.nix`). saturn, mars and callisto run their own read-only daemons on localhost straight from ghcr instead (`myNixOS.services.hestia-cache.source.<system> = "local"`, one enum per system so a host can't do both), so a luna that's off doesn't take their cache with it; it's opt-in because a daemon peaks near 900 MB RSS. saturn and mars run the aarch64 one too (binfmt), callisto only x86_64. The fork adds what this needs: anonymous ghcr reads, and `--reload-interval 60`, since stock serve only lists heads at startup. A fix goes on a topic branch off upstream's main, upstream as a PR, and merged into the fork's `main`. `hestia-gc.yml` collects daily. my-nixpkgs' CI pushes into the same package under its own roots (`my-nixpkgs-<branch>-<system>`, through the fork's action `branch` input, https://github.com/Mic92/hestia-beta/pull/25), since two repos both pushing `main-*` would reset each other's roots at GC; `site.hestia.branches` lists `my-nixpkgs-main` so luna serves it, and nixconf's `hestia-gc.yml` collects both. Nothing in the fleet reads or pushes to cramt.cachix.org since 2026-12-30. Whether luna serves a whole closure is what `just cache_coverage <store path>` answers; a green run doesn't (hestia used to hide paths it had stored whenever a compaction added nothing new, fixed in the fork, https://github.com/Mic92/hestia-beta/pull/24).
- **Pins**: every input is a tack pin in `.tack/pins.toml` (locked in `.tack/pins.lock.json`), flake or plain source tree (`type = "fetch"`). `flake.nix` declares no inputs; its `outputs` does `import ./.tack` and hands that to flake-parts as `inputs`, plus `self`. A pin's `patches` takes PR URLs (`tack patch add`), and `tack update` removes one once it merges. A patched pin evaluates from its patched tree, which must be in the local store first: `just deploy`/`just install` and CI run `just _patched` (`nix-build .tack -A _patched`) before eval, and before a bare `nh os switch` you run it yourself. `--inputs-from .` no longer works: the Justfile runs nixpkgs tools with `nix run -f "$(just _nixpkgs)" <attr>`.
- **Packages**: `packages/` — every `packages/<name>/default.nix` is `pkgs.<name>` on every host and a flake package (CI prebuilds it), with no list to edit: `overlays/local-packages.nix` discovers them the way `hosts.nix` discovers hosts. A folder named after a nixpkgs attr shadows it. Consumers use `pkgs.<name>`, never `callPackage ../packages/...`. Everything in `cramt/my-nixpkgs` (`~/code/my-nixpkgs`, its own hourly updater) is overlaid whole; `packages/` is only for what isn't there, and a name in both fails eval.
- **Zed extensions**: `packages/mkZedExtension.nix` builds an extension into Zed's `installed/<id>` layout (wasm32-wasip2 via fenix, tree-sitter parsers via `pkgsCross.wasi32`) so `modules/hm-features/zed.nix` can symlink it in. This is the only declarative route for extensions that aren't in Zed's registry — registry ones just go in the `extensions` list. Grammars are fetched at exactly the repo + revision the extension's own `extension.toml` declares, so they are never pinned separately.
- **Scripts**: `scripts/` — Nix-defined scripts (`sway_gaming`, `keep_awake`, etc.).
- **Phones**: rooted Android under Arcanix (`inputs.arcanix`), not NixOS. `phones/<name>/configuration.nix` is discovered into `arcanixConfigurations.<name>` by `modules/flake/phones.nix`, which also hands it every `arcanixModules.*` entry (`modules/phone/`: tailscale on the fleet tailnet, root ssh with the fleet keys, `myArcanix.secrets`, and Tailscale's app as `<name>-vpn` for apps' traffic, enrolled by `tailscale-app.nix` with no taps: a one-off `tag:fleet` key minted from the OAuth client into the app's managed restrictions, always-on VPN) and re-exports `.#arcanix-rebuild`/`.#arcanix-config`/`.#arcanix`. `just deploy` switches each one over ssh on the tailnet; a freshly rooted phone, not on the tailnet yet, gets its first config over adb with `nix run .#arcanix-rebuild -- switch --flake .#<name>`. Arcanix's `toplevel` is profile data, not a derivation, so each phone is also exported as `packages.<system>.phone-<name>`: the profile written to the store, whose closure is everything the phone fetches, which is what CI prebuilds into the hestia cache (the phone reads luna's aarch64 daemon over the tailnet). Arcanix options are NixOS-named but a separate module class: a `myNixOS` module can't be imported. Secrets: `myArcanix.secrets.<name>` runs the same `op-secrets.sh` as an Arcanix unit on the phone; the token is the rebuilding machine's `/etc/opnix-token`, which arcanix-rebuild ships as an `android.secrets` file (read in place, never stored). No systemctl on a phone, so a changed value doesn't restart consumers. Apps are only pinned APKs from Nix: `android.packages = [ { id = "<package-name>"; apk = <apk>; } ]` (Arcanix dropped F-Droid, release and Play sources). my-nixpkgs' overlay and caches come from `modules/phone/my-nixpkgs.nix`, so `revanced-magisk-module`, `microg-re`, `tailscale-android` and `t3code-fork-android` are there; the phone pulls them from luna's hestia and Arcanix installs any that's newer than what's installed. Metrics: `modules/phone/metrics.nix` pushes like the hosts (node_exporter on loopback, prometheus agent remote_writing to luna's :9443, `instance=<name>`), plus `phone_battery_*` from a textfile (node_exporter's powersupplyclass collector fails on MediaTek's unreadable supplies), and only on Wi-Fi: `metrics-wifi-only` rejects prometheus' uid to port 9443 on mobile data, and the agent's WAL (3d) backfills once on Wi-Fi. node_exporter's mount/disk/netdev filters keep only `/data`, the UFS disks and Wi-Fi/`ccmni*`/tun (Android's defaults were ~85% noise). Grafana's **Phone** dashboard (`phone` in `_grafana/dashboards.nix`) picks phones out by `phone_battery_*`; Fleet shows them as hosts. The push URL resolves through MagicDNS (`android.dns.vpnFirst`, set by `tailscale-app.nix`). Today: `phobos`, a OnePlus Nord CE5 (CPH2719, EU), Magisk on `init_boot`, root ssh at `phobos.tailaf2719.ts.net`. Arcanix's own fetch reads `nix.settings`' caches, so nothing is written by hand on a fresh phone. Arcanix options worth knowing: `android.apps.<app>.managedConfig` (an app's MDM keys: T3 Code's servers), `android.apps.<app>.battery`, `android.settings.network.alwaysOnVpn`, `android.magisk.*` (Zygisk, DenyList, modules from store zips: phobos's Play Integrity setup), and `wantedBy = [ "android-unlocked.target" ]` for a unit that drives an app (waits for the first unlock after boot). adb's shell needs root granted once in Magisk → Superuser → + → Shell, or arcanix-rebuild stops at "no root on the phone".

### Home Manager Bundles

| Bundle | Purpose |
|--------|---------|
| `general` | Core user tools |
| `graphical` | Wayland/desktop apps |
| `development` | Dev toolchain (Go, Rust, Node, Java, Zig, etc.) |
| `gaming` | Steam, game-related tools |
| `work` | Work-specific config |

### Infrastructure

Cloudflare (DNS, email routing, workers) is Nix in `infra/`, rendered by terranix (upstream `lib.tf.provider`, plus a pending empty-nested-types fix from our fork) with options typed from the cloudflare provider's own schema, so a bad attribute fails at eval. `modules/flake/infra.nix` exposes it as `.#infra`, an OpenTofu wrapper that reads secrets from 1Password into `TF_VAR_*`/`CLOUDFLARE_*`. State is a plain file at `/vault/terraform/nixconf.tfstate` on luna, so the wrapper always runs tofu there: it copies its closure to luna and executes over ssh, from whichever machine you start it on (postgres on luna stays up for other repos' state). `just deploy` applies it before the hosts (`just deploy infra` alone, `just deploy luna` skips it); `just tf plan` for a dry run. Workers under `infra/<name>/` are bundled by wrangler in the sandbox (`infra/worker.nix`); bump the `hash` in `infra/workers.nix` when their `pnpm-lock.yaml` changes.

## Machine & Host Facts

- `saturn` — Alex's desktop (tezzeret on river daily driver, the default session; niri secondary). No COSMIC anywhere in the fleet since 2026-12-30. Home machine; work happens on a separate laptop.
- `luna` — home server, 192.168.178.24. `ganymede` — 192.168.178.89. `callisto` — headless build-pool laptop (Clevo, i7-6700HQ, 16G) and T3 Code server, on wifi. `eros` — 2GB RPi4 TV kiosk. `mars` — secondary desktop.
- `mercury` — Terasic DE25-Nano (Agilex 5 SoC FPGA), headless, serial console only. Board support (kernel, boot chain, SD image) lives in our `A-H-Technology/nixos-fpga` flake (local checkout `~/code/nixos-fpga`); the host file only carries fleet bits. Kernel bumps come through that repo's `needs-hardware-test` PRs, never from nixconf. `nix run .#flash-mercury` writes its SD card with the opnix token baked in, like `flash-eros`.
- `venus` — Digilent Zybo, the original (Zynq-7010, 32-bit armv7l, 512 MB), mercury's Xilinx counterpart; board support also in nixos-fpga. Cross-built from x86 by its own config (`nixpkgs.buildPlatform`), home-manager included, since Hydra caches nothing for armv7l; `nix build .#venus-img` is what gets flashed. Kernel and U-Boot are mainline and follow nixpkgs.
- `just deploy` (deploy-rs, arcanix-rebuild, `on=`) reaches every target at its MagicDNS name, never the LAN, so it works off the home network. The router's DNS still resolves bare hostnames on the LAN.
- Daily browser is Zen. Firefox is installed on `mars` (profiles configured, never launched); helium is kept on `saturn` for the occasional chromium.
- `/external_storage` is a mergerfs pool over slow HDDs — no heavy IO through the mergerfs mount.

## Build Policy

- Small config changes build locally on saturn. Chunky/uncached/aarch64 builds go through GitHub Actions (ARM runner) + the hestia cache.
- CI's build plan is data: `nix eval --json .#ci` (`modules/flake/ci.nix`) lists every leg `build.yml` runs, in three stages, each after the last: flake packages, then host deploy profiles (toplevel plus deploy-rs's activate-rs, exactly what `just deploy` realises), then `after_hosts` (SD images and flashers, which wrap a host closure). A package sets `meta.ci = { stage; runner; }` through the `ci`/`afterHosts`/`noCi` helpers in `modules/flake/packages.nix` (`stage = "skip"` keeps it out of CI); a host sets `ciRunner` in `host.nix`. Runners default from the build system via `myLib/ci-runners.nix`, which is also the only set of labels allowed.
- NEVER build or eval on eros (2GB RAM, hard-crashes) mercury (957 MB) or venus (512 MB). `just deploy` already builds everything locally and only copies closures out (`remoteBuild = false`), so this holds by construction.
- If Alex is gaming: `--cores 1`, run in background.
- Flakes only see git-tracked files — `git add` new files before `nix build`.
- "CI is failing" unqualified = the saturn build.

## Deploy Workflow

- Alex runs the deploy herself (wl-copy it when ready) — `just deploy` for the fleet, `nh os switch` for the local host alone. After she deploys, verify: ssh in, `systemctl --failed`, journalctl on the touched services.
- A deploy also reaches the hosts that were off, later and unattended (Catch-up, above). `ssh root@luna catch-up-record clear $(date +%s) <host>` withdraws one that shouldn't.
- deploy-rs activates with magic rollback: a host that loses its network mid-activation reverts itself. A deploy that "hung then rolled back" means the new config broke connectivity, not that deploy-rs failed.
- Each switch a deploy runs (the new config, and the rollback's) is killed after `switchTimeout` (900 s, `modules/flake/deploy.nix`), so a start job stuck behind a crash-looping unit fails the deploy instead of holding `/run/nixos/switch-to-configuration.lock`.
- A deploy never restarts `t3code.service` (`restartIfChanged = false`: it would kill every agent session on the host). A new T3 Code build goes live on the next restart: `systemctl --user -M cramt@ restart t3code` when no agent is mid-task.
- Editing a 1Password secret in place requires restarting `op-secrets`, not just the consuming service (it then try-restarts the secret's `services`).
- Secrets go through `myNixOS.secrets` / `op-secrets` (token at `/etc/opnix-token`) — never interactive `op` prompts.
