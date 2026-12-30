# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Common Commands

```bash
# Deploy the fleet (deploy-rs): builds and activates on every host answering on
# the network right now, skipping powered-off ones. Runs from any host; the
# machine you run it on is just another target.
just deploy
just deploy luna ganymede   # ...or narrow to named hosts
just deploy infra           # ...or just the Cloudflare infra (a bare deploy applies it first)
just jobs=8 cores=8 deploy  # ...or lift the default nproc/4 x 2 build cap

# Apply system config to the current host only, no network
nh os switch

# Shortcut recipes (via just)
just update           # Merge the newest CI-green commit of the `update` branch into main and push.
                      # update.yml runs `just hard_update` every 6h on that branch (main merged in
                      # first) and prebuilds it into the hestia cache, so this never means building uncached.
                      # Warns when the branch tip is red or still building.
just hard_update      # Bump tack pins in place (builds whatever isn't cached)
just update_pins [pin...]  # Update .tack pins only (all, or the named ones)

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
| `modules/flake/hosts.nix` | Discovers hosts by reading `hosts/`, declares the `nixosHosts` option (hostname → `{ config; nixpkgs; address; }`) and builds `flake.nixosConfigurations` via `myLib.mkSystem` |
| `modules/flake/deploy.nix` | Derives `flake.deploy` (deploy-rs nodes) from `nixosHosts`; driven by `just deploy` |
| `modules/flake/systems.nix` | The `systems` list for `perSystem` |
| `modules/flake/packages.nix` | `perSystem` packages: every `packages/<name>` plus images and `flash-<host>` SD flashers (eros, mercury, venus) |
| `modules/flake/hm-modules.nix` | Typed accumulator options (`hmModules.default/features/bundles`) wired into `flake.homeManagerModules` once, to avoid freeform merge conflicts |

The flake defines NixOS systems for hosts: `saturn`, `mars`, `luna`, `eros`, `ganymede`. There is no host list — `modules/flake/hosts.nix` reads `hosts/`, so **every directory under `hosts/` is a NixOS host and a `just deploy` target**. To add one, create the folder. Everything else is derived from its name: the entrypoint (`configuration.nix`), `networking.hostName`, the user's `home.nix`, and the deploy address.

A host only needs `hosts/<name>/host.nix` when it deviates from that; it takes `nixpkgs` (build from a vendor cache, as `eros` does with `nixpkgs-rpi`), `address` (when DNS can't resolve the bare hostname), and `builder` (join the build pool, below).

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
- `host.nix` — *optional* flake-level knobs (`nixpkgs`, `address`, `builder`)
- `ssh_host_ed25519_key.pub` — the host key; required for build pool members
- `monitors.nix` — monitor layout (used for kernel `video=` params and wayland config)
- `ssh.pub.nix` — host SSH public key

SSH keys are not per-host: `myLib/keys.nix` is the single source, defaulted into
`home-users.*.authorizedKeys` (which is also where root's keys come from, and therefore
what makes `just deploy` able to reach a host at all). Its `pq` key is a hybrid ML-DSA-44 + Ed25519 one that the 1Password agent can't hold, so `modules/networking/ssh.nix` renders the private half from `op://Homelab/SSH Key - PQ` to every home user's `~/.ssh/id_mldsa44_ed25519` (OpenSSH's default path) through op-secrets. GitHub takes no post-quantum keys yet, so github.com gets its own `github` key (ECDSA P-384, `op://Homelab/SSH Key - GitHub`), rendered the same way to `~/.ssh/id_github` and used there with `IdentitiesOnly`.

### Key Subsystems

