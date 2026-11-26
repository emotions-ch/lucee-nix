#!/usr/bin/env bash
# Generate lucee/source-definitions.nix entries for Lucee releases.
#
# Usage:
#   ./tools/update-lucee.sh                    # list available release versions
#   ./tools/update-lucee.sh 7.0.4.34           # print the pin snippet for a version
#   ./tools/update-lucee.sh 7.1.0.204 <rev>    # pin an explicit commit (when the
#                                              # release branch head moved on)
#   ./tools/update-lucee.sh 7.1.2.195          # ${revision} release: pins the
#                                              # commit of the release tag
#   ./tools/update-lucee.sh --write 7.0.4.34 [rev]
#                                              # write the pin, its mvnDepsHash
#                                              # and the aliases in place
#   ./tools/update-lucee.sh --auto             # --write the newest release of
#                                              # every line that is not pinned yet
#
# The snippet mode prints the attrset to stdout with a fake mvnDepsHash; paste
# it into lucee/source-definitions.nix yourself and build once to get the real
# hash (see doc/updating.md). --write and --auto do both steps themselves and
# point the lucee<major>_<minor> and lucee<major> aliases in lucee/source.nix
# at the new pin when it is the newest of its line / major. A line that fails
# is reported and left out; --auto still writes the others and exits non-zero.
set -euo pipefail

MAVEN_META="https://repo1.maven.org/maven2/org/lucee/lucee/maven-metadata.xml"
REPO="https://github.com/lucee/Lucee"
RAW="https://raw.githubusercontent.com/lucee/Lucee"
EXT_MAVEN="https://repo1.maven.org/maven2/org/lucee"
EXT_CDN="https://cdn.lucee.org/org/lucee"
FAKE_HASH="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEFS="$ROOT/lucee/source-definitions.nix"
SOURCE="$ROOT/lucee/source.nix"
PIN_DONE=0

stable_versions() {
  curl -fsSL "$MAVEN_META" | sed -n 's/.*<version>\(.*\)<\/version>.*/\1/p' | grep -v -- '-RC\|-BETA\|-ALPHA\|-SNAPSHOT'
}

pom_version_of() {
  sed -n '/<artifactId>lucee<\/artifactId>/{n;s/.*<version>\(.*\)<\/version>.*/\1/p;}' <<<"$1" | head -n1
}

pom_property() {
  sed -n "s|.*<$2>\(.*\)</$2>.*|\1|p" <<<"$1" | head -n1
}

# the commit a release tag points at (peeled for annotated tags), empty if none
tag_commit() {
  local refs
  refs=$(git ls-remote "$REPO" "refs/tags/$1" "refs/tags/$1^{}")
  awk '$2 ~ /\^\{\}$/ { peeled = $1 } { plain = $1 } END { print (peeled != "" ? peeled : plain) }' <<<"$refs"
}

