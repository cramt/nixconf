# luna overheating (Dec 2026)

luna's CPU cooler can't keep up with sustained load. Between Dec 9 and Dec 28
this caused btrfs corruptions, compiler segfaults, and a kernel hard lockup
that needed a forced reboot. Until someone fixes the cooler, luna runs the
`powersave` governor, which pins every core at 800 MHz
(`hosts/luna/configuration.nix`).

## Timeline

| Date | What |
|---|---|
| until Dec 8 | `powersave` governor. Cores at 800 MHz, peak 52C. Builds about 3x slower than callisto. |
| Dec 9 | Switched to `schedutil` for build speed. 100C (Tjmax) every day from then on. |
| Dec 18-26 | 60-80% of each busy day at 90C or higher, 15-40M throttle events per day. |
| Dec 25-27 | Four btrfs `write time tree block corruption detected` events on /pool. rustc/LLVM general protection faults during LTO builds. |
| Dec 27 | `bddf4320`: 3 GHz cap, memtest86+ boot entry, rasdaemon, heat alerts. The cap was measured at 60C with `stress-ng --cpu 8`. |
| Dec 28 01:02 | kswapd oops in `fscrypt_drop_inode` (garbage pointer `0x1`), which leaves an inode-cache lock held. |
| Dec 28 03:50 | `nix-store` soft-locks on CPU 7. It stays stuck for 7+ hours. |
| Dec 28 11:39 | `list_del corruption` (single bit flip, `...fb8` became `...fb9`), next to the 01:02 address. Every task that needs reclaim then locks up. Forced reboot. |
| Dec 28 | Back to `powersave`. |

## Evidence

All numbers come from luna's own Prometheus
(`node_hwmon_temp_celsius{instance="luna",chip="platform_coretemp_0",sensor="temp1"}`,
the package sensor).

Peak package temperature in the 10 minutes before each incident:

| Incident | CPU temp |
|---|---|
| 12-25 22:00 btrfs write-time corruption | 99C |
| 12-26 06:05 btrfs write-time corruption | 99C |
| 12-27 00:10 / 02:41 / 03:38 rustc/LLVM GPF | 100C |
| 12-27 11:31 btrfs write-time corruption | 100C |
| 12-28 01:02 kswapd oops | 77C |
| 12-28 03:50 nix-store lockup starts | 97C |
| 12-28 11:39 final lockup | no data, the box had stopped scraping |

7 of 8 incidents happened at 97-100C. The 77C one doesn't clear heat as the
cause: memory corrupted earlier can sit unnoticed until something walks it.

After the 3 GHz cap (Dec 27 14:37 to Dec 28 14:55) there were zero throttle
events, but the package still peaked at 97C and spent 14% of the time at 90C
or higher. Real load (`chancellor-logs` at ~700% CPU plus cargo builds) runs
hotter than the stress-ng test the cap was tuned on.

The `CpuAtTjmax` alert (95C or higher for 10 minutes) never fired after the
cap. The peaks are short spikes, not a 10-minute plateau.

## Why it's probably heat and not RAM

- All 4 DIMMs are stock Samsung `M378B1G73EB0-YK0` DDR3-1600 at 1.5V
  (`dmidecode -t memory`). There's no XMP and no overclock to back off.
- The corruption started on the day the clocks went up, not at some random
  point. It tracks the hot days, and stopped on the cool ones (Dec 15-16,
  Dec 22-23).
- A Haswell i7 running all cores at 3 GHz shouldn't reach 97C on a working
  cooler. Likely causes: dried paste, a clogged heatsink, a slow or dead fan,
  or a loose mount.

RAM isn't ruled out. There's no ECC, so rasdaemon and EDAC can't see DRAM bit
flips. Run the memtest86+ boot entry overnight while luna is cold. If it
passes cold, the RAM is fine.

## Damage to check

- btrfs scrub on 12-27 found one checksum error on
  `/pool/dev/tezzeret/shell/target/debug/deps/libzbus-63b2f1f4f15eff1e.rlib`.
  It's a build artifact, so delete it or rebuild.
- Run `btrfs scrub start /pool` again after the cooler fix to catch anything
  written during the hot window.
- The root SSD's ext4 (`/dev/sda3`) has one corrupted inode (#14433176,
  `EFSBADCRC`), found on Dec 28 when a deploy couldn't stat a file in a
  nixpkgs source tree. `nix-store --repair-path` can't remove a file it can't
  stat. I renamed the whole store path to
  `/nix/quarantine/5nkhmqz763hkvibmrjbwfapcvva1zmcx-source.bad-inode-14433176`
  (a rename on the same filesystem never touches the bad inode) and re-fetched
  a clean copy. tune2fs now reports "clean with errors". Run an offline fsck
  at the next reboot (boot once with `fsck.mode=force`), then delete
  `/nix/quarantine`.

## Getting back to schedutil

1. Fix the cooler: clean the heatsink, repaste, and check that the fan ramps
   up under load.
2. Switch to `schedutil` (keep the 3 GHz cap at first) and run an hour or more
   of rebuilds. Package temperature should stay under about 80C, with no
   throttles and no btrfs or GPF messages in `journalctl -k`.
3. Then try lifting the cap the same way.
