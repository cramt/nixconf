{ ... }: {
  flake.nixosModules."services.postgres" = {
    lib,
    config,
    pkgs,
    ...
  }: let
    cfg = config.myNixOS.services.postgres;
    site = import ../../myLib/site.nix;
    port = config.port-selector.ports.postgresql;
  in {
    options.myNixOS.services.postgres = {
      enable = lib.mkEnableOption "myNixOS.services.postgres";
      applicationUsers = lib.mkOption {
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              name = lib.mkOption {
                type = lib.types.str;
                description = "name";
              };
              passwordFile = lib.mkOption {
                type = lib.types.nullOr lib.types.path;
                default = null;
                description = "path to file containing the password";
              };
              open = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "open outside";
              };
            };
          }
        );
        description = ''
          users
        '';
      };
      dataDir = lib.mkOption {
        type = lib.types.str;
      };
    };
    config = lib.mkIf cfg.enable {
      myNixOS.secrets.postgresPassword = {
        reference = "op://Homelab/Postgres/password";
        services = ["postgresql"];
        owner = "postgres";
        group = "postgres";
      };
      port-selector.set-ports."5432" = "postgresql";
      networking.firewall.allowedTCPPorts = [port];
      services.postgresql = {
        enable = true;
        package = pkgs.postgresql_16;
        ensureDatabases = builtins.map (x: x.name) cfg.applicationUsers;
        enableTCPIP = true;
        settings = {
          ssl = true;
        };
        settings.port = port;
        ensureUsers =
          builtins.map (x: {
            name = x.name;
            ensureDBOwnership = true;
            ensureClauses = {
              login = true;
            };
          })
          cfg.applicationUsers;
        # Tailnet and LAN only. postgres.${site.domain} points straight at the
        # home line and 5432 reached luna from the internet: 1270 rejected logins
        # from ~20 public IPs in the 8 days before 2027-01-02. With no hba line
        # for them, outside clients are turned away before any password check.
        authentication = lib.strings.concatMapStrings (x:
          if x.open
          then ""
          else
            lib.concatMapStrings (cidr: ''
              hostssl ${x.name} ${x.name} ${cidr} scram-sha-256
            '') ([site.lan_cidr] ++ site.tailnet_cidrs))
        cfg.applicationUsers;
        dataDir = cfg.dataDir;
      };
      systemd.services.postgresql = {
        preStart = lib.mkAfter ''
          mkdir -p ${cfg.dataDir}
          if ! test -e ${cfg.dataDir}/server.key; then
              ${pkgs.openssl}/bin/openssl req -new -x509 -days 365 -nodes -text -out ${cfg.dataDir}/server.crt -keyout ${cfg.dataDir}/server.key -subj "/CN=postgres.${site.domain}"
              chmod 0400 ${cfg.dataDir}/server.key
          fi
        '';
        postStart = lib.mkAfter ''
          POSTGRES_PASSWORD=$(cat ${config.myNixOS.secrets.postgresPassword.path})
          ${config.services.postgresql.package}/bin/psql -c "ALTER USER \"postgres\" WITH PASSWORD '$POSTGRES_PASSWORD';" -d postgres
          ${lib.strings.concatMapStrings (x:
            if x.passwordFile == null
            then ""
            else ''
              USER_PASSWORD=$(cat ${x.passwordFile})
              ${config.services.postgresql.package}/bin/psql -c "ALTER USER \"${x.name}\" WITH PASSWORD '$USER_PASSWORD';" -d postgres
            '')
          cfg.applicationUsers}
        '';
      };
    };
  };
}
