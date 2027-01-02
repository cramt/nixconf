# Cockatrice card game server
{ ... }: {
  flake.nixosModules."services.servatrice" = { config, lib, pkgs, ... }:
  let
    servatricePkg = pkgs.cockatrice.overrideAttrs (final: prev: {
      pname = "servatrice";
      cmakeFlags = ["-DWITH_SERVER=1" "-DWITH_CLIENT=0" "-DWITH_ORACLE=0" "-DWITH_DBCONVERTER=0"];
    });
    configTemplate = pkgs.writeText "servatrice.ini.tpl" (lib.generators.toINI {} {
      server = {
        name = "Luna Cockatrice Server"; id = 1; host = "any"; port = 4747;
        number_pools = 1; websocket_host = "any"; websocket_port = 4748;
        websocket_number_pools = 1; statusupdate = 15000; writelog = 1;
        logfile = "/var/log/servatrice/servatrice.log"; logfilters = "";
        clientkeepalive = 1; max_player_inactivity_time = 15;
        requireclientid = false; requiredfeatures = "";
        officialwarnings = "Flamming,Spamming,Causing Drama,Abusive Language";
        idleclienttimeout = 3600;
      };
      authentication = {
        method = "password";
        password = "\${COCKATRICE_PASSWORD}";
        regonly = true;
      };
      database.type = "none";
      rooms = {
        method = "config";
        "roomList\\size" = 1;
        "roomList\\1\\name" = "General Room";
        "roomList\\1\\description" = "General Room";
      };
    });
    # envsubst renders an unset variable as empty, so a renamed 1Password
    # field would start the server with an empty password.
    render = pkgs.writeShellScript "servatrice-render-config" ''
      set -eu
      : "''${COCKATRICE_PASSWORD:?is unset or empty in the cockatriceEnv secret}"
      ${pkgs.envsubst}/bin/envsubst '$COCKATRICE_PASSWORD' < ${configTemplate} > /run/servatrice/servatrice.ini
    '';
  in {
    options.myNixOS.services.servatrice.enable = lib.mkEnableOption "myNixOS.services.servatrice";
    config = lib.mkIf config.myNixOS.services.servatrice.enable {
      myNixOS.secrets.cockatriceEnv = {
        reference = "op://Homelab/Cockatrice/envFile";
        services = ["servatrice"];
      };
      systemd.services.servatrice = {
        wantedBy = ["multi-user.target"];
        after = ["network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = {
          DynamicUser = true;
          # COCKATRICE_PASSWORD; the ini carries it, so it's rendered into the
          # private runtime dir at start rather than into the store.
          EnvironmentFile = config.myNixOS.secrets.cockatriceEnv.path;
          RuntimeDirectory = "servatrice";
          LogsDirectory = "servatrice";
          StateDirectory = "servatrice";
          Environment = ["HOME=/var/lib/servatrice"];
          ExecStartPre = render;
          ExecStart = "${servatricePkg}/bin/servatrice --config /run/servatrice/servatrice.ini --log-to-console";
          Restart = "on-failure";
        };
      };
      # 4748 (websocket) is reached through caddy; 4747 is the native client port.
      networking.firewall.allowedTCPPorts = [4747 4748];
    };
  };
}
