# nixconf

My personal NixOS configuration, managing a fleet of machines using [flake-parts](https://github.com/hercules-ci/flake-parts), [Home Manager](https://github.com/nix-community/home-manager), and a custom module system.

## Hosts

| Host | Type | Description |
|------|------|-------------|
| `saturn` | Desktop | AMD gaming PC with Wayland/tezzeret (river), Secure Boot (lanzaboote) |
| `luna` | Server | Home server with NAS, game servers, Caddy, fleet Prometheus |
| `mars` | Desktop | Secondary desktop, AMD gaming PC with tezzeret (river) |
| `ganymede` | Laptop | TV box: boots straight into [emrakul](https://github.com/cramt/emrakul) with Firefox (YouTube's TV UI, Nebula) and Chromium (Jellyfin) web apps, always-on (lid-close ignored) |
| `callisto` | Laptop | Headless build pool member and T3 Code server (i7-6700HQ, 16G), always-on (lid-close ignored) |
| `eros` | SBC | Raspberry Pi (aarch64), SD card image |

## Common Commands

```bash
# Deploy everything: the infra, then every host and phone answering on the
# tailnet right now. Hosts that are off pick theirs up from luna when they're back
# (modules/services/catch-up.nix); phones that are off are skipped. Runs from any host,
# on or off the home network, and the machine you run it on is just another target.
just deploy
just deploy luna phobos     # ...or narrow it to named targets (`nix eval .#deployTargets`)

# Builds are capped at nproc/4 parallel jobs x 2 cores so the machine stays
# usable mid-deploy. Lift the cap when nothing else needs the CPU:
just jobs=8 cores=8 deploy

# Apply config to the current host only, without the network
nh os switch

just update           # Merge the newest CI-green `update` commit into main (see below)
just hard_update      # Bump tack pins in place
just update_pins [pin...]  # Update .tack pins only (all, or the named ones)

# Infrastructure (uses 1Password for secrets)
just tf <args>        # Run OpenTofu on the Cloudflare infra (just tf plan); `just deploy` applies it

# Pins (tack, .tack/pins.toml; the flake has no inputs of its own)
nix run .#tack -- look                    # What's ahead upstream
nix run .#tack -- add <name> <url>        # New pin (flake by default; type = "fetch" for a plain tree)
nix run .#tack -- patch add <pin> <pr-url> # Apply an unmerged PR to a pin; `tack update` drops it once merged
nix run .#tack -- undo                    # Roll the last tack change back
```

## Updating

Every 6 hours a GitHub Actions workflow (`update.yml`) merges `main` into the
long-lived `update` branch, runs `just hard_update` on top, commits, and triggers
the build workflow there, so every package and host toplevel lands in the hestia cache on ghcr, which luna
serves to the fleet. The
build posts a `Build & Cache` commit status on each commit.

To update: `just update` merges the newest green commit on `update` into `main` and
pushes. If the tip is red or still building it warns and falls back to the newest
green commit, so you never end up building something uncached. Then `just deploy`
(or `nh os switch`) substitutes everything from the cache.

## Architecture

### Flake Structure

`flake.nix` is a thin wrapper around `flake-parts.lib.mkFlake` that imports modules from `modules/`:

| Path | Purpose |
|------|---------|
| `modules/flake/lib.nix` | Instantiates `myLib` and exposes it as `_module.args.myLib` |
| `modules/flake/hosts.nix` | Discovers hosts from `hosts/` and builds `nixosConfigurations` |
| `modules/flake/deploy.nix` | Derives the deploy-rs node set from those hosts, and declares `deployTargets` (infra, hosts, phones), which `just deploy` dispatches on |
| `modules/flake/packages.nix` | Per-system packages (e.g. `eros-img`) |
| `modules/flake/hm-modules.nix` | Typed accumulators for the Home Manager module outputs |

### Module System

Both `nixosModules/` and `homeManagerModules/` use `extendModules` to auto-generate enable options for every file in their subdirectories.

**NixOS modules** (accessed as `myNixOS.*` in host configs):
- `nixosModules/features/<name>.nix` → `myNixOS.<name>.enable = true`
- `nixosModules/bundles/<name>.nix` → `myNixOS.bundles.<name>.enable = true`
- `nixosModules/services/<name>.nix` → `myNixOS.services.<name>.enable = true`

**Home Manager modules** (accessed as `myHomeManager.*` in home configs):
- `homeManagerModules/features/<name>.nix` → `myHomeManager.<name>.enable = true`
- `homeManagerModules/bundles/<name>.nix` → `myHomeManager.bundles.<name>.enable = true`
- `homeManagerModules/fixes/` — unconditional fixes, always imported

### Adding a New Host

Create `hosts/<name>/` — that's it. `modules/flake/hosts.nix` reads `hosts/`, so a
directory there becomes a `nixosConfigurations.<name>` and a `just deploy` target with
no list to edit. Everything is derived from the folder name:

| | derived as |
|---|---|
| entrypoint | `hosts/<name>/configuration.nix` |
| `networking.hostName` | `<name>` (`mkDefault`, so a host can override) |
| user's Home Manager config | `hosts/<name>/home.nix`, if present |
| SSH keys (user + root) | `myLib/keys.nix` |
| deploy address | `<name>.tailaf2719.ts.net` (MagicDNS on the fleet tailnet) |

Add `hosts/<name>/host.nix` only to deviate — it takes `nixpkgs` (build from a vendor
cache, as `eros` does) and `builder` (join
the distributed build pool; needs `ssh_host_ed25519_key.pub` next to it). See
`hosts/eros/host.nix`.

### Phones

Rooted Android phones are managed by [Arcanix](https://github.com/cramt/arcanix) (our fork of Nixup), not
NixOS, so they live in `phones/<name>/configuration.nix` instead of `hosts/`.
`modules/flake/phones.nix` discovers them into `arcanixConfigurations.<name>`, each with
every `arcanixModules.*` entry (`modules/phone/`: tailscale on the fleet tailnet, ssh with
`myLib/keys.nix`, and 1Password secrets rendered on the phone by the same
`op-secrets.sh` as hosts). `just deploy` switches them over ssh on the tailnet like the
hosts. A freshly rooted phone has no tailnet yet, so its first config goes over adb:
`nix run .#arcanix-rebuild -- switch --flake .#<name>`.

### Key Subsystems

| Subsystem | Description |
|-----------|-------------|
| **Theming** | [stylix](https://github.com/nix-community/stylix) — dark theme with Iosevka Nerd Font. `stylixAsset` accepts an image or `.mp4` |
| **Secrets** | 1Password via the `op` CLI (`modules/security/secrets.nix`) |
| **Port assignment** | `portselector.nix` — deterministically assigns ports by hashing service names |
| **Fleet metrics** | Push-based Prometheus on `luna`; agents remote_write to `luna.tailaf2719.ts.net:9443`, tailnet only, no credential (`modules/services/metrics.nix`). Services register loopback scrapes via `localJobs`: Caddy per-vhost requests, cli-proxy-api (`cpa-prometheus` plugin), exportarr, nvidia-gpu |
| **Pins** | `.tack/pins.toml` ([tack](https://github.com/manic-systems/tack)) — every input, flake or plain tree, with PR patches per pin |
| **Packages** | `packages/` — custom packages |

### Home Manager Bundles

| Bundle | Purpose |
|--------|---------|
| `general` | Core user tools |
| `graphical` | Wayland/desktop apps |
| `development` | Dev toolchain (Go, Rust, Node, Java, Zig, etc.) |
| `gaming` | Steam and game-related tools |
| `work` | Work-specific config |

## Infrastructure

Cloudflare (DNS, email routing, workers) is Nix in `infra/`, rendered by [terranix](https://github.com/terranix/terranix) with every resource typed against the cloudflare provider's schema. Secrets come from 1Password. State is a file in `/vault` on luna, and tofu always runs there (over ssh, wherever you start it).

```bash
just deploy infra   # apply it (a bare `just deploy` does this before the hosts)
just tf plan        # any other OpenTofu command
```
