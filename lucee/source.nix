# Build Lucee from source (github:lucee/Lucee) instead of fetching the
# prebuilt jar from cdn.lucee.org.
#
# Maven drives the build but the real work happens in ant/build-core.xml,
# which compiles the Java core, boots the freshly built Lucee to compile the
# CFML sources into .lar archives, and assembles the fat jar. The light and
# zero jars are produced by the same in-build Lucee run (upload_to_s3.cfm's
# createLight()); without DO_DEPLOY/S3 credentials in the environment that
# script only builds the variants locally and never talks to S3.
#
# Two derivations per version:
#  - a fixed-output "mvn deps" derivation that runs the full build once with
#    network to capture ~/.m2 (buildMavenPackage-style)
#  - the real offline build, seeded with that .m2 plus a pre-populated
#    ${rootDir}/cache/ (linkFarm of pinned .lex/testbox/stable-loader files,
#    which turns every ant <get> into a no-op)
#
# The whole build (JDK, Maven, stdenv, fetchers) comes from `buildPkgs`, the
# `nixpkgs-lucee-build` flake input, not from the consumer's nixpkgs: the
# mvnDepsHash pins only match the Maven they were captured with. Only the
# runtime side (flavor wrappers, Tomcat) uses `pkgs`.
{ lib
, pkgs
, buildPkgs
}:

