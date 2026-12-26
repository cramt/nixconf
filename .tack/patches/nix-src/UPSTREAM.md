# Upstream drafts for the nix-src patches

build-result-memory-io.patch: not filed yet. Target: DeterminateSystems/nix-src. The patch applies to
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

---

# builder-rpc-v0-backport.patch

Not for filing: everything in it is merged upstream. It carries, onto
v3.24.5 (Nix 2.35):

- NixOS/nix#16163 (`AddToStoreScanning`, `nix store add --scan`):
  c93fac6b7, c180cee5b, f5eea6462.
- NixOS/nix#15793 (`builder-rpc-v0`, `nix store submit-output`):
  55eea4554.
- 90bf3a0e7 (respect `builder-rpc-v0` when filling in and validating
  output env vars).

Adapted where Determinate differs: no `processDaemonConnection`
callback (the restricted daemon thread calls `processConnection` with
the new `RecursiveFlag` itself), Determinate's ops 48-50 and
`provenance` argument kept, `checkCAOutput` takes the `Activity` that
Determinate's hash-mismatch result needs, `derivations.cc` uses
`DerivationType` rather than upstream's later `Type` alias, and the
client sends the two new ops with `startOp()`, so they carry
Determinate's per-op trace context like every other op (written raw,
the daemon took the op's first argument for the trace context and
`nix store add --scan` failed). Not carried:
cc0dfb5a5 and 256a90139 (moves within upstream's later builder split).
Drop it when Determinate's base reaches Nix 2.36.

---

# pipelined-outputs.patch

## PR: libstore: let input-addressed `builder-rpc-v0` derivations submit outputs in place

`builder-rpc-v0` lets a builder submit outputs while it runs, but only
content-addressed ones it first adds with `nix store add`. A
multi-output input-addressed derivation has the same use for it: a
Rust crate's metadata (`.rmeta`) is done long before its codegen, and
a dependent that compiles against the crate needs only that. Making
the crate content-addressed to get there means dependents' `.drv`s
need resolving and every daemon needs `ca-derivations`.

This PR lets an input-addressed derivation that requires
`builder-rpc-v0` keep its output paths in its environment, as any
derivation does, and submit an output from there:

    mkdir $meta; ...
    nix store submit-output "$meta" meta

The daemon then registers that output while the build runs: it checks
its ownership, copies it out of the builder's reach (through
descriptors that never follow symlinks, since the builder can still
write to it), canonicalises the copy, scans references against the
inputs and the outputs submitted so far, applies the output checks,
and makes it valid. It refuses an undeclared output, a path that isn't
the output's, an output already submitted, one not written yet, and
one that refers to a sibling output not submitted yet. An output
already valid is accepted and kept. Outputs not submitted are
registered at the end as before; submitted ones stay valid if the
build fails later. In check and repair builds a submission only
records the output, which is compared or replaced at the end with the
rest. Content-addressed `builder-rpc-v0` derivations are unchanged.

Reusing `registerOutputs()` for one output takes a mode: every output
not submitted yet, from where the builder left it, or one output from
the copy. `checkOutputs()` gets the paths of the outputs it isn't
checking, so `allowedReferences = [ "out" ]` on an early output
resolves `out`.

The daemon also tells the client: a new worker protocol feature,
`pipelined-outputs`, gets a `STDERR_RESULT_STRINGLY` field
`nix.build.output-published` = `{"drvPath", "output", "outPath"}` on
the build's activity as each output becomes valid. Clients that don't
negotiate it get nothing new; `nix-daemon --stdio` negotiates it with
the daemon behind it and forwards it. A scheduler uses it to start
what needs only that output.

Tests: `tests/functional/dyn-drv/submit-in-place.sh` (an output valid
while the build waits on the test, the result through the daemon and
an ssh-ng `nix-daemon --stdio`, each refusal, failure after submitting,
a retry onto an already valid output, output checks and `--rebuild`)
and `submit-in-place-sandbox.sh` (the same in a sandbox).

Open questions for upstream:

- Should content-addressed submissions also be announced? They're
  valid when submitted, but only checked against the derivation at the
  end, so a client could start on an output the build then rejects.
- The copy costs a pass over the output (a reflink where the file
  system has them). Freezing the build's cgroup while registering in
  place would avoid it where cgroups are in use.