# Resolve, verify and prefetch one release and print its attrset. With
# with_comments=1 it is the paste-ready snippet of the plain mode.
#
# From 7.1.2 on (LDEV-6516) the pom version is ${revision} and upstream's
# release build passes -Drevision=<version>, then tags the built commit with
# the numeric version. For those the release commit is the tag's commit and
# the pin gets mvnRevision = true, plus luceeMvnRepo = true for the Maven
# artifacts the in-build Lucee resolves itself (see lucee/source.nix).
attrset() {
  local version="$1" with_comments="$2" rev pom tag_rev tag_pom mvn_revision=0
  local branch="${version%.*}" numeric="${version%%-*}" qualifier=""
  [[ "$version" != *-* ]] || qualifier="-${version#*-}"

  if [[ $# -ge 3 ]]; then
    rev="$3"
    echo "==> Using explicit rev $rev" >&2
  else
    echo "==> Resolving head of release branch $branch" >&2
    rev=$(git ls-remote "$REPO" "refs/heads/$branch" | cut -f1)
    if [[ -z "$rev" ]]; then
      echo "ERROR: branch $branch not found on $REPO" >&2
      exit 1
    fi
    echo "    $rev" >&2
  fi

  echo "==> Verifying loader/pom.xml at $rev says $version (non-SNAPSHOT)" >&2
  pom=$(curl -fsSL "$RAW/$rev/loader/pom.xml")
  pom_version=$(pom_version_of "$pom")
  if [[ "$pom_version" != "$version" && $# -lt 3 ]]; then
    tag_rev=$(tag_commit "$numeric")
    if [[ -n "$tag_rev" ]] && tag_pom=$(curl -fsSL "$RAW/$tag_rev/loader/pom.xml") \
      && [[ "$(pom_version_of "$tag_pom")" == "\${revision}" ]]; then
      echo "==> pom of release tag $numeric says \${revision} (LDEV-6516), taking its commit" >&2
      echo "    $tag_rev" >&2
      rev="$tag_rev"
      pom="$tag_pom"
      pom_version="\${revision}"
    fi
  fi

  if [[ "$pom_version" == "\${revision}" ]]; then
    mvn_revision=1
    echo "==> Verifying $rev is the commit tagged $numeric and its pom builds $version with -Drevision" >&2
    tag_rev=$(tag_commit "$numeric")
    if [[ "$rev" != "$tag_rev" ]]; then
      echo "ERROR: $rev is not the commit tagged $numeric ('${tag_rev:-no such tag}')." >&2
      echo "Upstream tags the commit each \${revision} release was built from;" >&2
      echo "pin that commit (leave out the rev argument)." >&2
      exit 1
    fi
    pom_base=$(pom_property "$pom" lucee.version.base)
    pom_qualifier=$(pom_property "$pom" lucee.version.qualifier)
    if [[ "$pom_base" != "${numeric%.*}" || "$pom_qualifier" != "$qualifier" ]]; then
      echo "ERROR: pom at $rev has base '$pom_base' and qualifier '$pom_qualifier'," >&2
      echo "so the build tagged $numeric was $pom_base.${numeric##*.}$pom_qualifier, not $version." >&2
      exit 1
    fi
  elif [[ "$pom_version" != "$version" ]]; then
    echo "ERROR: pom at $rev says '$pom_version', expected '$version'." >&2
    echo "The release commit may not be the branch head; find the commit whose" >&2
    echo "pom matches (git log on the branch, or the release tag's ^{} commit)" >&2
    echo "and pass it as the second argument." >&2
    exit 1
  fi

  echo "==> Prefetching source tree" >&2
  src_hash=$(nix flake prefetch "github:lucee/Lucee/$rev" --json | sed -n 's/.*"hash":"\([^"]*\)".*/\1/p')

  prefetch() {
    nix store prefetch-file --json "$1" | sed -n 's/.*"hash":"\([^"]*\)".*/\1/p'
  }

  echo "==> Reading Require-Extension from core MANIFEST.MF" >&2
  # unwrap 72-byte manifest continuation lines (leading space), then pull the key
  extensions=$(curl -fsSL "$RAW/$rev/core/src/main/java/META-INF/MANIFEST.MF" \
    | sed -e ':a' -e 'N' -e '$!ba' -e 's/\r//g' -e 's/\n //g' \
    | sed -n 's/^Require-Extension: *//p' \
    | tr ',' '\n' | sed 's/^ *//;s/ *$//' | grep .)

  # which repo ant fetches each extension from is hardcoded per extension in
  # build-extensions.xml (src="${extURLMaven}${extFooGroupPath}..." vs
  # ${extURLCDN}); the copies can differ between mirrors, so mirror the choice
  build_ext=$(curl -fsSL "$RAW/$rev/ant/build-extensions.xml")
  if grep -q 'ExtensionFilename}' <<<"$build_ext" || cut -d';' -f1 <<<"$extensions" | grep -q ':.*:.*:'; then
    echo "ERROR: $version uses classified extensions (group:artifact:version:classifier)" >&2
    echo "and mvn_<group>_<artifact>_<version>[_<classifier>].lex cache names in" >&2
    echo "ant/build-extensions.xml (Lucee 8). The cacheEntries this script writes" >&2
    echo "do not cover that layout yet." >&2
    exit 1
  fi
  camelcase() {
    local out="" part
    for part in ${1//-/ }; do out+="${part^}"; done
    printf '%s' "$out"
  }

  cache_lines=""
  while IFS=: read -r group artifact ext_version; do
    ext_version="${ext_version%%;*}"
    prop="ext$(camelcase "$artifact")GroupPath"
    if grep -q "extURLCDN}\${$prop}" <<<"$build_ext"; then
      base="cdn"
      url="$EXT_CDN/$artifact/$ext_version/$artifact-$ext_version.lex"
    elif grep -q "extURLMaven}\${$prop}" <<<"$build_ext"; then
      base="mvn"
      url="$EXT_MAVEN/$artifact/$ext_version/$artifact-$ext_version.lex"
    elif grep -q '<macrodef name="download-extension">' <<<"$build_ext"; then
      # 7.1.2+: every extension tries Maven Central first, then cdn.lucee.org
      url="$EXT_MAVEN/$artifact/$ext_version/$artifact-$ext_version.lex"
      if curl -fsIL -o /dev/null "$url"; then
        base="mvn"
      else
        base="cdn"
        url="$EXT_CDN/$artifact/$ext_version/$artifact-$ext_version.lex"
      fi
    else
      echo "ERROR: no <get> for \${$prop} found in ant/build-extensions.xml" >&2
      echo "(the naming scheme may have changed; check the file at $rev)" >&2
      exit 1
    fi
    echo "==> Prefetching $artifact-$ext_version.lex ($base)" >&2
    hash=$(prefetch "$url")
    cache_lines+="        (lex $base \"$artifact\" \"$ext_version\" \"$hash\")\n"
  done <<<"$extensions"

  echo "==> Reading testbox/stableLoader pins from ant/build-core.xml" >&2
  build_core=$(curl -fsSL "$RAW/$rev/ant/build-core.xml")
  testbox_version=$(sed -n 's/.*name="testboxVersion" value="\([^"]*\)".*/\1/p' <<<"$build_core")
  stable_loader=$(sed -n 's/.*name="stableLoader" value="\([^"]*\)".*/\1/p' <<<"$build_core")

  testbox_url="https://downloads.ortussolutions.com/ortussolutions/testbox/$testbox_version/testbox-$testbox_version.zip"
  stable_url="https://cdn.lucee.org/$stable_loader.jar"
  echo "==> Prefetching testbox-$testbox_version.zip" >&2
  testbox_hash=$(prefetch "$testbox_url")
  echo "==> Prefetching $stable_loader.jar" >&2
  stable_hash=$(prefetch "$stable_url")

  attr="lucee${version//./_}"

  if [[ "$with_comments" == 1 ]]; then
    printf '\n  # --- paste into lucee/source-definitions.nix, adjust the attr name ---\n'
  fi
  cat <<EOF
  $attr = {
    version = "$version";
    rev = "$rev";
    srcHash = "$src_hash";
EOF
  if [[ "$with_comments" == 1 ]]; then
    cat <<EOF
    # TOFU: build .#legacyPackages.<system>.lucee-jars.$attr once and
    # copy the real hash from the mismatch error
EOF
  fi
  cat <<EOF
    mvnDepsHash = "$FAKE_HASH";
    javaVersion = 25;
EOF
  if [[ $mvn_revision == 1 ]]; then
    echo "    mvnRevision = true;"
    echo "    luceeMvnRepo = true;"
  fi
  cat <<EOF
    cacheEntries =
      let
        mvn = "$EXT_MAVEN";
        cdn = "$EXT_CDN";
        lex = base: artifact: version: hash: {
          name = "org.lucee-\${artifact}-\${version}.lex";
          url = "\${base}/\${artifact}/\${version}/\${artifact}-\${version}.lex";
          inherit hash;
        };
      in
      [
$(printf '%b' "$cache_lines" | sed 's/[[:space:]]*$//')
        {
          name = "testbox-$testbox_version.zip";
          url = "$testbox_url";
          hash = "$testbox_hash";
        }
        {
          name = "$stable_loader.jar";
          url = "$stable_url";
          hash = "$stable_hash";
        }
      ];
  };
EOF
}

pinned_attrs() {
  nix eval --raw --file "$DEFS" --apply 'd: builtins.concatStringsSep "\n" (builtins.attrNames d)'
}

attr_version() {
  local v="${1#lucee}"
  printf '%s' "${v//_/.}"
}

# true when version $1 is strictly newer than version $2
newer() {
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

alias_target() {
  sed -n "s/^    $1 = \"\(lucee[0-9_]*\)\";/\1/p" "$SOURCE"
}

set_alias() {
  local alias="$1" attr="$2" current tmp
  current=$(alias_target "$alias")
  if [[ -z "$current" ]]; then
    echo "==> Adding alias $alias = $attr" >&2
    tmp=$(mktemp)
    awk -v line="    $alias = \"$attr\";" '
      /^  aliases = \{/ { inblock = 1 }
      inblock && /^  \};/ { print line; inblock = 0 }
      { print }
    ' "$SOURCE" >"$tmp"
    cat "$tmp" >"$SOURCE"
    rm -f "$tmp"
  elif newer "$(attr_version "$attr")" "$(attr_version "$current")"; then
    echo "==> Moving alias $alias: $current -> $attr" >&2
    sed -i "s/^    $alias = \"lucee[0-9_]*\";/    $alias = \"$attr\";/" "$SOURCE"
  fi
}

mvn_deps_hash() {
  local attr="$1" system log hash
  system=$(nix eval --raw --impure --expr builtins.currentSystem)
  log=$(mktemp)
  echo "==> Building lucee-jars.$attr mvnDeps with the fake hash to learn mvnDepsHash" >&2
  if (cd "$ROOT" && nix build --no-link ".#legacyPackages.$system.lucee-jars.$attr.build.mvnDeps") 2>&1 | tee "$log" >&2; then
    rm -f "$log"
    echo "ERROR: mvnDeps of $attr built with the fake hash" >&2
    exit 1
  fi
  hash=$(sed -n 's/.*got: *\(sha256-[A-Za-z0-9+/=]*\).*/\1/p' "$log" | tail -n1)
  rm -f "$log"
  if [[ -z "$hash" ]]; then
    echo "ERROR: the mvnDeps build of $attr failed without a hash mismatch (see above)" >&2
    exit 1
  fi
  printf '%s' "$hash"
}

write_pin() {
  local version="$1" attr pin hash backup major minor rest
  attr="lucee${version//./_}"

  if pinned_attrs | grep -qx "$attr"; then
    echo "ERROR: $attr is already in lucee/source-definitions.nix" >&2
    exit 1
  fi

  pin=$("$BASH" "$0" --attrset "$@")

  backup=$(mktemp -d)
  cp "$DEFS" "$SOURCE" "$backup/"
  # shellcheck disable=SC2064
  trap "[[ \$PIN_DONE == 1 ]] || { cat '$backup/source-definitions.nix' >'$DEFS'; cat '$backup/source.nix' >'$SOURCE'; echo '==> Restored lucee/ after the failure' >&2; }; rm -rf '$backup'" EXIT

  echo "==> Writing $attr into lucee/source-definitions.nix" >&2
  {
    sed '$d' "$backup/source-definitions.nix"
    printf '%s\n\n}\n' "$pin"
  } >"$DEFS"

  hash=$(mvn_deps_hash "$attr")
  echo "    $hash" >&2
  sed -i "/^  $attr = {/,/^  };/s|$FAKE_HASH|$hash|" "$DEFS"

  major="${version%%.*}"
  rest="${version#*.}"
  minor="${rest%%.*}"
  set_alias "lucee${major}" "$attr"
  set_alias "lucee${major}_${minor}" "$attr"

  PIN_DONE=1
}

auto() {
  local v line major max_line current attr failed=() pinned
  local -A newest=() lines=()

  while IFS= read -r line; do
    if [[ -n "$line" ]]; then lines[$line]=1; fi
  done < <(sed -n 's/^    lucee\([0-9]*\)_\([0-9]*\) = .*/\1.\2/p' "$SOURCE")
  max_line=$(printf '%s\n' "${!lines[@]}" | sort -V | tail -n1)

  echo "==> Reading release versions from Maven Central" >&2
  while IFS= read -r v; do
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    major="${v%%.*}"
    line="${v%.*.*}"
    ((major >= 7)) || continue
    [[ -n "${lines[$line]:-}" ]] || newer "$line" "$max_line" || continue
    if [[ -z "${newest[$line]:-}" ]] || newer "$v" "${newest[$line]}"; then
      newest[$line]="$v"
    fi
  done < <(stable_versions)

  pinned=$(pinned_attrs)
  for line in $(printf '%s\n' "${!newest[@]}" | sort -V); do
    v="${newest[$line]}"
    attr="lucee${v//./_}"
    if grep -qx "$attr" <<<"$pinned"; then
      echo "==> $line: $v is pinned" >&2
      continue
    fi
    current=$(alias_target "lucee${line//./_}")
    if [[ -n "$current" ]] && ! newer "$v" "$(attr_version "$current")"; then
      echo "==> $line: $v is not newer than $current, skipping" >&2
      continue
    fi
    echo "==> $line: pinning $v" >&2
    if ! "$BASH" "$0" --write "$v"; then
      echo "ERROR: $line: pinning $v failed, skipped" >&2
      failed+=("$v")
    fi
  done

  if [[ ${#failed[@]} -gt 0 ]]; then
    echo "ERROR: not pinned: ${failed[*]}" >&2
    exit 1
  fi
}

case "${1:-}" in
  "")
    echo "Available release versions (from Maven Central):" >&2
    stable_versions
    ;;
  --attrset)
    shift
    attrset "$1" 0 "${@:2}"
    ;;
  --write)
    shift
    [[ $# -ge 1 ]] || { echo "usage: $0 --write <version> [rev]" >&2; exit 1; }
    write_pin "$@"
    ;;
  --auto)
    auto
    ;;
  *)
    attrset "$1" 1 "${@:2}"
    ;;
esac