let
  jdk = buildPkgs.jdk21; # upstream builds with 21, bytecode targets 11
  maven = buildPkgs.maven.override { jdk_headless = jdk; };

  definitions = import ./source-definitions.nix;

  mkCache =
    entries:
    buildPkgs.linkFarm "lucee-build-cache" (
      map
        (e: {
          inherit (e) name;
          path = buildPkgs.fetchurl { inherit (e) url hash; };
        })
        entries
    );

  mkLuceeSourceBuild =
    { version
    , rev
    , srcHash
    , mvnDepsHash
    , cacheEntries
    , mvnRevision ? false
    , luceeMvnRepo ? false
    , ...
    }:
    let
      src = buildPkgs.fetchFromGitHub {
        owner = "lucee";
        repo = "Lucee";
        inherit rev;
        hash = srcHash;
      };

      cache = mkCache cacheEntries;

      # - ${currentTime} only ends up in the lucee/version marker file inside
      #   the jar; pin it so rebuilds are stable.
      # - the test targets are gated with ant's if="testcases", which checks
      #   that the property is SET, not that it is true - so they can only be
      #   disabled by never defining it. Dropping the pom's <property> gives
      #   the same skip behaviour as upstream's `ant fast`. The CFML test
      #   suite would need live database services anyway.
      postPatch = ''
        substituteInPlace ant/build-utils.xml \
          --replace-fail 'new Date().getTime()' '"0"'
        substituteInPlace loader/pom.xml \
          --replace-fail '<property name="testcases" value="true" />' ""
      '';

      # - testbox.lar is only consumed by the (skipped) test run
      # - mvnRevision: from 7.1.2 the pom version is ${revision} (LDEV-6516)
      #   and defaults to <base>.0; upstream's release build passes the real
      #   version, so the jars and the .lco are named after it
      mvnFlags = "-B -DcompileTestBox=false" + lib.optionalString mvnRevision " -Drevision=${version}";

      # luceeMvnRepo: from 7.1.2 the Lucee booted inside the build resolves
      # Maven dependencies of the bundled extensions itself (e.g. protobuf-java
      # for the MySQL driver) into a repository under temp/, which ant deletes
      # at the end. Point it at $TMPDIR/lucee-mvn instead, capture that next
      # to ~/.m2 in mvnDeps and seed it for the offline build.
      luceeMvn = "$TMPDIR/lucee-mvn";

      seedBuildEnv = ''
        export HOME=$TMPDIR
        cp -rL ${cache} cache
        chmod -R u+w cache
      '';

      mvnDeps = buildPkgs.stdenv.mkDerivation ({
        pname = "lucee-mvn-deps";
        inherit version src postPatch;
        nativeBuildInputs = [ jdk maven ];

        buildPhase = ''
          runHook preBuild
          ${seedBuildEnv}
          cd loader
          mvn package ${mvnFlags} -Dmaven.repo.local=$TMPDIR/m2
          cd ..
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          find $TMPDIR/m2 -type f \
            \( -name '*.lastUpdated' \
            -o -name 'resolver-status.properties' \
            -o -name '_remote.repositories' \
            -o -name 'maven-metadata-*.xml' \) -delete
          mkdir -p $out
          cp -r $TMPDIR/m2 $out/m2
          runHook postInstall
        '';

        dontFixup = true;
        outputHashAlgo = "sha256";
        outputHashMode = "recursive";
        outputHash = mvnDepsHash;
      } // lib.optionalAttrs luceeMvnRepo {
        preBuild = ''
          export LUCEE_MAVEN_LOCAL_REPOSITORY=${luceeMvn}
        '';
        postInstall = ''
          mkdir -p ${luceeMvn}
          find ${luceeMvn} -type f \
            \( -name '*.lastUpdated' \
            -o -name 'resolver-status.properties' \
            -o -name '_remote.repositories' \
            -o -name 'maven-metadata-*.xml' \) -delete
          cp -r ${luceeMvn} $out/lucee-mvn
        '';
      });
    in
    buildPkgs.stdenv.mkDerivation ({
      pname = "lucee-source";
      inherit version src postPatch;
      nativeBuildInputs = [ jdk maven ];

      passthru = { inherit mvnDeps cache; };

      buildPhase = ''
        runHook preBuild
        ${seedBuildEnv}
        cp -r ${mvnDeps}/m2 $TMPDIR/m2
        chmod -R u+w $TMPDIR/m2
        cd loader
        mvn package --offline ${mvnFlags} -Dmaven.repo.local=$TMPDIR/m2
        cd ..
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        mkdir -p $out
        cp loader/target/lucee-${version}.jar $out/lucee.jar
        cp loader/target/lucee-light-${version}.jar $out/lucee-light.jar
        cp loader/target/lucee-zero-${version}.jar $out/lucee-zero.jar
        cp loader/target/${version}.lco $out/lucee.lco
        runHook postInstall
      '';
    } // lib.optionalAttrs luceeMvnRepo {
      preBuild = ''
        export LUCEE_MAVEN_LOCAL_REPOSITORY=${luceeMvn}
        cp -r ${mvnDeps}/lucee-mvn ${luceeMvn}
        chmod -R u+w ${luceeMvn}
      '';
    });

  flavors = {
    "" = {
      name = "lucee";
      file = "lucee.jar";
      description = "Lucee jar file without dependencies Lucee needs to run (built from source)";
    };
    "-light" = {
      name = "lucee-light";
      file = "lucee-light.jar";
      description = "Lucee Jar file without any Extensions bundled, \"Lucee light\" (built from source)";
    };
    "-zero" = {
      name = "lucee-zero";
      file = "lucee-zero.jar";
      description = "Lucee Jar file without any Extensions bundled or doc and admin bundles, \"Lucee zero\" (built from source)";
    };
  };

  mkFlavor =
    { build, flavor, version, javaVersion, tomcatPackage }:
    pkgs.stdenv.mkDerivation {
      inherit (flavor) name description;
      inherit version;
      passthru = { inherit tomcatPackage javaVersion build; };
      dontUnpack = true;
      installPhase = ''
        mkdir -p $out
        ln -s ${build}/${flavor.file} $out/lucee.jar
      '';
    };

  mkJarsFor =
    defName: def:
    let
      build = mkLuceeSourceBuild def;
    in
    lib.mapAttrs'
      (suffix: flavor:
      lib.nameValuePair "${defName}${suffix}" (mkFlavor {
        inherit build flavor;
        inherit (def) version javaVersion;
        tomcatPackage = pkgs.tomcat11;
      }))
      flavors;

  versionedJars = lib.concatMapAttrs mkJarsFor definitions;

  # Friendly aliases -> the newest release of each line; lucee7 is the newest
  # 7.x pin overall. Moved by tools/update-lucee.sh --write / --auto.
  aliases = {
    lucee7 = "lucee7_1_2_195";
    lucee7_0 = "lucee7_0_5_41";
    lucee7_1 = "lucee7_1_2_195";
  };

  aliasJars = lib.concatMapAttrs
    (alias: target:
      lib.mapAttrs'
        (suffix: _: lib.nameValuePair "${alias}${suffix}" versionedJars."${target}${suffix}")
        flavors)
    aliases;

in
{
  jars = versionedJars // aliasJars;
}
