{
  description = "Lucee NixOS Module - Development Environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Toolchain (JDK, Maven) for the Lucee source build. Deliberately separate from
    # `nixpkgs` so a consumer's `follows` does not change it: the mvnDepsHash pins
    # only match the Maven they were captured with.
    nixpkgs-lucee-build.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    lucee-dockerfiles = {
      url = "github:lucee/lucee-dockerfiles";
      flake = false;
    };
  };

  outputs =
    { self
    , nixpkgs
    , nixpkgs-lucee-build
    , flake-utils
    , treefmt-nix
    , lucee-dockerfiles
    ,
    }:
    let
      # Define overlay outside system scope to avoid circular dependency
      luceeOverlay =
        final: prev:
        let
          luceeUtils = import ./lucee {
            inherit (final) lib;
            pkgs = final;
            buildPkgs = nixpkgs-lucee-build.legacyPackages.${final.stdenv.hostPlatform.system};
            inherit lucee-dockerfiles;
          };
          extensionUtils = import ./extensions {
            inherit (final) lib;
            pkgs = final;
          };
          masaUtils = import ./masa {
            inherit (final) lib;
            pkgs = final;
          };

          mkTomcatLucee =
            pkgs:
            { luceeJar
            , baseDir ? "ROOT"
            , port ? 8888
            , tomcatPackage ? luceeUtils.jar.lucee7-zero.tomcatPackage
            , isMasa ? false
            , # Masa the project's wwwroot is overlaid on; null means wwwroot is all of Masa.
              masa ? masaUtils.versions.default
            ,
            }:
            luceeUtils.mkTomcatLucee {
              inherit
                luceeJar
                port
                baseDir
                tomcatPackage
                isMasa
                masa
                ;
            };

          mkLuceeDockerImage =
            { lucee
            , extensions ? [ ]
            , cfConfig
            , project
            , webapp
            , LUCEE_JAVA_OPTS ? "-Xms64m -Xmx512m"
            , javaPackage ? final.openjdk25_headless
            , tag ? "latest"
            , name ? project
            , imageConfig ? { }
            , # pkgs.dockerTools.streamLayeredImage.config for stuff like labels
            }:
            import ./docker {
              pkgs = final;
              inherit
                lucee
                extensions
                cfConfig
                project
                webapp
                LUCEE_JAVA_OPTS
                javaPackage
                tag
                name
                imageConfig
                ;
            };

          # NixOS VM test that boots an mkLuceeDockerImage result and asserts Lucee serves.
          mkLuceeImageTest = args: import ./docker/test.nix ({ pkgs = final; } // args);

          # The standard `checks` output for a project. See ./checks.nix.
          mkLuceeChecks = args: import ./checks.nix ({ pkgs = final; } // args);
        in
        {
          # Here we pass `final` (the final pkgs set) to our generator
          mkTomcatLucee = mkTomcatLucee final;
          luceeJars = luceeUtils.jar;
          mkLuceeExtension = extensionUtils.mkLuceeExtension;
          luceeExtensions = extensionUtils.extensionDefinitions;
          mkLuceeDockerImage = mkLuceeDockerImage;
          mkLuceeImageTest = mkLuceeImageTest;
          mkLuceeChecks = mkLuceeChecks;
          masaCMS = masaUtils.versions;
          inherit (masaUtils) mkMasa mkMasaWebroot;
        };
    in
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ]
      (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ luceeOverlay ];
          };

          # Eval the treefmt modules from ./treefmt.nix
          treefmtEval = treefmt-nix.lib.evalModule pkgs ./treefmt.nix;

          selfTest = import ./docker/selftest.nix { inherit pkgs; };
        in
        {
          # Development shell
          devShells.default = pkgs.mkShell {
            name = "lucee-nix-dev";

            buildInputs = with pkgs; [
              jq
              openjdk
            ];

            shellHook = ''
              echo "  nix fmt                    - Format Nix files"
              echo "  ./tools/update-lucee.sh    - Update Lucee source pins (see doc/updating.md)"
              echo ""
            '';
          };

          # Packages
          packages = {
            default = self.packages.${system}.stable;

            stable = pkgs.mkTomcatLucee { luceeJar = "lucee7-zero"; };
          };

          # `packages` may only hold flat derivations
          legacyPackages = {
            lucee-extensions = pkgs.luceeExtensions;
            lucee-jars = pkgs.luceeJars;
            masa = pkgs.masaCMS;
          };

          formatter = treefmtEval.config.build.wrapper;

          # Self-writing updaters, also Gradient exec jobs (see doc/updating.md)
          apps = import ./tools/apps.nix { inherit pkgs; };

          # for `nix flake check`
          checks = {
            formatting = treefmtEval.config.build.check self;
          }
          // import ./masa/checks.nix {
            inherit pkgs;
            masaLucee = selfTest.lucee;
            plainLucee = self.packages.${system}.stable;
          }
          // import ./docker/checks.nix {
            inherit pkgs;
            masaImage = selfTest.image;
          }
          # NixOS tests need a linux guest; the system list also covers darwin.
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            inherit (selfTest) image-health;
          };
        }
      )
    // {
      # Expose overlay at flake level
      overlays.default = luceeOverlay;

      templates = import ./template { inherit self; };
    };
}
