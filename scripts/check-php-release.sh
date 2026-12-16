#!/usr/bin/env bash
set -euo pipefail

# Usage: check-php-release.sh [php-patch ...]
# Example: check-php-release.sh 8.5.14 8.4.29 8.3.38 8.2.37
#
# Checks that php.net serves everything a build reads for each patch: the patch in
# active.php, its SHA256 in the release JSON, a tarball with that SHA256, and its .asc
# signature. php.net's downloads page can update before these do, and release tags are
# immutable, so publish a security release only once this prints "Ready to release".
# With no patches given, it checks every patch a build compiles right now. Exits 1 until
# every patch is ready.

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
download="$scripts_dir/../src/common/usr/local/bin/docker-php-serversideup-download"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

if [ -t 1 ]; then
    green=$'\033[32m' yellow=$'\033[33m' red=$'\033[31m' bold=$'\033[1m' dim=$'\033[2m' reset=$'\033[0m'
else
    green="" yellow="" red="" bold="" dim="" reset=""
fi

echo "${bold}PHP release check${reset} ${dim}· $(date -u '+%b %-d, %Y %H:%M UTC')${reset}"
echo

if ! "$scripts_dir/get-php-versions.sh" --output "$work_dir/php-versions.yml" > "$work_dir/get-php-versions.log" 2>&1; then
    cat "$work_dir/get-php-versions.log" >&2
    exit 1
fi
declare -A building
while read -r patch; do
    building[${patch%.*}]="$patch"
done < <(yq -o=json "$work_dir/php-versions.yml" \
    | jq -r '.php_versions[].minor_versions[].patch_versions[] | select(test("rc") | not)')

if [ "$#" -gt 0 ]; then
    targets=("$@")
else
    mapfile -t targets < <(printf '%s\n' "${building[@]}" | sort -rV)
fi

# Sets status and note for one patch.
check_patch() {
    local patch="$1" minor="${1%.*}" tarball="php-${1}.tar.xz" sha256
    status=waiting
    if [ -z "${building[$minor]:-}" ]; then
        status=failed note="this repo does not build PHP $minor"
        return
    elif [ "${building[$minor]}" != "$patch" ]; then
        note="php.net still lists ${building[$minor]}"
        return
    fi
    # The same unique query as prepare-php-base.sh, which skips php.net's 30-day CDN cache.
    sha256=$("$download" "https://www.php.net/releases/index.php?json&version=${patch}&nocache=$(date +%s)" 2> /dev/null \
        | jq -r --arg file "$tarball" '(.source // [])[] | select(.filename == $file) | .sha256' 2> /dev/null || true)
    if [ -z "$sha256" ]; then
        note="checksum not published yet"
        return
    fi
    # Requested only once the JSON lists the release, so the CDN never caches a 404 for them.
    if ! "$download" "https://www.php.net/distributions/${tarball}" "$work_dir/$tarball" 2> /dev/null; then
        note="tarball not downloadable yet"
    elif [ "$(sha256sum "$work_dir/$tarball" | cut -d' ' -f1)" != "$sha256" ]; then
        status=failed note="tarball does not match its published checksum"
    elif ! "$download" "https://www.php.net/distributions/${tarball}.asc" > /dev/null 2>&1; then
        note="signature not published yet"
    else
        status=ready note=""
    fi
    rm -f "$work_dir/$tarball"
}

ready=0
failed=0
for patch in "${targets[@]}"; do
    check_patch "$patch"
    case "$status" in
        ready) ready=$((ready + 1)); label="${green}✓ Ready  ${reset}" ;;
        waiting) label="${yellow}○ Waiting${reset}" ;;
        failed) failed=$((failed + 1)); label="${red}✗ Failed ${reset}" ;;
    esac
    printf '  %-9s %s  %s\n' "$patch" "$label" "${dim}${note}${reset}"
done

echo
total="${#targets[@]}"
if [ "$ready" -eq "$total" ]; then
    echo "${green}${bold}Ready to release:${reset} all $total patches are live on php.net."
    exit 0
elif [ "$failed" -gt 0 ]; then
    echo "${red}${bold}Not ready:${reset} $failed of $total patches failed a check."
else
    echo "${yellow}${bold}Not ready:${reset} $((total - ready)) of $total patches are still waiting on php.net."
fi
exit 1
