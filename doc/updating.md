# Updating Lucee

Lucee is built from source (`lucee/source.nix`) from a pinned commit of
[lucee/Lucee](https://github.com/lucee/Lucee). The pins live in
`lucee/source-definitions.nix` and are generated with `tools/update-lucee.sh`.

The old HTML-scraping updater (`tools/lucee-updater`) is gone: the redesign of
download.lucee.org made it silently emit empty catalogs. The replacement reads
machine-readable sources (Maven Central metadata, git refs, the core
MANIFEST.MF). Every failure is loud, and every change still goes through a
human diff: either your own, or the PR the updater opens on Gradient.

## Automatic update (`nix run .#update-lucee`)

```sh
nix run .#update-lucee                # update, then nix flake check -L
nix run .#update-lucee -- --no-test   # update only
```

Run it from the root of the checkout; it edits the files in `$PWD`. It runs
`tools/update-lucee.sh --auto`, which:

- reads the release versions from Maven Central and takes the newest release
  of every `major.minor` line >= 7.0 that already has an alias in
  `lucee/source.nix` or is newer than all of them,
- skips lines whose newest release is already pinned,
- resolves, verifies and prefetches each new release exactly like the manual
  path below, inserts it into `lucee/source-definitions.nix`, and fills in
  `mvnDepsHash` by building the fixed-output Maven deps once with the fake
  hash and taking the `got:` hash,
- points `lucee<major>_<minor>` (added if missing) and `lucee<major>` in the
  `aliases` of `lucee/source.nix` at the new pin when it is the newest of its
  line / major.

A release that fails (for example the branch head moved past the release) is
reported and left out, the other lines still land, and the run exits non-zero.
`./tools/update-lucee.sh --write <version> [rev]` does the same for one
version you name, including an explicit `rev`.

After the update the app tests the result: no diff means exit 0; otherwise it
runs `nix flake check -L` (format, Masa checks and the `image-health` VM test,
which boots an image on the `lucee7` alias) and builds every new pin. Inside a
Gradient exec job it does the same on the CI workers with `gradient build`
and only then opens a PR, see [CI](ci.md#scheduled-updates-gradient-21).

## Updating to a new Lucee release by hand

1. List available releases:

   ```sh
   ./tools/update-lucee.sh
   ```

2. Generate the pin snippet for the version you want:

   ```sh
   ./tools/update-lucee.sh 7.0.4.34
   ```

   The script resolves the head of the *release branch* (e.g. `7.0.4`), checks
   that its `loader/pom.xml` carries the exact non-SNAPSHOT version (git tags
   point at `-SNAPSHOT` commits, the branch head is the real release), and
   prefetches the source tree plus every file the build's ant `<get>` tasks
   would download (the 12 required `.lex` extensions, testbox, the stable
   loader jar).

   If the release branch head has already moved past the release (its pom
   says the next `-SNAPSHOT`), find the release commit (`git log` on the
   branch, usually a commit named "release", or the tag's `^{}` commit) and
   pass it as the second argument.

   Releases whose pom says `${revision}` (7.1.2 on) pin the release tag's
   commit instead, see [`${revision}` releases](#revision-releases-712-on).

3. Paste the snippet into `lucee/source-definitions.nix`. Attrs are keyed by
   full version (`lucee7_1_0_204`); if the new release is the new "Stable"
   on download.lucee.org, also bump the `aliases` set in `lucee/source.nix`
   (`lucee7`, `lucee7_0`, `lucee7_1`, ...).

4. Fill in `mvnDepsHash` by trust-on-first-use: leave the fake hash, run

   ```sh
   nix build .#legacyPackages.x86_64-linux.lucee-jars.lucee7
   ```

   and copy the `got: sha256-...` hash from the mismatch error into
   `mvnDepsHash`. Then build again — this run is fully offline and produces
   the full, light, and zero jars.

5. Sanity-check before committing:

   ```sh
   nix build .#checks.x86_64-linux.image-health
   ```

## Failure modes (all loud, by design)

- **`.lex` hash mismatch or 404** — one of the pinned extensions was
  republished upstream. `compress-extension` is pinned at a `-SNAPSHOT`
  version by Lucee itself, so this is expected eventually. Re-run
  `./tools/update-lucee.sh <version>` and take the new hash for that entry.
- **Stale `mvnDepsHash` after a toolchain bump** — the source build takes
  its JDK and Maven from the `nixpkgs-lucee-build` flake input, not from
  `nixpkgs`, so `nix flake update nixpkgs` (or a consumer's
  `inputs.nixpkgs.follows`) never touches it. Updating `nixpkgs-lucee-build`
  can change which Maven plugins get resolved. Because `lucee-mvn-deps` is
  fixed-output, a stale hash does not show up as a hash mismatch: the old
  dependency set is reused and the offline build fails with "Cannot access
  central in offline mode". Re-TOFU every `mvnDepsHash` after such an update.
  If a rebuilt set is not reproducible (hash mismatch on `--rebuild`), extend
  the `find ... -delete` normalization list in `lucee/source.nix`
  (`mvnDeps.installPhase`) for the new metadata file type.
- **pom says `-SNAPSHOT` at the branch head** — the release branch moved past
  the release commit. Find the commit whose pom matches the release version
  (`git log` on the branch) and use its sha as `rev` manually.
- **`<rev>` is not the commit tagged `<version>`** (`${revision}`
  releases only) — an explicit `rev` was passed that is not the release
  tag's commit. Leave the `rev` out; the tag is the release commit.
- **pom has qualifier `-SNAPSHOT`** (`${revision}` releases only) — the
  commit tagged with that number was a snapshot build, not the release
  (upstream tags every mainline build). Check the version on Maven Central.
- **classified extensions (Lucee 8)** — 8.0 lists extensions as
  `group:artifact:version:classifier` (`:lite`) and caches them as
  `mvn_<group>_<artifact>_<version>[_<classifier>].lex`. The `cacheEntries`
  the script writes only know the 7.x layout, so 8.x releases are refused
  (`--auto` reports them as failed and exits non-zero) until that is added.

## `${revision}` releases (7.1.2 on)

From 7.1.2 (and 8.0) Lucee uses CI-friendly Maven versions (LDEV-6516):
`loader/pom.xml` says `<version>${revision}</version>`, which defaults to
`<lucee.version.base>.0<lucee.version.qualifier>` (e.g. `7.1.2.0`). The
release workflow picks the next build number, runs Maven with
`-Drevision=<version>` and then puts an annotated tag `<version>` on the
commit it built, so no commit's pom ever names the release.

The updater still checks the release branch head first, so old-scheme
releases resolve exactly as before. Only when that pom does not name the
release does it look at the release tag's commit (`refs/tags/<version>^{}`);
if the pom there says `${revision}`, it:

- pins that commit as `rev` instead of the release branch head,
- verifies the pom's `lucee.version.base` matches and its
  `lucee.version.qualifier` is empty (a `-SNAPSHOT` qualifier means the tag
  marks a snapshot build, which is an error),
- writes `mvnRevision = true;` into the pin, which makes `lucee/source.nix`
  pass `-Drevision=<version>` to both the Maven deps and the offline build,
  so the jars and the `.lco` carry the release version,
- writes `luceeMvnRepo = true;`: the Lucee that the build boots to compile
  the CFML archives resolves Maven dependencies of the bundled extensions on
  its own (7.1.2.195: `protobuf-java` for the MySQL driver), which fails
  offline. With the flag, `LUCEE_MAVEN_LOCAL_REPOSITORY` points that
  resolver at `$TMPDIR/lucee-mvn` in both derivations; the Maven deps
  derivation stores it as `lucee-mvn/` next to `m2/` (so it is part of
  `mvnDepsHash`) and the offline build starts from that copy.

Extensions from 7.1.2 on are fetched by ant from Maven Central with
cdn.lucee.org as fallback; the updater mirrors that by probing Maven Central
first. `;since=...` attributes in `Require-Extension` are ignored.

## Prebuilt `-bin` jars (`lucee/definitions.nix`)

Only Lucee >= 7 is built from source. Older versions (lucee6) and
prebuilt-only artifacts (BETA builds) stay available as `-bin` attrs
(`lucee6-zero-bin`, `lucee7_1-BETA-zero-bin`, ...) fetched from
`https://cdn.lucee.org/<name>-<version>.jar`. To bump one, edit the version
in `lucee/definitions.nix` and TOFU the hash the same way.

## Extension catalog (`extensions/definitions.nix`)

The runtime extension catalog (`.lex` files placed into Docker images) is
still pinned by URL+hash from ext.lucee.org and updated by hand; the hashes
make any upstream change loud.

## MasaCMS (`masa/versions.nix`)

Masa releases are the stable tags of [MasaCMS/MasaCMS](https://github.com/MasaCMS/MasaCMS),
pinned in `masa/versions.nix` (version → hash + the `masa/patches/` it needs) and
turned into `pkgs.masaCMS.masa<version>` attrs by `masa/definitions.nix`. The newest
pin is `pkgs.masaCMS.default`.

```sh
nix run .#update-masa                                 # add new tags, then nix flake check -L
nix run .#update-masa -- --no-test                    # add new tags only
./tools/update-masa.sh --list                         # stable tags on GitHub
./tools/update-masa.sh --write                        # add new default-set tags to versions.nix
./tools/update-masa.sh --write <tag>                  # add a tag outside the default set
./tools/update-masa.sh --write --refresh              # regenerate versions.nix from scratch
./tools/update-masa.sh 7.6.2                          # print pins to stdout, write nothing
```

The default set is every stable tag from 7.2 on plus the last 7.1 build
(7.1 has ~430 build tags; add older ones by name if a project needs them).
`--write` is incremental: entries already in `masa/versions.nix` are kept and
only new tags are prefetched. `--refresh` prefetches everything again (with
tags: just those). Prefetching a tag gives the hash and lets the script
decide which patches the tree needs; a patch whose target is there but which
no longer applies is an error. The file is generated with
`lib.generators.toPretty` from the flake's nixpkgs and run through `nix fmt`.

A GitHub token is optional. The script takes `GH_TOKEN`, else
`GRADIENT_SECRET_GITHUB_TOKEN` (a Gradient secret named `github-token`), else
`gh auth token` when `gh` is installed, else it calls the API
unauthenticated. That is limited to 60 requests an hour: enough for the
incremental `--write` (a handful of tag-list pages plus one fetch per new
tag), not for a full `--refresh`.

`nix run .#update-masa` runs `--write` (extra arguments are passed on), then
tests like the Lucee app: `nix flake check -L` plus a build of every new
`masa<version>`, or on Gradient the same through `gradient build` before the
PR. By hand:

```sh
nix build .#legacyPackages.x86_64-linux.masa.default
nix flake check   # the image-health VM test boots an image on `default`
```
