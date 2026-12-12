# Upstream drafts for memory-io.patch

Not filed yet. Target: DeterminateSystems/nix-src. The patch applies to
v3.24.5. The `BuildResult` JSON part would also fit NixOS/nix.

---

## PR: libstore: record a build's peak memory and block IO from its cgroup

With `use-cgroups`, `ChrootLinuxDerivationBuilder::killSandbox` calls
`linux::destroyCgroup`, which reads `cpu.stat` and then removes the
build's cgroup. The build's `memory.peak` and `io.stat` are in that same
cgroup, and the daemon already enables the `memory` and `io` controllers
for build cgroups. They are lost when the cgroup is removed. Nothing
outside the daemon can read them reliably, because the cgroup is gone by
the time the build's result is sent. Sampling the cgroup while the build
runs (for example through `QueryActiveBuilds`) misses the end of the
build, and a build's memory often peaks there, in the link.

This PR reads both files in `getCgroupStats`, next to `cpu.stat`:

- `memory.peak`: the most memory charged to the cgroup at once, in
  bytes. This includes page cache and tmpfs pages the build wrote. That
  is intended: a build whose scratch directory is on tmpfs needs that
  much RAM.
- `io.stat`: `rbytes`, `wbytes`, `rios` and `wios`, summed over devices.

`BuildResult` gets `memoryPeak` (`std::optional<uint64_t>`) and `blockIo`
(`std::optional<BuildResult::BlockIo>`). Each one is set only when its
file exists, which means only when the controller was enabled for the
build's cgroup. The JSON form carries them as `memoryPeak` and
`blockIo: {readBytes, writeBytes, readOps, writeOps}`, and the schema
documents them. Because of that, the `nix.build.result` that
`logBuildResult` logs includes them, and Determinate's daemon forwards it
to clients that negotiate `stringly-results`.

The worker protocol and serve protocol formats are unchanged, so old
clients and old daemons are not affected. Putting the fields on the
wire would need a new protocol version or feature. That can be a
separate change if anyone wants it.

Limitations:

- `io.stat` counts block-layer IO. Writes still dirty in the page cache
  when the build ends are not counted. They are written back later and
  charged to a cgroup that no longer exists.
- If the daemon cannot enable controllers at startup ("could not enable
  cgroup controllers because current cgroup ... is not process-free"),
  the fields are absent. They are not reported as zero. This happens, for
  example, after a restart with `KillMode=process` while workers of an
  older daemon are still in the service's cgroup.

Tests:

- `src/libstore-tests/data/build-result/success.json` and the
  `BuildResult` JSON round-trip test cover the new fields.
- `tests/nixos/cgroups` builds a derivation that holds about 200 MB of
  memory and writes 50 MB with fsync. It then checks the
  `nix.build.result` that the client gets through the daemon
  (`--log-format internal-json`): `memoryPeak` must be between 200 MB
  and 1 GB, `blockIo.writeBytes` at least 50 MB, and `blockIo.writeOps`
  above 0.

---

## Issue: the reply to `BuildPathsWithResults` has no CPU times (protocol 1.37)

Worker protocol 1.37 added `cpuUser` and `cpuSystem` to `BuildResult` on
the wire. In 3.24.5 (Nix 2.35) they are always empty in the reply to a
`drv^outputs` request. `nix build --json` on the building host also
prints `null` for them.

Cause: a `DerivationTrampolineGoal` answers that request. It builds a new
`BuildResult` from its subgoals' outcome
(`derivation-trampoline-goal.cc`, `doneSuccess(BuildResult::Success{...})`)
and copies neither the CPU times nor the start and stop times that the
building goal measured. The building goal's full result only reaches
clients through the logged `nix.build.result`.

Expected: the trampoline goal copies `timesBuilt`, `startTime`,
`stopTime`, `cpuUser` and `cpuSystem` (and `memoryPeak` and `blockIo`,
with the PR above) from the building goal's result.
