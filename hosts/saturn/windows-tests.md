# defenestrate: what to verify on this boot

You're Claude Code on saturn's Windows side, under defenestrate's shell (no
explorer), started at logon as the testing half of a Claude Code session on
the Linux side, which rebooted the machine into here to check the latest
defenestrate fixes on real hardware. Nobody may be at the screen. Work
through the list and check what you can yourself: logs, registry, tasks,
`wsl.exe`, and the UI itself (PowerShell with UI Automation to find and
click controls, SendInput for keys and mouse, screenshots to look). Never
wait for an answer; what only a person could judge (how smooth something
looks) is **not checked**, unless Alex happens to answer. Don't fix anything
on this side: the fixes go into defenestrate (github.com/cramt/defenestrate)
from Linux. Your job is an accurate report.

Logs: `%LOCALAPPDATA%\defenestrate\` (`shell.log`, `apps.log` plus a `winget\`
folder of per-ID logs, `wsl.log`, `reboot.log`) and
`%ProgramData%\defenestrate\linux-first.log`.

## Report

Keep it on this disk, at `%USERPROFILE%\defenestrate-report\<yyyy-mm-dd>-<hh-mm>.md`:
over `\\wsl$` only creating new files has been reliable (renames silently
don't happen, and the last report stopped after its first item). The Last
step's script copies it to the Linux side, with the logs and your
transcript. Screenshots go in a `<report name>-media` folder next to it,
which the script copies too.

Create the report file before checking anything, and add each item as you
finish it: a run cut short still leaves what it found.

Per item: **pass**, **fail**, or **not checked**, plus the evidence (a log
line, command output, or what Alex saw). On a failure, quote the relevant log
lines. Paraphrasing loses the detail the fix needs. Put anything that looked
off but isn't on the list under "Also seen".

## New this boot

No reflash; `dfnstrate update` patched the WSL payload and the reboot task.
Why the last three boots never handed back: "Reboot to Linux" killed WSL's
VM with the Linux install still mounted, and btrfs writes back every 30 s,
so whatever was written to Linux in the last half minute (the report's
last items, the handoff rename) was lost, though it looked done from here.
The reboot task now unmounts it first (`dfn release`). Nothing for you to
check about that: the Linux side reads `reboot.log` afterwards with
`dfnstrate logs`. The rootfs changed, so this logon re-imported the
distro (`wsl.log`). Don't redo the older items below; only note anything
that broke. This boot tests the loop:

29. **You started on your own, with no setup questions,** and on this
    logon's copy of the plan: `%LOCALAPPDATA%\defenestrate\linux-files.txt`'s
    time is after this boot (`(Get-CimInstance Win32_OperatingSystem).LastBootUpTime`);
    quote both. Quote `skipDangerousModePermissionPrompt` from
    `~/.claude/settings.json` and the `C:/Users/cramt` entry in
    `~/.claude.json`.
31. **Default apps are off.** The shell no longer tries to open Settings
    (it can't start without explorer, last report): `shell.log` has no
    `default apps:` line this logon, and no `SystemSettings` process is
    hanging around (`Get-Process SystemSettings`). Quote both.

## New in this build: Smart App Control off, password never expires (defenestrate 40681b7)

On 2027-01-02 Windows came up grey: Smart App Control had moved itself from
evaluation to enforcing, and Code Integrity refused userinit's start of the
unsigned `defenestrate-shell.exe` right after logon (3077, 0xc0e90002),
while its cloud lookup still had no network. Nothing reached `shell.log`.
The same morning the password had expired (Windows' 42-day default).
`dfnstrate update` now writes SAC off into the offline SYSTEM hive, and the
boot queue's new `password` action makes the password never expire. If the
shell still doesn't start, the logon task logs why and starts explorer.

53. **SAC is off.** `HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy`:
    quote `VerifiedAndReputablePolicyState` (should be 0), `SAC_PreviousState`
    and `SAC_EnforcementReason`. Also quote any CodeIntegrity/Operational
    3077 or 3033 since this boot naming `defenestrate-shell`
    (`Get-WinEvent -FilterHashtable @{LogName='Microsoft-Windows-CodeIntegrity/Operational'; Id=3077,3033; StartTime=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime}`);
    there should be none.
54. **The password never expires.** `net user cramt` says "Password expires
    Never"; `net accounts` says "Maximum password age (days): Unlimited".
    Quote both, and `boot-machine.log`'s `password` lines (`cramt's password
    expires: never`).
55. **The shell started.** `shell.log` has this logon's `started` line (quote
    it, with the boot time), and `boot-user.log` has no `SHELL MISSING` line
    for this logon. If it does have one, quote it and the lines after it
    (the Code Integrity reason and SAC's value): that's the fallback, and
    explorer should be running (`Get-Process explorer`).

## New in this build: Shut down, and no hibernation (defenestrate 6e4c252)

On 2026-12-06 `dfnstrate update` refused the volume as "hibernated". It
wasn't: hiberfil.sys was zeroed and HiberbootEnabled was 0. The 2026-12-05
session ended about 80 s after boot without shutting down (no shutdown
events, ShutdownTime still 2026-12-03, no crash dump), so the NTFS log
wasn't closed. ntfs-3g gives that the same exit code as hibernation, and
`update` now tells them apart by hiberfil.sys. The launcher's only clean way
out used to be "Reboot to Linux", so it now lists "Shut down", and the
config turns hibernation off as well as Fast Startup.

50. **How the 2026-12-05 session ended.** The System log's Kernel-Power 41
    for that boot (`Get-WinEvent -FilterHashtable @{LogName='System';
    Id=41,6008} -MaxEvents 3 | Format-List TimeCreated,Message`, plus
    `$_.Properties` for 41): quote BugcheckCode, PowerButtonTimestamp and
    SleepInProgress. A non-zero PowerButtonTimestamp means the power button
    was held.
51. **Hibernation is off.** `HKLM\SYSTEM\CurrentControlSet\Control\Power`
    has HibernateEnabled and HibernateEnabledDefault = 0 (`boot-machine.log`
    shows the system import), `powercfg /a` says hibernation isn't available,
    and quote whether `C:\hiberfil.sys` still exists (`Get-Item -Force`).
    The value only takes effect from the boot after the import, so if it's
    still there, say so; that's not a failure yet.
52. **Shut down is in the launcher.** Ask Alex to tap Super and type "shut":
    "Shut down" is listed. Don't start it yourself unless the report is
    done and copied. If Alex uses it to leave Windows, the Linux side reads
    `shell.log`: `dfn release`, `wsl --shutdown` and `shutting down` lines.

## New in this build: fixed-size windows and title bars (defenestrate, after 02c478f)

2026-11-28 found two shell bugs. League's game still lost its bottom edge:
taking its title bar grew its client area under it (the game's own mapping
stayed at the old, shorter one), and asking it for its tile resized it
again. And windows were letterboxed at exactly their tile plus the
invisible borders (asked for 2559x1438, took 2573x1445; Firefox too),
because placing them read DWM's borders from before the title bar went. Now
a window whose app gave it no sizing border keeps its client area when the
title bar goes (the window shrinks around it) and is never resized, only
moved; and a window without a frame is placed by its window rect.

32. **League's game keeps one size, and its bottom edge works.** Open the
    League client next to another window, so it sits in a half-width tile,
    then start a game (windowed 2560x1440 in `game.cfg`). The game keeps its
    own title bar now: the shell no longer strips fixed-size windows, and
    places them by their client area, so the caption may sit above the
    monitor's top edge, out of sight. Quote its `shell.log` verdict and fit
    lines: at most one `letterboxed` line per real size change, with `took`
    its client size, and no shrinking `took` (2026-11-30 lost 10x10 per
    re-tile). Re-tile 5+ times (open and close a console next to it, switch
    workspaces and back) and quote its window rect, client rect and style
    each time: the client rect is the same size every time, centred in its
    tile and wholly on the monitor. Ask Alex, in game: can she click along
    the bottom edge, does the camera pan at the bottom and right edges, and
    does the cursor sit where the game draws it? If it still fails, ask how
    tall the dead strip is. Screenshot.
33. **Ordinary windows fill their tiles, with no false letterbox.** Open a
    cmd console (Super+T, then `claude` in it) and Firefox side by side,
    then a third window, then close the third: both fill their tiles edge
    to edge each time, and the console grows to its whole half when its
    tile does. `shell.log` has no `letterboxed` line for either. Any
    `asked for AxB, took CxD` line where CxD is AxB plus 14x7 (or any
    other small border) is this bug back: quote it with the window's style.
34. **PrintScreen opens the snip overlay.** Press PrintScreen (SendInput
    `VK_SNAPSHOT`, or ask Alex to press the physical key). The Snipping Tool's
    region overlay shows (screenshot). `shell.log` has `launched "ms-screenclip:":
    pid N (integrity 0x2000, uiAccess 0)`: it goes through a hidden
    `cmd /c start` now, because launched straight from the shell it came up at
    high integrity with uiAccess and never showed (2026-11-30). Quote it, and
    `Get-Process SnippingTool` with its integrity if it's running. Snip a region (drag across it): the snip is on the clipboard
    (`Get-Clipboard -Format Image` isn't empty) and a new file is in
    `Pictures\Screenshots`. If it launched but nothing showed, say so: the
    handler might need explorer. Win+Shift+S does the same.
49. **A minimised window leaves its tile.** With the League client next to
    a console, start a game (the client minimises itself) or minimise any
    tiled window: `shell.log` has `minimized by its app; out of the tiling`
    for it, the other tiles take its room, and no `took 160x28` line
    follows. Restoring it puts it back in the tiling.

1. **`\\wsl$` reaches the install from Windows.** `dir \\wsl$\defenestrate\linux\home\cramt`
   lists the Linux home. Before this fix, the elevated logon task's mounts
   didn't show to non-elevated programs.
2. **Files written over `\\wsl$` belong to cramt, not root.** After writing the
   report: `wsl.exe -d defenestrate -- ls -ln /linux/home/cramt/.local/share/defenestrate/reports/<file>`
   shows the same uid (1000) as `ls -lnd /linux/home/cramt` (the distro's
   busybox has no `stat`). On a fresh reflash, test a file written before
   anything restarted the distro by hand: the 2026-11-19 boot only passed
   after test 4's `wsl -t`.
3. **WSL stays up.** `%USERPROFILE%\.wslconfig` has `instanceIdleTimeout=-1`
   under `[general]`. Close every WSL program, wait 2+ minutes,
   `wsl.exe -l -v`: `defenestrate` is still Running and
   `\\wsl$\defenestrate\linux` still lists files.
4. **A restarted distro remounts.** `wsl.exe -t defenestrate`, then
   `dir \\wsl$\defenestrate\linux\home`: the install is back without a
   logon (that's `dfn boot` from wsl.conf).
5. **Discord installed through the unelevated retry, once.** winget now
   runs with `--no-upgrade`: no upgrade attempts, and no Discord error
   dialogs every minute. `apps.log` shows
   `Discord.Discord` failing elevated, then succeeding unelevated, and
   `winget\Discord.Discord.unelevated.*` exists. Discord starts. The
   scheduled task `defenestrate-apps` is gone (`schtasks /query /tn defenestrate-apps`
   errors), because it deletes itself once every app is in. If it's
   still there, list which IDs `apps.log` says are left.
6. **Discord's updater box floats, Discord's main window tiles.** Ask Alex.
   `shell.log` has a verdict line per new window; quote both Discord ones.
7. **Topmost windows float.** Anything always-on-top (a splash screen,
   Riot Client's loading box) floats. Quote the `shell.log` verdicts for
   whatever topmost windows appeared.
8. **Launcher.** Ask Alex to tap Super and open a few things: Firefox,
   Discord, "Linux terminal". All open. Not "Reboot to Linux": you run
   that same task yourself at the very end. The launcher now opens shortcuts through
   ShellExecuteEx, as explorer does.
9. **Dark mode.** `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize`:
   `AppsUseLightTheme` and `SystemUsesLightTheme` are both 0. Firefox and
   Settings-style windows are dark (ask Alex).

## New in this build: autostart (defenestrate 7727f16)

The shell now runs what explorer would at logon. You're the proof it ran
the config's line: it opened this console.

18. **The shell's autostart log.** `shell.log` has `autostart (...)` lines
    for this logon: the Run keys, Startup folders, then `autostart (config)`.
    Quote them. `reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Run`
    and the Startup folders (`shell:startup`) list what should have started;
    each entry there is running (`Get-Process`), or the log says why it isn't
    (disabled in Task Manager).
19. **Discord started at logon** if it registered itself in HKCU Run (it
    usually does after its first run).

## Round one fixes, to check they held

10. Monitor runs at 240 Hz, not 60 (`shell.log` lists displays; or ask Alex).
11. Fixed-size app windows (League/Riot client, installers) tile; real
    dialogs float.
12. Apps winget put on PATH work in a new console without a logout
    (`git --version`, `claude --version`).
13. Protected windows (a game with anti-cheat) tile.

## Firefox logged in like Linux (defenestrate 7059bfa, 02c478f)

39, 47 and 48 need only a `dfnstrate update` (Zen may stay open while it
runs); 40 needs a reflash. Mark each **not checked** until the Linux side
says it updated or flashed for it.

39. **After an update, Firefox is logged in.** 2026-11-26's run found
    Firefox logged out after an update, as update didn't seed then. Now
    `update` seeds Zen's logins into the profile Firefox opens
    (`Profiles\kiq5zat0.default-release`, which `installs.ini` names), once.
    After the next boot youtube.com shows Alex logged in with no clicks,
    and so does a site in the work container if there is one. Quote
    `profiles.ini`, `installs.ini`, the profile folder's file list and its
    `defenestrate-seed.txt`. A Google re-verify prompt counts as a pass; a
    logged-out page, a "Create profile" dialog or a profile other than
    kiq5zat0 is a fail. (On a fresh flash instead: `--no-keep` and an empty
    `~/.local/state/dfnstrate/persist/saturn-windows`, and the profile is
    `Profiles\defenestrate.default-release`.)
40. **Logins survive a reflash.** Before the second reflash, log into a
    site on Windows that Linux isn't logged into (note which), and shut
    down fully. After flashing with no flags, that site is still logged
    in, YouTube too, and the profile folder has the same name as before.
    No "older version of Firefox" dialog. If this fails, the fallback is
    enrolling 1Password at first logon.

47. **The seed kept what it replaced.** In the seeded profile,
    `defenestrate-seed-replaced` holds the profile's own `cookies.sqlite`
    (and its `-wal` if there was one), and `icacls` on the new
    `cookies.sqlite`: Alex, SYSTEM and Administrators, no Everyone. Firefox
    opened without a "profile missing or inaccessible" error, and
    `about:logins` lists Zen's saved passwords (or none if Zen has none).
48. **A second update doesn't seed again.** Log into a site on Windows that
    Linux isn't logged into (note which), shut down fully, and ask Alex to
    `dfnstrate update` again. Its output says the profile "was seeded
    before", and after the boot that site is still logged in.

## Never seen on real hardware yet

14. **AMD GPU driver.** Device Manager / `Get-PnpDevice -Class Display`
    shows the Radeon on AMD's driver, not "Microsoft Basic Display Adapter".
    `apps.log` has the Windows Update display-driver pass result.
15. **Animations.** Ask Alex whether tiling, maximize and workspace slides
    look smooth at 240 Hz or stutter.
16. **Linux stays first in boot order.** `linux-first.log` shows the startup
    task putting the Linux entry back first (or finding it already first).
17. **`wsl.linux.files` copy.** `wsl.log` shows the profile copies, and
    `%USERPROFILE%\.claude\CLAUDE.md` matches the Linux render (you're
    reading proof of this one).
35. **Fresh install: Windows Firefox has uBlock Origin, SponsorBlock,
    Vimium, Refined GitHub, 1Password, Bitwarden and Firefox Multi-Account
    Containers installed and enabled without clicking.** They come from
    enterprise policy in `HKLM\SOFTWARE\Policies\Mozilla\Firefox`
    (`ExtensionSettings`, `DisableTelemetry`); quote `reg query` of that key.
    Then start Firefox and check `about:policies` shows both as active with
    no errors tab, and `about:addons` lists all seven enabled (screenshot
    both). Only on a reflashed install; on an existing one, note it as not
    checked.

## Pointer speed and key repeat from Linux's (an update or a reflash)

defenestrate now converts nixconf's `myHomeManager.input` (cosmic-comp's
`input_default` shape: libinput flat,
speed 0.6042271248762552, so 1.6042x) and xkb repeat into the user's
registry, at install and, through the boot queue (below), on
`dfnstrate update`. If neither has happened since, the old hand-picked
values (MouseSensitivity 12, acceleration off) are still there: say so and
mark these **not checked**.

36. **The registry has the conversion.** `HKCU\Control Panel\Mouse`:
    MouseSpeed 1, MouseThreshold1/2 0, MouseSensitivity 10, and
    SmoothMouseXCurve/YCurve four equal steps (quote both as hex).
    `HKCU\Control Panel\Desktop`: Win8DpiScaling 1, LogPixels 96.
    `HKCU\Control Panel\Keyboard`: KeyboardDelay 1, KeyboardSpeed 25.
37. **Ratio measured, should be 1.00.** Run defenestrate's
    `bench/pointer/windows.ps1` (from the Linux checkout through `\\wsl$`)
    and ask Alex to do ten sideways strokes, stopping between them; quote
    its median px/count. On Linux, `bench/pointer/linux.py` with the same
    mouse gives the other figure (it's in the last report if Alex ran it,
    otherwise he runs it after the hand-back). Windows' median divided by
    Linux's should be 1.00 (±0.01). Expected on both: about 1.604. If
    Windows is off by exactly the display scale, Windows scales the curve
    differently than input.rs assumes.
38. **Nothing else changed with "Enhance pointer precision" on.** Ask Alex
    whether the pointer feels the same as on Linux, and whether any game's
    menu cursor feels different from before (some read the flag, or turn
    it off while they run, which would give them 1x instead of 1.6x).

## Boot queue: registry config through `dfnstrate update` (defenestrate boot-actions)

`update` now queues changed registry imports under
`C:\Windows\Setup\defenestrate\boot\machine` and `\user`, run once each
by the tasks `defenestrate-boot` (SYSTEM, startup) and
`defenestrate-boot-user` (the user, logon); logs
`%ProgramData%\defenestrate\boot-machine.log` and `boot-user.log`. An install
flashed before the queue gets the tasks registered by
`defenestrate-linux-first` at the first startup after the update
(`linux-first.log` says "registering the boot queue"), which also runs that
boot's machine phase; the user phase may then only run at the logon after.
Only check these after an `update`; on a fresh flash 41 and 42 still apply
(the image's own queue runs at its first boot).

41. **Each action ran once.** Quote both boot logs. `boot-machine.log`: one
    "running"/"done" pair each for the software, system and shell imports;
    `boot-user.log`: one for the user import, followed by an
    `SPI_SETKEYBOARDDELAY` and `SPI_SETKEYBOARDSPEED` line, and "in effect
    from the next logon" lines for LogPixels, Win8DpiScaling and every
    `Control Panel\Mouse` value (MouseSpeed, MouseSensitivity, the
    thresholds and both curves). There must be no `SPI_SETMOUSE` line: on
    2026-11-28 it switched Enhance pointer precision on mid-session over
    Windows' stock curve, which only reloads at logon. No "FAILED". `dir` both queue
    folders: every `.json` has a `.done` next to it. Also
    `schtasks /query /tn defenestrate-boot` and `defenestrate-boot-user`
    both exist.
42. **The keyboard is in effect without a logout, the pointer after one.**
    Item 36's values, and in PowerShell (not elevated) read the live ones:
    `Add-Type -Namespace T -Name S -MemberDefinition '[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint a, uint u, int[] p, uint f); [DllImport("user32.dll", EntryPoint="SystemParametersInfoW")] public static extern bool Get(uint a, uint u, ref int p, uint f);'`,
    then `$m = [int[]]::new(3); [T.S]::SystemParametersInfo(3,0,$m,0); $m`
    (in the session that imported a pointer change: what it was before,
    unchanged; after the next logon: 0 0 1), and `$v = 0; foreach ($a in 0x70, 0x16, 0x0A) { [void][T.S]::Get($a,0,[ref]$v,0); $v }`
    (MouseSensitivity 10 after that logon, KeyboardDelay 1, KeyboardSpeed
    25 at once). If the import changed the pointer, ask Alex to log out and
    in, then whether it feels flat and like Linux.
43. **A second boot runs nothing.** After a reboot into Windows with no
    `update` in between (ask Alex, or check the timestamps), both logs end
    in "nothing pending" and no action was run a second time.
44. **The queue's files are admin-only.** `icacls` on
    `C:\Windows\Setup\defenestrate\boot\user` and one `.reg` in it: SYSTEM
    and Administrators full, Users read and execute at most, no Everyone.

## Cursor lock and Firefox's second launch (defenestrate 0d23b4a)

45. **The game keeps the cursor locked.** In a League game (item 32), log
    `GetForegroundWindow` and `GetClipCursor` every 50 ms for a few
    minutes while Alex plays, as last boot's `cursor-clip.log` did. The
    clip stays the game's window rect and the foreground stays the game
    the whole time Alex doesn't Alt+Tab, including when she pushes the
    pointer against the left edge of the game's half for a few seconds
    (ask her to). With `focus_follows_cursor` on, `shell.log` has no
    focus change to the neighbour then. Then Alt+Tab out (the lock goes,
    expected) and back (it returns). Quote the samples around each switch
    and ask Alex whether the lock ever slipped without her switching.
46. **A second Firefox launch opens a window in the running one.** With
    the autostarted Firefox running, open Firefox from the launcher: a new
    window opens in the running Firefox, no "Close Firefox" dialog, and no
    second `firefox.exe` remains after 10 s. Quote `shell.log`'s
    `autostart` and `started`/`launched` lines for Firefox (each now says
    `integrity 0x..., uiAccess N`) and every `MozillaDialogClass` verdict
    line (now with its pid, and logged again if its title changes). Also
    quote `Get-CimInstance Win32_Process -Filter "name='firefox.exe'" |
    Select ProcessId,ParentProcessId,CreationDate,CommandLine`. If the
    dialog still comes: how long after the launch line (last time 5.26 s,
    Firefox's 5 s startup lock, meaning the first Firefox hadn't finished
    starting), which pid shows the untitled dialog at logon and what its
    title became, whether a `dialog 0x... was under tile(s)` line shows
    the shell lifting it, and whether that pid is the one holding up
    startup (it's still running and the browser window belongs to another
    pid, or the same one).

## Last step

Once the report is finished, run
`powershell -NoProfile -ExecutionPolicy Bypass -File ~/.claude/hand-back.ps1 -Report <the report's full path>`
and nothing else. It copies the report, its media folder, the Windows-side
logs and the Claude transcripts to the Linux side, then reboots to Linux.
Alex logs in there and picks the Linux session back up himself.
