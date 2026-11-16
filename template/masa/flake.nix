{
  description = "MasaCMS - Development Environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    lucee-nix = {
      url = "github:emotions-ch/lucee-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, ... }@inputs:
    inputs.flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          overlays = [
            inputs.lucee-nix.overlays.default
          ];
        };

        lucee = pkgs.mkTomcatLucee {
          luceeJar = "lucee7-zero";
          isMasa = true;
          # wwwroot is overlaid on a Masa managed by lucee-nix; pin one with e.g.
          # masa = pkgs.masaCMS.masa7_6_1;
        };

        startScript = pkgs.writeShellScriptBin "start-lucee" ''
          export CATALINA_HOME=${lucee}
          export CATALINA_BASE=./lucee-instance
          export JAVA_HOME=${pkgs.openjdk25}
          export CLASSPATH="$CATALINA_BASE/lib/*:$CATALINA_HOME/lib/*"

          if [ ! -f "$CATALINA_BASE/conf/server.xml" ]; then
            ${pkgs.lib.getExe initScript}
          else
            echo "Using existing Lucee instance at $CATALINA_BASE"
          fi

          ${pkgs.lib.getExe lucee.webrootTool} link "$PWD/wwwroot" "$CATALINA_BASE/webapps/ROOT"

          if [ ! -f ${cfConfig.dataSources.${project}.host}.secret ]; then
            echo "${cfConfig.dataSources.${project}.host}.secret not found!"
          else
            echo ""
            echo "------ Warmup ------"
            echo ""
            cp -f ${luceeManagerJson} $CATALINA_BASE/conf/lucee-manager.json
            mkdir -p $CATALINA_BASE/lucee-server/deploy
            cp -f ${cfConfigJSON} $CATALINA_BASE/lucee-server/deploy/.CFConfig.json

            # Copy all extensions to deploy folder
            ${pkgs.lib.concatMapStringsSep "\n            " (
              ext: "cp -f ${ext}/*.lex $CATALINA_BASE/lucee-server/deploy/"
            ) extensions}

            LUCEE_ENABLE_WARMUP=1 $CATALINA_BASE/bin/catalina.sh run
            echo ""
            echo "------ Warmup complete ------"
            echo ""

            DATASOURCE_SECRET=$(cat $PWD/${
              cfConfig.dataSources.${project}.host
            }.secret) $CATALINA_BASE/bin/catalina.sh run
          fi
        '';

        initScript = pkgs.writeShellScriptBin "init-lucee" ''
          export CATALINA_HOME=${lucee}
          export CATALINA_BASE=./lucee-instance

          if [ ! -f "$CATALINA_BASE/conf/server.xml" ]; then
            echo "Initializing Lucee instance directory at $CATALINA_BASE"

            mkdir -p "$CATALINA_BASE/"
            cp -r ${lucee}/** "$CATALINA_BASE/"

            ${pkgs.lib.getExe lucee.webrootTool} link "$PWD/wwwroot" "$CATALINA_BASE/webapps/ROOT"

            chmod -R u+w "$CATALINA_BASE"
            cp -f ${luceeManagerJson} $CATALINA_BASE/conf/lucee-manager.json

          else
            echo "Lucee instance already exists at $CATALINA_BASE"
            echo "Use 'start-lucee' to start the server"
          fi
        '';

        # Migrating a project that vendors Masa: lists the wwwroot files that are
        # just Masa's own (compared against the `masa` pinned above, so pin the
        # version the project vendors first); `-- --apply` deletes them.
        purgeScript = pkgs.writeShellScriptBin "purge-masa" ''
          exec ${pkgs.lib.getExe lucee.webrootTool} purge "$PWD/wwwroot" "$@"
        '';

        project = "myproject";
        cfConfigJSON = pkgs.writeText ".CFConfig.json" "${builtins.toJSON cfConfig}";

        # https://docs.lucee.org/recipes/configuration.html
        cfConfig = {
          dataSources = {
            ${project} = {
              name = project;
              class = "com.microsoft.sqlserver.jdbc.SQLServerDriver";
              bundleName = "org.lucee.mssql";
              dsn = "jdbc:sqlserver://{host}:{port}";
              id = "mssql";
              username = "username";
              password = "\${DATASOURCE_SECRET}"; # database password must be placed in a file called `${host}.secret` eg. db.test.example.com.secret
              host = "db.test.example.com";
              database = "${project}";

              port = "1433";
              connectionLimit = "-1";
              connectionTimeout = "10";
              liveTimeout = "15";

              metaCacheTimeout = "60000";

              blob = "true";
              clob = "true";
              validate = "false";
              storage = "false";
              allow = "511";
              custom = {
                trustServerCertificate = "true";
                SelectMethod = "direct";
                authentication = "SqlPassword";

                DATABASENAME = cfConfig.dataSources.${project}.database;
                applicationIntent = "ReadWrite";
                sendStringParametersAsUnicode = "true";
                authenticationScheme = "NativeAuthentication";
              };

              dbdriver = "MSSQL";

              paramDelimiter = ";";
              paramLeadingDelimiter = ";";
              paramSeparator = "=";
            };
          };
        };

        # production config for dockerImage
        # Inherit all database config from development except username, password, and host
        prodCfConfig = {
          dataSources = {
            ${project} = (
              cfConfig.dataSources.${project}
              // {
                # Override username, password, host, and port with environment variables
                username = "\${DATABASE_USERNAME}";
                password = "\${DATABASE_PASSWORD}";
                host = "\${DATABASE_HOST}";
                port = "\${DATABASE_PORT}";
              }
            );
          };
        };

        # to see all avialable extensions run:
        # nix eval github:emotions-ch/lucee-nix#lucee-extensions --apply builtins.attrNames
        extensions = [
          pkgs.luceeExtensions.org_lucee_mssql
          pkgs.luceeExtensions.image_extension
          pkgs.luceeExtensions.compress_extension
          # Masa's emailUtility uses <cfpop>; Lucee 7.1 moved the mail tags into this extension
          pkgs.luceeExtensions.mail_extension
          pkgs.luceeExtensions.esapi_extension
        ];

        # bound here rather than inline in `packages` so `checks` can reuse it
        dockerImage = pkgs.mkLuceeDockerImage {
          inherit
            lucee
            extensions
            project
            ;
          webapp = ./wwwroot; # your overrides, merged over the managed Masa
          cfConfig = prodCfConfig;

          # for GHCR integration
          name = "ghcr.io/example/${project}";
          imageConfig = {
            Labels = {
              "org.opencontainers.image.source" = "https://github.com/example/${project}";
            };
          };
        };

        # supplies configuration for lucee-manager in local development (entirely optional but useful if one is running multiple instances)
        # https://github.com/emotions-ch/lucee-manager/
        luceeManagerJson = pkgs.writeText ".lucee-manager.json" "${builtins.toJSON {
          project = project;
          domain = "${project}.local";
          # nginx.templateFile = ./nginx.conf; # uncomment if you have specific needs for your reverse proxy (MasaCMS rewriting is handled by isMasa)
        }}";

      in
      {
        devShells.default = pkgs.mkShell {
          name = "${project}-nix-dev";

          buildInputs = with pkgs; [
            openjdk25

            startScript
            initScript
            lucee.webrootTool
            purgeScript
          ];

          shellHook = ''
            echo "  start-lucee"
            echo ""
          '';
        };
        packages = {
          lucee = startScript;
          default = startScript;
          purge-masa = purgeScript;

          # Docker image for production deployment of a masa application
          dockerImage = dockerImage;
        };

        formatter = pkgs.nixfmt-tree;

        # the whole CI pipeline: formatting, plus a NixOS VM test that boots
        # the image and asserts Lucee serves. `nix flake check` runs both, so
        # developers get the same verdict locally that CI will give them.
        checks = pkgs.mkLuceeChecks {
          src = ./.;
          name = project;
          image = if pkgs.stdenv.hostPlatform.isLinux then dockerImage else null;
        };
      }
    );
}
