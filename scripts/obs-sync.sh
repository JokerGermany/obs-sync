#!/usr/bin/env bash
# Upload the newest release of every app in apps.txt to an Open Build Service project
# as one OBS package with deb (.dsc), rpm (.spec) and Arch (PKGBUILD) recipes.
#
# Environment:
#   OBS_PROJECT    e.g. home:JokerGermany:apps                        (required)
#   OBS_APIURL     default: https://api.opensuse.org
#   DEBFULLNAME, DEBEMAIL                                             (required unless DRY_RUN=1)
#   APPS_FILE      default: apps.txt
#   STATE_FILE     default: state/published.txt
#   RPM_REGEX      default: x86_64\.rpm$
#   ARCH_REGEX     default: x86_64\.pkg\.tar\.zst$
#   ONLY (substring filter), DRY_RUN (1 = report only), GH_TOKEN (optional)
# apps.txt: owner/repo | license | deb regex | sums (required|optional) [| options]
# options (optional, space-separated):
#   variants=Debian_13:debian-13,xUbuntu_24.04:ubuntu-noble
#       upstream ships one .deb per distribution. The deb regex contains {variant}, replaced by
#       the token after the colon. Each variant becomes its own OBS package <pkg>-<token> that
#       is built only in the named OBS repository (deb only, no rpm/Arch recipes).
#   targets=deb    only Debian/Ubuntu recipes (no .spec, no PKGBUILD)
# osc must be configured with credentials for OBS_APIURL (not needed for DRY_RUN=1).

set -uo pipefail
APPS_FILE="${APPS_FILE:-apps.txt}"
STATE_FILE="${STATE_FILE:-state/published.txt}"
OBS_APIURL="${OBS_APIURL:-https://api.opensuse.org}"
RPM_REGEX="${RPM_REGEX:-x86_64\\.rpm\$}"
ARCH_REGEX="${ARCH_REGEX:-x86_64\\.pkg\\.tar\\.zst\$}"
DRY_RUN="${DRY_RUN:-0}"; ONLY="${ONLY:-}"
: "${OBS_PROJECT:?set OBS_PROJECT, e.g. home:JokerGermany:apps}"
HERE="$(cd "$(dirname "$0")" && pwd)"
BASE="${RUNNER_TEMP:-/tmp}/obs-sync"
mkdir -p "$(dirname "$STATE_FILE")"; touch "$STATE_FILE"

trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; echo "${s%"${s##*[![:space:]]}"}"; }
gh_api() {
  local a=(-fsSL -H "Accept: application/vnd.github+json")
  [ -n "${GH_TOKEN:-}" ] && a+=(-H "Authorization: Bearer $GH_TOKEN")
  curl "${a[@]}" "https://api.github.com/$1"
}
asset() {  # $1 = release json, $2 = regex -> "name url" of first match
  jq -r --arg re "$2" '[.assets[] | select(.name|test($re))][0] // empty | "\(.name) \(.browser_download_url)"' <<<"$1"
}
fetch_checked() {  # $1 = url, $2 = target, $3 = sums file (may be missing)
  curl -fsSL -o "$2" "$1" || return 1
  [ -f "$3" ] || { echo "WARNING: no checksum file for $(basename "$2")"; return 0; }
  local exp act
  exp="$(awk -v f="$(basename "$2")" '{n=$2; sub(/^\*/,"",n); if (n==f) print $1}' "$3")"
  act="$(sha256sum "$2" | awk '{print $1}')"
  [ -n "$exp" ] && [ "$exp" = "$act" ] || { echo "ERROR: checksum mismatch for $(basename "$2")"; return 1; }
}
obs() { osc -A "$OBS_APIURL" api "$@"; }
obs_upload() {  # $1 = package, $2 = dir, $3 = comment, $4 = only build in this repository (optional)
  local pkg="$1" dir="$2" c f old build=""
  c="$(jq -rn --arg s "$3" '$s|@uri')"
  [ -n "${4:-}" ] && build="<build><disable/><enable repository=\"$4\"/></build>"
  if ! obs "/source/$OBS_PROJECT/$pkg/_meta" >/dev/null 2>&1; then
    obs -X PUT -d "<package name=\"$pkg\" project=\"$OBS_PROJECT\"><title>$pkg</title><description>Unofficial repackage of upstream release files.</description>$build</package>" \
      "/source/$OBS_PROJECT/$pkg/_meta" >/dev/null || return 1
  fi
  old="$(obs "/source/$OBS_PROJECT/$pkg" | grep -o '<entry name="[^"]*"' | cut -d'"' -f2)"
  for f in "$dir"/*; do
    echo "  upload $(basename "$f")"
    obs -X PUT -f "$f" "/source/$OBS_PROJECT/$pkg/$(basename "$f")?comment=$c" >/dev/null || return 1
  done
  for f in $old; do   # remove files of the previous version
    [ -e "$dir/$f" ] && continue
    echo "  delete $f"
    obs -X DELETE "/source/$OBS_PROJECT/$pkg/$f?comment=$c" >/dev/null || return 1
  done
}

failed=()
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%%#*}"; [ -z "$(trim "$line")" ] && continue
  IFS='|' read -r repo license regex sums opts <<<"$line"
  repo="$(trim "$repo")"; license="$(trim "$license")"; regex="$(trim "$regex")"; sums="$(trim "${sums:-required}")"
  opts="$(trim "${opts:-}")"; variants=""; debonly=0
  for o in $opts; do case "$o" in variants=*) variants="${o#variants=}";; targets=deb) debonly=1;; esac; done
  pairs=""   # "obsrepo:token" pairs; "-:" = one package for all repositories
  if [ -n "$variants" ]; then for x in ${variants//,/ }; do pairs+="$x "; done; debonly=1; else pairs="-: "; fi
  [ -n "$ONLY" ] && [[ "$repo" != *"$ONLY"* ]] && continue
  echo "::group::$repo"

  rel="$(gh_api "repos/$repo/releases?per_page=20" | jq -c '[.[] | select(.draft==false and .prerelease==false)] | first // empty')"
  if [ -z "$rel" ]; then echo "ERROR: no release / API error"; failed+=("$repo"); echo "::endgroup::"; continue; fi
  tag="$(jq -r .tag_name <<<"$rel")"
  first_tok="$(cut -d: -f2 <<<"${pairs%% *}")"
  deb_a="$(asset "$rel" "${regex//\{variant\}/$first_tok}")"; rpm_a="$(asset "$rel" "$RPM_REGEX")"; arch_a="$(asset "$rel" "$ARCH_REGEX")"
  [ "$debonly" = 1 ] && { rpm_a=""; arch_a=""; }
  echo "latest: $tag | variants: ${variants:-none} | deb: ${deb_a%% *} | rpm metadata: ${rpm_a%% *} | arch metadata: ${arch_a%% *}"

  if grep -q "^$repo $tag " "$STATE_FILE"; then echo "already uploaded"; echo "::endgroup::"; continue; fi
  if [ "$DRY_RUN" = "1" ]; then echo "DRY RUN: would upload $repo $tag"; echo "::endgroup::"; continue; fi
  [ -n "$deb_a" ] || { echo "ERROR: no .deb"; failed+=("$repo"); echo "::endgroup::"; continue; }

  ok=1
  for pair in $pairs; do
    obsrepo="${pair%%:*}"; tok="${pair#*:}"; [ "$obsrepo" = "-" ] && obsrepo=""
    re="${regex//\{variant\}/$tok}"
    work="$BASE/$(tr / _ <<<"$repo")${tok:+-$tok}"; rm -rf "$work"; mkdir -p "$work/up"
    GH_REPO="$repo" ASSET_REGEX="$re" LICENSE="$license" REQUIRE_SUMS="$([ "$sums" = optional ] && echo 0 || echo 1)" \
      WORKDIR="$work/src" "$HERE/make-source-package.sh" || { ok=0; break; }
    sumsfile="$work/src/dl/SHA256SUMS.txt"
    rpm_f=""; arch_f=""
    if [ -n "$rpm_a" ]; then
      rpm_f="$work/up/${rpm_a%% *}"; fetch_checked "${rpm_a#* }" "$rpm_f" "$sumsfile" || { ok=0; break; }
    fi
    if [ -n "$arch_a" ]; then
      arch_f="$work/up/${arch_a%% *}"; fetch_checked "${arch_a#* }" "$arch_f" "$sumsfile" || { ok=0; break; }
    fi
    DEB_ONLY="$debonly" RPM="$rpm_f" ARCHPKG="$arch_f" LICENSE="$license" GH_REPO="$repo" \
      "$HERE/make-obs-recipes.sh" "$work/src" "$work/obs" || { ok=0; break; }
    # shellcheck disable=SC1091
    . "$work/src/result.env"
    obs_upload "$PKG${tok:+-$tok}" "$work/obs" "Update to upstream $tag" "$obsrepo" || { ok=0; break; }
    rm -rf "$work"
  done
  rm -rf "$BASE/$(tr / _ <<<"$repo")"*

  if [ "$ok" = 1 ]; then echo "$repo $tag ${SRCVER} $(date -u +%F)" >> "$STATE_FILE"
  else echo "ERROR: $repo $tag failed"; failed+=("$repo"); fi
  echo "::endgroup::"
done < "$APPS_FILE"

if [ ${#failed[@]} -gt 0 ]; then echo "FAILED: ${failed[*]}"; exit 1; fi
echo "all done"
