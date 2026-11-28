# Magisk's own knobs, which Nixup has no options for: Zygisk, the DenyList, and
# installing Magisk modules from zips in the Nix store. A single oneshot unit
# (magisk-setup) drives Magisk's CLI, the way apks.nix drives `pm`.
#
# None of this takes effect until the phone reboots (Zygisk and modules load at
# boot). A phone has no systemctl, so the unit can't restart anything; when it
# changes something it says so and asks for a reboot, like a changed secret does
# nothing until its consumer restarts.
#
# Why this exists here: passing Play Integrity (Google Wallet, bank apps,
# MobilePay/Vipps) on a rooted phone needs Zygisk on, a DenyList that names the
# apps to hide root from, and the Play Integrity Fix + Shamiko modules. See
# phones/phobos/configuration.nix for the concrete set.
{ ... }:
{
  nixupModules.magisk = { config, lib, ... }:
    let
      cfg = config.myNixup.magisk;
      state = "/var/lib/magisk-setup";
      active = cfg.zygisk != null || cfg.denylist != [ ] || cfg.modules != { };
    in
    {
      options.myNixup.magisk = {
        zygisk = lib.mkOption {
          type = lib.types.nullOr lib.types.bool;
          default = null;
          description = ''
            Zygisk on (true) or off (false); null leaves it as set by hand. A
            change only takes effect after a reboot. Zygisk is the prerequisite
            for Shamiko and Play Integrity Fix.
          '';
        };

        denylist = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "dk.danskebank.mobilepay" "com.google.android.gms" "com.android.vending" ];
          description = ''
            Package names added to Magisk's DenyList (the whole app, every
            process). Entries are only ever added here, never removed, so one
            taken out of this list stays until removed by hand. See
            [[enforceDenylist]] for whether Magisk acts on the list itself.
          '';
        };

        enforceDenylist = lib.mkOption {
          type = lib.types.nullOr lib.types.bool;
          default = null;
          description = ''
            "Enforce DenyList" (true) or off (false); null leaves it as set by
            hand. A change takes effect after a reboot.

            Off is the usual advice when Shamiko is installed, because Shamiko
            does the per-app unmounting itself (and hides more). But Shamiko's
            unmount did NOT fire for denylisted apps under Zygisk Next on phobos,
            leaving Magisk's and Nixup's own `/system/bin` + `/debug_ramdisk`
            mounts (strings "magisk"/"nixup") visible in the app's
            /proc/self/mountinfo — which Promon-shielded apps (MobilePay/Vipps)
            scan and then crash on. Enforce on makes magiskd do the native
            namespace unmount at process spawn, which strips the whole tmpfs tree
            (Nixup's binds sit on top of Magisk's /system/bin tmpfs, so they go
            with it). That is what makes MobilePay launch here.
          '';
        };

        modules = lib.mkOption {
          type = lib.types.attrsOf lib.types.package;
          default = { };
          example = lib.literalExpression ''{ playintegrityfix = <zip>; shamiko = <zip>; }'';
          description = ''
            Magisk modules to install, as zips in the store, by an arbitrary name
            used only for this unit's install stamp (not the module's own id).
            `magisk --install-module` installs or updates one; the module loads on
            the next boot. Reinstalled when the store path changes.
          '';
        };
      };

      config = lib.mkIf active {
        systemd.services.magisk-setup = {
          description = "Magisk Zygisk, DenyList and modules (myNixup.magisk)";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            StateDirectory = "magisk-setup";
          };
          script = ''
            reboot=
            failed=

            # Nixup units run with a Nix-only PATH, so the magisk applet (in
            # Android's /system/bin at runtime) isn't on it: find it by path.
            magisk=
            for m in /data/adb/magisk/magisk /system/bin/magisk /product/bin/magisk; do
              [ -x "$m" ] && { magisk=$m; break; }
            done
            [ -n "$magisk" ] || { echo "magisk binary not found" >&2; exit 1; }
          ''
          + lib.optionalString (cfg.zygisk != null) ''
            want=${if cfg.zygisk then "1" else "0"}
            have=$("$magisk" --sqlite "SELECT value FROM settings WHERE key='zygisk'" | sed -n 's/^value=//p')
            if [ "$have" != "$want" ]; then
              "$magisk" --sqlite "REPLACE INTO settings (key,value) VALUES('zygisk',$want)"
              echo "zygisk -> $want (reboot required)"
              reboot=1
            fi
          ''
          + lib.optionalString (cfg.enforceDenylist != null) ''
            want=${if cfg.enforceDenylist then "1" else "0"}
            have=$("$magisk" --sqlite "SELECT value FROM settings WHERE key='denylist'" | sed -n 's/^value=//p')
            if [ "$have" != "$want" ]; then
              "$magisk" --sqlite "REPLACE INTO settings (key,value) VALUES('denylist',$want)"
              echo "enforce denylist -> $want (reboot required)"
              reboot=1
            fi
          ''
          # Add each package not already listed. `magisk --denylist ls` prints
          # one `pkg|process` line per entry; match the package at the start.
          + lib.concatMapStrings (pkg: ''
            if ! "$magisk" --denylist ls 2>/dev/null | grep -q '^${pkg}'; then
              if "$magisk" --denylist add ${pkg} >/dev/null 2>&1; then
                echo "denylist + ${pkg}"
              else
                echo "denylist add ${pkg} failed" >&2
                failed=1
              fi
            fi
          '') cfg.denylist
          # Install/update each module when its store path differs from the stamp.
          # magisk runs the installer as root, so it can read the store zip (unlike
          # `pm`, which is why apks.nix streams instead).
          + lib.concatStrings (lib.mapAttrsToList (name: zip: ''
            if [ "$(cat ${state}/${name} 2>/dev/null)" != ${zip} ]; then
              echo "installing module ${name} from ${zip}"
              if "$magisk" --install-module ${zip}; then
                echo ${zip} > ${state}/${name}
                echo "module ${name} installed/updated (reboot required)"
                reboot=1
              else
                echo "module ${name} failed to install" >&2
                failed=1
              fi
            fi
          '') cfg.modules)
          + ''
            [ -z "$reboot" ] || echo "=== reboot phobos to load Zygisk/modules ==="
            [ -z "$failed" ] || { echo "magisk-setup had failures" >&2; exit 1; }
          '';
        };
      };
    };
}
