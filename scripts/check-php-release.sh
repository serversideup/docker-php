#!/usr/bin/env bash
set -euo pipefail

# Usage: check-php-release.sh [--watch [seconds]] [php-patch ...]
# Example: check-php-release.sh --watch 8.5.14 8.4.29 8.3.38 8.2.37
#
# Checks that php.net serves everything a build reads for each patch: the patch in
# active.php, its SHA256 in the release JSON, a tarball with that SHA256, and its .asc
# signature. php.net's downloads page can update before these do, and release tags are
# immutable, so publish a security release only once this prints "Ready to release".
# With no patches given, it checks every patch a build compiles right now. Exits 1 until
# every patch is ready. --watch checks again every 30 seconds (or the number given) until
# every patch is ready, keeping a patch that passed instead of downloading it again.

scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
download="$scripts_dir/../src/common/usr/local/bin/docker-php-serversideup-download"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

watch_seconds=""
if [ "${1:-}" = "--watch" ]; then
    shift
    watch_seconds=30
    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        watch_seconds="$1"
        shift
    fi
fi
requested=("$@")

if [ -t 1 ]; then
    green=$'\033[32m' yellow=$'\033[33m' red=$'\033[31m' bold=$'\033[1m' dim=$'\033[2m' reset=$'\033[0m'
else
    green="" yellow="" red="" bold="" dim="" reset=""
fi

declare -A building confirmed

# Reads the patches a build compiles right now into building.
read_building() {
    "$scripts_dir/get-php-versions.sh" --output "$work_dir/php-versions.yml" > "$work_dir/get-php-versions.log" 2>&1 || return 1
    building=()
    while read -r patch; do
        building[${patch%.*}]="$patch"
    done < <(yq -o=json "$work_dir/php-versions.yml" \
        | jq -r '.php_versions[].minor_versions[].patch_versions[] | select(test("rc") | not)')
}

# Sets status and note for one patch.
check_patch() {
    local patch="$1" minor="${1%.*}" tarball="php-${1}.tar.xz" sha256
    status=waiting
    if [ -n "${confirmed[$patch]:-}" ]; then
        status=ready note=""
        return
    elif [ -z "${building[$minor]:-}" ]; then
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
        status=ready note="" confirmed[$patch]=1
    fi
    rm -f "$work_dir/$tarball"
}

# Prints one full report. Returns 0 when every patch is ready, 2 when php.net can't be read.
report() {
    local targets ready=0 failed=0 total label patch
    echo "${bold}PHP release check${reset} ${dim}· $(date -u '+%b %-d, %Y %H:%M:%S UTC')${reset}"
    echo
    if ! read_building; then
        echo "${red}${bold}Couldn't read php.net's active releases.${reset}"
        return 2
    fi
    if [ "${#requested[@]}" -gt 0 ]; then
        targets=("${requested[@]}")
    else
        mapfile -t targets < <(printf '%s\n' "${building[@]}" | sort -rV)
    fi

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
        echo "${green}${bold}Ready to release:${reset} every patch is live on php.net."
        return 0
    elif [ "$failed" -gt 0 ]; then
        echo "${red}${bold}Not ready:${reset} $failed of $total patches failed a check."
    else
        echo "${yellow}${bold}Not ready:${reset} $((total - ready)) of $total patches are still waiting on php.net."
    fi
    return 1
}

if [ -z "$watch_seconds" ]; then
    result=0
    report || result=$?
    [ "$result" -eq 2 ] && cat "$work_dir/get-php-versions.log" >&2
    exit $(( result == 0 ? 0 : 1 ))
fi

# Redraws in place under the command, with a footer that says what it is doing, so the
# screen never looks frozen between checks.
footer() {
    printf '\r\033[K%s' "${dim}$1${reset}"
}
printf '\033[?25l'
trap 'printf "\033[?25h\n"; rm -rf "$work_dir"' EXIT
lines_drawn=0
while true; do
    footer "Checking php.net now..."
    result=0
    report > "$work_dir/screen" || result=$?
    [ "$lines_drawn" -gt 0 ] && printf '\r\033[%dA' "$lines_drawn"
    printf '\r\033[J'
    cat "$work_dir/screen"
    lines_drawn=$(wc -l < "$work_dir/screen")
    if [ "$result" -eq 0 ]; then
        printf '\a'
        exit 0
    fi
    checked_at=$(date -u '+%H:%M:%S UTC')
    for ((seconds_left = watch_seconds; seconds_left > 0; seconds_left--)); do
        footer "Last checked $checked_at. Checking again in ${seconds_left}s. Press Ctrl+C to stop."
        sleep 1
    done
done