- **Theming**: `stylix` (dark theme, Iosevka Nerd Font). Configured in `modules/bundles/nixos-general.nix`. The `stylixAsset` option accepts an image or `.mp4` (first frame is extracted).
- **Secrets**: 1Password via the official `op` CLI. Every host carries the service-account token at `/etc/opnix-token` (the name predates the switch; the `flash-*` images bake it in), and `op-secrets.service` renders each `myNixOS.secrets.<name>` to its read-only `.path` under `/var/lib/op-secrets` (`modules/security/secrets.nix` + `op-secrets.sh`). Each module declares the secrets it reads behind its own enable, so a host renders only what it runs; `services = [...]` on a secret orders those system units after the render and try-restarts them when its value changes. A failed read keeps the last good value and the unit retries with backoff. `op` comes from my-nixpkgs' `_1password-cli`, which has the armv7l build nixpkgs lacks. (opnix was dropped because its SDK runs 1Password's core as interpreted WASM off x86_64/aarch64, and venus couldn't finish a sign-in.)
- **Tailnet**: every host runs tailscale (`myNixOS.services.tailscale`, on by default) on Tailscale's own control server; the tailnet itself (ACL, MagicDNS, HTTPS) is `infra/tailscale.nix`, applied with the rest of `just deploy infra`. MagicDNS names are `<host>.tailaf2719.ts.net` (`myLib/site.nix`'s `tailnet_domain`); `tailscale0` is trusted like the LAN. Nodes join as `tag:fleet` with the OAuth client secret in `op://Homelab/Tailscale/nodeAuthKey`, which never expires; terraform uses a second client (`oauthClientId`/`oauthClientSecret`) in the same item. A host that also needs work's tailnet gets `myNixOS.services.work-tailnet`: a second tailscaled in userspace mode (`tailscale-work` CLI, shields up) beside the fleet one, both up at once. It has no interface or DNS, so only ssh reaches work: the hosts in `sshHosts` get a `ProxyCommand tailscale-work nc`, so plain `ssh mirrodin` works. mars has it.
- **Port assignment**: `modules/base/portselector.nix` provides a `port-selector` NixOS option that deterministically assigns ports to services by hashing their names, with manual overrides via `set-ports`.
- **T3 Code fleet**: `myLib/t3code-fleet.nix` lists every host running a T3 Code server (luna, saturn, ganymede, mars). Each one links to all the others, and the fleet's `trustedClients` (never luna) use every server without pairing, both through my-nixpkgs' `services.t3code.tailnet` (the fork's tailnet trust: tailscaled says who a connection is, no shared secret). Off the tailnet, clients pair the upstream way, with a pairing link from Settings on a trusted machine. The phone's Tailscale app node is trusted by `tag:t3-client` (`infra/tailscale.nix`), since it re-registers under a new name on every enrollment. Peers link over the tailnet at `https://<host>.tailaf2719.ts.net` (Tailscale's certs via `myNixOS.tailnet-https`, which caddy fetches from tailscaled; tailnet source IPs only). Browsers off the tailnet still go through luna's caddy as `t3-<host>.<domain>`, and `<port>.t3-<host>.<domain>` reaches that host's localhost previews through its passkey-gated gateway on 38774 (`modules/services/t3code-fleet.nix`). A new server host goes in that list, or the build fails.
- **Build pool**: hosts whose `host.nix` sets `builder = { maxJobs; ... }` offload builds to each other over `ssh-ng://nix-ssh@<host>.tailaf2719.ts.net` (the tailnet, so it works off the LAN), authenticating with their SSH host keys (`modules/networking/build-pool.nix`). A timer probes the peers every 15s and the daemon reads `/run/build-pool/machines`, so powered-off members cost nothing: Lix retries a dead builder on every derivation. Members today: saturn, luna, ganymede. To add one, commit `ssh-keyscan -t ed25519 <host>` as its `ssh_host_ed25519_key.pub` and give it a `builder`.
- **Pins**: every input is a tack pin in `.tack/pins.toml` (locked in `.tack/pins.lock.json`), flake or plain source tree (`type = "fetch"`). `flake.nix` declares no inputs; its `outputs` does `import ./.tack` and hands that to flake-parts as `inputs`, plus `self`. A pin's `patches` takes PR URLs (`tack patch add`), and `tack update` removes one once it merges. A patched pin evaluates from its patched tree, which must be in the local store first: `just deploy`/`just install` and CI run `just _patched` (`nix-build .tack -A _patched`) before eval, and before a bare `nh os switch` you run it yourself. `--inputs-from .` no longer works: the Justfile runs nixpkgs tools with `nix run -f "$(just _nixpkgs)" <attr>`.
- **Packages**: `packages/` — every `packages/<name>/default.nix` is `pkgs.<name>` on every host and a flake package (CI prebuilds it), with no list to edit: `overlays/local-packages.nix` discovers them the way `hosts.nix` discovers hosts. A folder named after a nixpkgs attr shadows it. Consumers use `pkgs.<name>`, never `callPackage ../packages/...`. Everything in `cramt/my-nixpkgs` (`~/code/my-nixpkgs`, its own hourly updater) is overlaid whole; `packages/` is only for what isn't there, and a name in both fails eval.
- **Zed extensions**: `packages/mkZedExtension.nix` builds an extension into Zed's `installed/<id>` layout (wasm32-wasip2 via fenix, tree-sitter parsers via `pkgsCross.wasi32`) so `modules/hm-features/zed.nix` can symlink it in. This is the only declarative route for extensions that aren't in Zed's registry — registry ones just go in the `extensions` list. Grammars are fetched at exactly the repo + revision the extension's own `extension.toml` declares, so they are never pinned separately.
- **Scripts**: `scripts/` — Nix-defined scripts (`sway_gaming`, `keep_awake`, etc.).

### Home Manager Bundles

| Bundle | Purpose |
|--------|---------|
| `general` | Core user tools |
| `graphical` | Wayland/desktop apps |
| `development` | Dev toolchain (Go, Rust, Node, Java, Zig, etc.) |
| `gaming` | Steam, game-related tools |
| `work` | Work-specific config |

### Infrastructure

Cloudflare (DNS, email routing, workers) is Nix in `infra/`, rendered by terranix (our `cramt/terranix` fork, `provider-schemas` branch) with options typed from the cloudflare provider's own schema, so a bad attribute fails at eval. `modules/flake/infra.nix` exposes it as `.#infra`, an OpenTofu wrapper that reads secrets from 1Password into `TF_VAR_*`/`CLOUDFLARE_*`. State is a plain file at `/vault/terraform/nixconf.tfstate` on luna, so the wrapper always runs tofu there: it copies its closure to luna and executes over ssh, from whichever machine you start it on (postgres on luna stays up for other repos' state). `just deploy` applies it before the hosts (`just deploy infra` alone, `just deploy luna` skips it); `just tf plan` for a dry run. Workers under `infra/<name>/` are bundled by wrangler in the sandbox (`infra/worker.nix`); bump the `hash` in `infra/workers.nix` when their `pnpm-lock.yaml` changes.

## Machine & Host Facts

- `saturn` — Alex's desktop (tezzeret on river daily driver, the default session; niri secondary). No COSMIC anywhere in the fleet since 2026-12-30. Home machine; work happens on a separate laptop.
- `luna` — home server, 192.168.178.24. `ganymede` — 192.168.178.47. `eros` — 2GB RPi4 TV kiosk. `mars` — secondary desktop.
- Fleet hostnames resolve over the router's DNS, so `just deploy` addresses hosts by name, not IP.
- Daily browser is Zen. Firefox, Thunderbird, and Heroic are installed but unused.
- `/external_storage` is a mergerfs pool over slow HDDs — no heavy IO through the mergerfs mount.

## Build Policy

- Small config changes build locally on saturn. Chunky/uncached/aarch64 builds go through GitHub Actions (ARM runner) + the hestia cache.
- CI's build plan is data: `nix eval --json .#ci` (`modules/flake/ci.nix`) lists every leg `build.yml` runs, in three stages, each after the last: flake packages, then host toplevels, then `after_hosts` (SD images and flashers, which wrap a host closure). A package sets `meta.ci = { stage; runner; }` through the `ci`/`afterHosts`/`noCi` helpers in `modules/flake/packages.nix` (`stage = "skip"` keeps it out of CI); a host sets `ciRunner` in `host.nix`. Runners default from the build system via `myLib/ci-runners.nix`, which is also the only set of labels allowed.
- NEVER build or eval on eros (2GB RAM, hard-crashes). `just deploy` already builds everything locally and only copies closures out (`remoteBuild = false`), so this holds by construction.
- If Alex is gaming: `--cores 1`, run in background.
- Flakes only see git-tracked files — `git add` new files before `nix build`.
- "CI is failing" unqualified = the saturn build.

## Deploy Workflow

- Alex runs the deploy herself (wl-copy it when ready) — `just deploy` for the fleet, `nh os switch` for the local host alone. After she deploys, verify: ssh in, `systemctl --failed`, journalctl on the touched services.
- deploy-rs activates with magic rollback: a host that loses its network mid-activation reverts itself. A deploy that "hung then rolled back" means the new config broke connectivity, not that deploy-rs failed.
- Editing a 1Password secret in place requires restarting `op-secrets`, not just the consuming service (it then try-restarts the secret's `services`).
- Secrets go through `myNixOS.secrets` / `op-secrets` (token at `/etc/opnix-token`) — never interactive `op` prompts.
