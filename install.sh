#!/bin/sh
# EDAMAME CLI Installer
# Usage: curl --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/edamametechnologies/edamame_cli/main/install.sh | sh -s -- [OPTIONS]

# This script is piped to sh while it downloads. What it does is in one
# function, edamame_install_main, which the last line calls: a copy that was
# cut on its way does nothing. The shell reports a cut inside a function
# itself; this trap reports a cut between two of them, which would otherwise
# end without a word and with status 0.
EDAMAME_INSTALL_STARTED="false"
edamame_install_ended() {
    _ended_status=$?
    if [ "$EDAMAME_INSTALL_STARTED" != "true" ]; then
        printf '%s\n' "[ERROR] This copy of the EDAMAME CLI installer is not complete (the download was cut). Nothing was installed or changed: run it again." >&2
        exit 1
    fi
    exit "$_ended_status"
}
trap 'edamame_install_ended' EXIT

# Options:
#   --install-dir PATH   Binary install directory (default: /usr/local/bin on Unix, $HOME on Windows)
#   --force-binary       Skip package managers, use binary download
#   --version VERSION    Install a specific version (default: latest; required
#                        for a binary install when the latest release cannot be
#                        determined)
#
# Examples:
#   curl --proto '=https' --tlsv1.2 -sSf \
#     https://raw.githubusercontent.com/edamametechnologies/edamame_cli/main/install.sh | sh
#
#   curl ... | sudo sh -s -- --force-binary
#   curl ... | sh -s -- --install-dir /opt/bin --version 1.1.2

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { printf "${GREEN}[INFO]${NC} %s\n" "$1"; }
warn()  { printf "${YELLOW}[WARN]${NC} %s\n" "$1"; }
error() { printf "${RED}[ERROR]${NC} %s\n" "$1"; exit 1; }

REPO_BASE_URL="https://github.com/edamametechnologies/edamame_cli"

detect_platform() {
    local uname_out
    uname_out=$(uname -s 2>/dev/null || echo "unknown")
    case "$uname_out" in
        Linux)   echo "linux" ;;
        Darwin)  echo "macos" ;;
        MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
        *)       echo "unknown" ;;
    esac
}

download_file() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$1" -o "$2"
    elif command -v wget >/dev/null 2>&1; then
        wget -q "$1" -O "$2"
    else
        error "Neither curl nor wget found."
    fi
}

# Resolve the newest published release without using a credential or the API.
#
# This repository is public, so the lookup never needs a token. Presenting one
# is actively harmful on a CI runner: an authenticated call is evaluated
# against the organization's IP allow list, which returns 403 for any runner IP
# that has not been lifted yet. The anonymous API call is no better on hosted
# runners -- api.github.com allows 60 unauthenticated requests per hour per
# source IP, and a shared macOS/Linux runner pool exhausts that on its own.
# An empty answer used to fall through to a hardcoded fallback version and
# silently install a years-old CLI whose RPC stub registry predates most
# methods, which then surfaced far downstream as "Method not found" on an RPC
# the daemon does support. There is no fallback version any more: see
# "Resolve version" below.
#
# github.com/<owner>/<repo>/releases/latest answers with a 302 to the concrete
# tag. It is unauthenticated, not rate limited, and not subject to the IP allow
# list, so it is the primary resolver. The API calls stay as fallbacks for the
# case where only the API host is reachable.
fetch_latest_version_from_redirect() {
    local owner_repo="$1"
    local url="https://github.com/${owner_repo}/releases/latest"
    local location=""
    if command -v curl >/dev/null 2>&1; then
        location=$(curl --connect-timeout 10 --max-time 30 -fsSLI -o /dev/null -w '%{url_effective}' "$url" 2>/dev/null) || location=""
    elif command -v wget >/dev/null 2>&1; then
        location=$(wget --timeout=30 --max-redirect=5 -S --spider "$url" 2>&1 | grep -i '^  Location:' | tail -n1 | sed 's/^ *Location: *//') || location=""
    fi
    case "$location" in
        */releases/tag/*) echo "${location##*/releases/tag/}" | sed 's/^v//' ;;
        *) echo "" ;;
    esac
}

# wget with the GitHub token. GNU Wget 1.x reads the header from a startup file
# (WGETRC: owner-only, removed after the request). WGETRC replaces the user's
# own startup file for that request, so the user's settings (a proxy, a CA) are
# copied into it first; the user's file is only read. The subshell's traps
# remove the file however the request ends (an interrupt too) and leave the
# script's own traps alone. Another wget (BusyBox on Alpine, wget2) takes the
# header as an option.
wget_with_github_token() {
    if wget --version 2>/dev/null | grep -q '^GNU Wget 1\.'; then
        (
            _wgetrc=""
            trap '[ -z "$_wgetrc" ] || rm -f "$_wgetrc"' EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            _wgetrc=$(mktemp "${TMPDIR:-/tmp}/edamame-wgetrc.XXXXXX") || exit 1
            _own_wgetrc="${WGETRC:-${HOME:-}/.wgetrc}"
            if [ -f "$_own_wgetrc" ] && [ -r "$_own_wgetrc" ]; then
                cat "$_own_wgetrc" > "$_wgetrc"
                echo >> "$_wgetrc"
            fi
            printf 'header = Authorization: token %s\n' "$GITHUB_TOKEN" >> "$_wgetrc"
            WGETRC="$_wgetrc" wget "$@"
        )
        return
    fi
    wget --header="Authorization: token $GITHUB_TOKEN" "$@"
}

fetch_latest_version_from_api() {
    local owner_repo="$1"
    local api_url="https://api.github.com/repos/${owner_repo}/releases/latest"
    local json=""
    if command -v curl >/dev/null 2>&1; then
        json=$(curl --connect-timeout 10 --max-time 30 -fsSL "$api_url" 2>/dev/null) || json=""
        if [ -z "$json" ] && [ -n "$GITHUB_TOKEN" ]; then
            # The header from stdin (--config -).
            json=$(printf 'header = "Authorization: token %s"\n' "$GITHUB_TOKEN" \
                | curl --config - --connect-timeout 10 --max-time 30 -fsSL "$api_url" 2>/dev/null) || json=""
        fi
    elif command -v wget >/dev/null 2>&1; then
        json=$(wget --timeout=30 -q -O - "$api_url" 2>/dev/null) || json=""
        if [ -z "$json" ] && [ -n "$GITHUB_TOKEN" ]; then
            json=$(wget_with_github_token --timeout=30 -q -O - "$api_url" 2>/dev/null) || json=""
        fi
    fi
    echo "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/' | sed 's/^v//'
}

fetch_latest_version() {
    local owner_repo
    owner_repo=$(echo "$REPO_BASE_URL" | sed 's|https://github.com/||')
    local version
    version=$(fetch_latest_version_from_redirect "$owner_repo")
    if [ -z "$version" ]; then
        version=$(fetch_latest_version_from_api "$owner_repo")
    fi
    echo "$version"
}

detect_glibc_version() {
    if command -v getconf >/dev/null 2>&1; then
        getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}'
    else
        echo ""
    fi
}

version_lt() {
    [ "$1" = "$2" ] && return 1
    local smallest
    smallest=$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)
    [ "$smallest" = "$1" ] && [ "$1" != "$2" ]
}

# Status 1, with nothing printed, when no program is published for the pair.
determine_linux_suffix() {
    local arch="$1"
    local libc="$2"
    case "$arch" in
        x86_64)
            if [ "$libc" = "musl" ]; then echo "x86_64-unknown-linux-musl"
            else echo "x86_64-unknown-linux-gnu"; fi ;;
        i686)
            [ "$libc" != "musl" ] || return 1
            echo "i686-unknown-linux-gnu" ;;
        aarch64)
            if [ "$libc" = "musl" ]; then echo "aarch64-unknown-linux-musl"
            else echo "aarch64-unknown-linux-gnu"; fi ;;
        armv7|armv7l|armhf)
            [ "$libc" != "musl" ] || return 1
            echo "armv7-unknown-linux-gnueabihf" ;;
        *)  return 1 ;;
    esac
}

compute_sha256() {
    if [ ! -f "$1" ]; then
        echo ""
        return 1
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
        return 0
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
        return 0
    elif command -v certutil >/dev/null 2>&1; then
        certutil -hashfile "$1" SHA256 2>/dev/null | sed -n '2p' | tr -d '\r ' | tr 'A-F' 'a-f'
        return 0
    fi
    echo ""
    return 1
}

# get_asset_digest_from_json <json> <asset>: the sha256 GitHub reports for a
# release asset in the releases API JSON, lowercase hex; returns 1 when the
# JSON does not list the asset with a digest. POSIX awk only.
get_asset_digest_from_json() {
    if [ -z "$1" ] || [ -z "$2" ]; then
        return 1
    fi
    # shellcheck disable=SC2020 # three characters, each to a newline
    printf '%s\n' "$1" | tr ',{}' '\n\n\n' | awk -v asset="$2" '
        function value(s) {
            sub(/^[^:]*:[ \t]*"/, "", s)
            sub(/".*$/, "", s)
            return s
        }
        /^[ \t]*"name"[ \t]*:/ { in_asset = (value($0) == asset); next }
        in_asset && /^[ \t]*"digest"[ \t]*:/ {
            d = value($0)
            sub(/^sha256:/, "", d)
            if (length(d) == 64 && d ~ /^[0-9a-fA-F]+$/) {
                print tolower(d)
                found = 1
            }
            exit
        }
        END { exit !found }'
}

# release_digest <version> <asset>: prints the SHA-256 release v<version>
# publishes for one of its files, in lowercase: from its SHA256SUMS (2.0.2 and
# later), else the digest GitHub keeps for it. Status 1 when neither could be
# read.
release_digest() {
    _sums=$(mktemp) || return 1
    _digest=""
    if (download_file "${REPO_BASE_URL}/releases/download/v$1/SHA256SUMS" "$_sums") >/dev/null 2>&1; then
        _digest=$(awk -v n="$2" '
            { name = $2; sub(/^\*/, "", name) }
            name == n && length($1) == 64 && $1 ~ /^[0-9a-fA-F]+$/ { print tolower($1); exit }' "$_sums")
    fi
    if [ -z "$_digest" ]; then
        if (download_file "https://api.github.com/repos/${REPO_BASE_URL#https://github.com/}/releases/tags/v$1" "$_sums") >/dev/null 2>&1; then
            _digest=$(get_asset_digest_from_json "$(cat "$_sums")" "$2") || _digest=""
        fi
    fi
    rm -f "$_sums"
    [ -n "$_digest" ] && printf '%s\n' "$_digest"
}

# verify_release_download <version> <asset> <file>: stops the installer, and
# removes the file, unless its SHA-256 is the one its release publishes.
verify_release_download() {
    _expected=$(release_digest "$1" "$2") || _expected=""
    if [ -z "$_expected" ]; then
        rm -f "$3"
        error "Cannot verify $2 of v$1: neither the SHA256SUMS of the release nor GitHub gave its checksum. Not installing a download that cannot be checked; run the installer again in a few minutes."
    fi
    _actual=$(compute_sha256 "$3" | tr 'A-F' 'a-f' | tr -d ' ') || _actual=""
    if [ -z "$_actual" ]; then
        rm -f "$3"
        error "Cannot compute the sha256 of $2 (no sha256sum, shasum or certutil): not installing an unverified file."
    fi
    if [ "$_actual" != "$_expected" ]; then
        rm -f "$3"
        error "Checksum verification failed for $2: the download's sha256 is $_actual, release v$1 publishes $_expected. Not installing it."
    fi
    info "Release checksum verified for $2"
}

# musl_program_can_start <file>: the musl build of edamame_cli is linked to
# the musl library and to libgcc. On Alpine the first is there and the second
# is added when it is missing; on another distribution there is neither, and
# the program is not installed.
musl_program_can_start() {
    LC_ALL=C grep -q "/lib/ld-musl-" "$1" || return 0
    if [ "${ID:-}" != "alpine" ]; then
        rm -f "$1"
        error "This edamame_cli needs a newer system: glibc 2.29 or later on x86_64, 2.35 or later on aarch64 (this one has ${GLIBC_VERSION:-an unknown version}). Nothing was installed."
    fi
    if [ -e "$MUSL_LIBGCC" ]; then
        return 0
    fi
    info "Installing libgcc, which edamame_cli is linked to..."
    if ! $SUDO apk add --no-cache libgcc < /dev/null; then
        rm -f "$1"
        error "edamame_cli needs libgcc, which could not be installed (apk add libgcc). Nothing was installed."
    fi
}

# >>> EDAMAME package repositories (APT, APK) >>>
#
# This installer carries the public signing keys of the EDAMAME package
# repositories and writes them itself: no key is downloaded and no OpenPGP
# tool is needed. A repository is added only with its key in place, the key
# first. apt has the last word on a source list this installer writes: one
# on which `apt-get update` fails is taken back.
#
# Nothing that was on the host before the run is removed or rewritten here:
# no source list, no keyring, no line of apk's repositories file, no key. A
# key file that is not one an EDAMAME installer wrote is never replaced, and
# a repository that is configured in another form or in another file is left
# to its administrator.
#
# This block, between its two marker lines, is the same in the installers of
# edamame_posture and edamame_cli, which share the repositories and their
# keys. It takes `info`, `warn` and `$SUDO` from the script around it.
#
# Plain assignments: none of these is taken from the environment. They are
# variables so that the tests can point them at a scratch directory
# (tests/installer/install_repo_test.sh).
EDAMAME_APT_REPO_URL="https://edamame.s3.eu-west-1.amazonaws.com/repo"
EDAMAME_APT_KEYRING="/usr/share/keyrings/edamame.gpg"
EDAMAME_APT_LIST="/etc/apt/sources.list.d/edamame.list"
# SHA-256 of the keyring edamame_apt_keyring_bytes prints.
EDAMAME_APT_KEYRING_SHA256="1bc35d880bd117b431eb652fb5dc7b74b3f10e69b216d6128ec38e251dfb9949"
# SHA-256 (lower case, separated by spaces) of the keyrings earlier installers
# wrote and this one replaces. Empty until the repository changes its key.
#
# When the repository changes its signing key, in this order:
#   1. The installers and the packages first, long before the change. The
#      embedded keyring holds the old and the new key,
#      EDAMAME_APT_KEYRING_SHA256 is its digest, and the digest of the
#      keyring it replaces is added here: a host an earlier copy set up gets
#      the new keyring at its next run of an installer, and at the next
#      upgrade of a package (the packages carry this block, see
#      .github/scripts/repository_keys_file.sh).
#   2. Then the repository is signed by both keys. apt accepts a release
#      file signed by two keys when its keyring holds one of them, so every
#      copy of the installer works during the overlap.
#   3. Then by the new key alone. A copy older than step 1 finds that apt
#      refuses the list it wrote, takes it back and installs the binary
#      (edamame_apt_run).
# For APK the new key has a file name of its own beside EDAMAME_APK_KEY
# (EDAMAME_APK_NEXT_KEY), since a signature names its key file. The hosts hold
# both files after step 1, and the index then moves to the new key at once.
EDAMAME_APT_KEYRING_PREVIOUS_SHA256=""
EDAMAME_APK_REPO_URL="https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main"
EDAMAME_APK_KEY="/etc/apk/keys/edamame.rsa.pub"
EDAMAME_APK_REPOSITORIES="/etc/apk/repositories"
# The same two values for the key file edamame_apk_key_bytes prints.
EDAMAME_APK_KEY_SHA256="32bb30b9b83d56a84d65155c7e04095da4a554ec451627dcdd789ac4ede89d7c"
EDAMAME_APK_KEY_PREVIOUS_SHA256=""
# The key file the APK repository changes to, and its SHA-256: written beside
# the present one, ahead of the change. Both empty: there is none yet, and
# nothing is written.
EDAMAME_APK_NEXT_KEY=""
EDAMAME_APK_NEXT_KEY_SHA256=""
# How long, in seconds, an `apt-get update` waits for another program that
# uses apt (the first start of a virtual machine, unattended-upgrades).
EDAMAME_APT_LOCK_WAIT="120"
# Run state: whether the last APT setup that returned 0 wrote the keyring or
# the list (the caller then refreshes the package lists; "false" after every
# other return), whether a repository already got
# its warning in this run, why the last write failed, whether the last key
# write created the key file, and what the last line added to a list changed
# (it created the file, or the file had this size before).
# shellcheck disable=SC2034 # EDAMAME_APT_REPO_CHANGED is read by the caller
EDAMAME_APT_REPO_CHANGED="false"
EDAMAME_APT_WARNED="false"
EDAMAME_APK_WARNED="false"
EDAMAME_REPO_FAILURE=""
EDAMAME_REPO_KEY_CREATED="false"
EDAMAME_REPO_LINE_CREATED="false"
EDAMAME_REPO_LINE_SIZE=""

# The APT keyring: the repository's OpenPGP public key in binary form, the
# bytes `gpg --dearmor` gives for the key the repository serves, in base64.
edamame_apt_keyring_bytes() {
    base64 -d <<'EDAMAME_EMBEDDED_KEY'
mQGNBGetpx8BDACsLRVQyoLesPmE8OFT0VwH3Uj3WQ6eAo3Ij7cDiZDz2HyCE7ccwShO2dSgicNV
VTE66qVD29prtIM+SHmHFaaxNICGxOV7wv+lpnlSbxql0Tn8ffQ8y1EClG1zNecQynSJ8GcbtUoC
/SOTzxCpgmzcFduKk83zOKmld2tO2J/npWu8bv6D93L0wdgZ+DOhHgDCMk2Mo6/HyliNm5g5vPdf
5UBR2a2qA8TT5u9ntB+f1/CkfjwZ2aU5Nbeyom1AgA2q/v11IpLFSI1D2cIwnT0ee455x85R+b9x
gVbqvjqp9HjYRnP0lAYtfe7FXC46HdV79cKiB6mdAWx/b1SN2KXyU2EB+SEqr6IKpI5kT8ybWZLR
JB7M0eG0TbhrWEKmRUqvZg9FReTIma9/QhanCZ9CL5aMYfPH9Tc54rIu0GeFUdGXLB2u1wD8ipJe
+XEz2/8bmtSdDIksZa6+y28ifi4QpDyOgag11HqixN6+H5AbwYIjYpv1ZnixlkKpILq0wVkAEQEA
AbQlRnJhbmsgTHlvbm5ldCA8Zmx5b25uZXRAZWRhbWFtZS50ZWNoPokB0QQTAQgAOxYhBNHFi0dn
Xkhnktr7rkKiACtX8aIDBQJnracfAhsDBQsJCAcCAiICBhUKCQgLAgQWAgMBAh4HAheAAAoJEEKi
ACtX8aIDb5AL/33QPs6ELhgzMfvV7dH/+Wf1NTT0uLYvWpLAHLXkzT3cR+uVlG3Z1Mbk1VDfJFJp
rein1u4i26QKpIWFdXIhJqUeJbCxYBTcMrXrCxrS5vjl0D3g2O7cRlTdp5nZe2Ost+oYQry1KT/7
k50HN5ebPpYE3JRcqKrk+n4jUKmNyf7edEHDwRICTHcDS2zotWdpzyxQIxCyGYAjCgv4WHaHhmka
4LVjSPleYx87vfhjjCJ5vdrRwnCp6dMb2yCSzS9gahW94I8L5YKBOfu0kdnybICHpL/cXbjFp103
GL/4QdFGnyhWwMx1QpyCi3bF+0ht5uRk/ebcgoGDpjtOnEcKTkBBbFGMq2zFCPzrmTuN8p6751SC
wD4Jxjmlq8dM6hRmk9vFzYJ61cPFooak/scrwCvbHJQlUO28GM5St4pKBAlrHgy1A4hnhvPQNcvH
verVZIZXgMkZRecWlbkHX78qIDV+4h+KpA3BveulDzKEUFGKMTGUF1GmWe0UfLV/VyY6Y7kBjQRn
racfAQwAxAOd9a2kVstSFhkmc1umSsl+DBgG4npI608cPZZVI195qoNnlAjBdGtKh8V1cAnlB3Eb
VN7+4UymfoSQHZtr1wS76nJi9Hv/W/Av8Z8VPizuUP/FK0AXw6N9UN02uzdgun+xqP22CeWI3jCI
MrGWRFuJorQ92r9zbxel+yPTd36bKFjNb0ikLVSJe0AKtfcII2Bn1vMGY1OTpxQCLGcuhHdOMQvs
xnR1a57n6Ru3vvk+Yz8kiXcq3CcsxMBKnEjDDzZaaL6bWsUQeTl484GOuWOu3aI1OKnWv6L0Bw9C
5cuUk6j++UPcagDLGJL0ZIGquyNIzzBgma4CY7MHW1wIYGb403+dBgb6B46TEYESm0Frk2FtzJ07
kKb+h0EhdHMi/1pM8d0N5S436m7GagkEetzadn7LatvwKBRAcx3AU+Vq0U+5IhPj0c6FWWhahGwO
HTrdlyshTIPD2XHGwmz4OauebJU+ZA5SdR7aGd0ZTcstQarIFOH0hbURumgT9dVVABEBAAGJAbYE
GAEIACAWIQTRxYtHZ15IZ5La+65CogArV/GiAwUCZ62nHwIbDAAKCRBCogArV/GiA02LC/9nwCOy
v0hld6TyuDec/h0NJMeXtIBqOJCFPy/sxuBWZxBJGnu6dov3FfDhM9QXhwF/5TlnnQG97j/yZOFO
bM9cfLcU0B/eaC67UABOP/L+AewiMFy7IjY51RGJD+UdbBAbFdOmsuMk6AarQkqFz7JwuQWWJrNF
RHEuDvmcmcOwTCR3j3pWI6M7Ox5uiVwcEbqjd6lnxccOzZWW+9/gFbGZxYzdzCCB5Uswsk6EnSMi
iPmGVP9AbqvJ5c6nBA61bPOA1ycGL0QkC0hKiqc2BWRwDtyQ3W2F/8Z/2RENECmQymtIbRsb3/XO
vFCfZp/t6neWJvL5xKiQRWdm3mXS8AGI99EFovgSaJgJHl0nrOWIXqebbPXgS99xh0Bhc0fWw4Z3
Aum+tkgkeKEXQFt6BH0wkqvV45+uBt4PJ6USlMLilUnVtqT1+zwr1tL7AlMOmP/xdgkPsiEIWAA5
mQI6ajInIb62KnaWoa5MbsYkqswz1irfbWeBZSVfkj1jIUmxtLc=
EDAMAME_EMBEDDED_KEY
}

# The APK signing key: the public key file the repository serves.
edamame_apk_key_bytes() {
    cat <<'EDAMAME_EMBEDDED_KEY'
-----BEGIN PUBLIC KEY-----
MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAxVaEyX6mgcSR0sKuF3Ol
WhgjWGBamkDeYwsOc1ap9Gf4Qg9hZp/WXCrZTmn2fH2okOBFT/sXc9qzFTIdxQWq
F624GPP6cFUbSe7lmotvHfOh9I9WXIGByw9fRT32AONqE+paGuo1VX4zkGAJjsjm
M8w48CRiqg1NbWw1otTV739HxtZMOFCeL3SDkapld5D9hJCBD6XoOGxhvjOB5avA
y0UbOioeTTlga9B5nIorLg+Zye+Uu6l+JJj8Tprmjw85bfRV1Dk7WXbgvXEsCbs+
DdeUD3kSPcJPQ/3tkunJfwGONpNnf8itu2a2ohsPD36seHYzpn4lWMhPwbYdyvHw
Ag5F81AuPkNjmIpim6ovLbOSSqVxGgS0yVrwtPVuIBzgyKT3frH9cHZGsomJpXMs
MT6RGPFyPVYq0zE8m7qLHkaGOUXt8yHBoA7Q4vQphx8IrqK/9a5fbMnoAVLMcyF7
9FQpVqsA4sIjldCZLGkyNNtqyhAKqeyCtc3SRUpJl+mt6JSUOn9nPwf63lJVCE1G
t0AVdXBXyTA9ph2f3sejCLItGRh9PTPFlIJfp3I7JxM7Cl2rWB2ddFK8fT4+n7hL
UlRbTdmV3cBHQxSwEmcjgp0zElvPiFSIryTVEUO+i9c/A4Lo1VkG4AEzMessZB7g
wLIJRcViGcZ7FurOUr40E1UCAwEAAQ==
-----END PUBLIC KEY-----
EDAMAME_EMBEDDED_KEY
}

# The APK signing key the repository changes to (EDAMAME_APK_NEXT_KEY).
edamame_apk_next_key_bytes() {
    cat <<'EDAMAME_EMBEDDED_KEY'
EDAMAME_EMBEDDED_KEY
}

# Print the SHA-256 of standard input, or of <file> when one is named: the
# file is then read with privileges, by sha256sum itself. Fails when
# sha256sum is not there or could not read the file.
edamame_repo_sha256() {
    if [ $# -gt 0 ]; then
        _repo_digest=$($SUDO sha256sum "$1" 2>/dev/null) || return 1
    else
        _repo_digest=$(sha256sum 2>/dev/null) || return 1
    fi
    _repo_digest="${_repo_digest%% *}"
    if [ "${#_repo_digest}" -ne 64 ]; then
        return 1
    fi
    printf '%s\n' "$_repo_digest"
}

# Print <file>, read as the invoking account when it can read it and with
# privileges only otherwise. Fails when the file cannot be read.
edamame_repo_cat() {
    if [ -r "$1" ]; then
        cat "$1" 2>/dev/null
    elif [ -n "$SUDO" ] && $SUDO test -r "$1" 2>/dev/null; then
        $SUDO cat "$1" 2>/dev/null
    else
        return 1
    fi
}

# Print the SHA-256 of <file>. Fails when it cannot be read or computed. A
# read with privileges is one command, never the first of a pipeline: the
# status of a pipeline is that of its last command, and a read that failed
# would give the digest, or the size, of nothing.
edamame_repo_file_sha256() {
    if [ -r "$1" ]; then
        edamame_repo_sha256 < "$1"
    elif [ -n "$SUDO" ] && $SUDO test -r "$1" 2>/dev/null; then
        edamame_repo_sha256 "$1"
    else
        return 1
    fi
}

# Print the size of <file> in bytes. Fails when it cannot be read, or when
# what wc printed does not begin with a number: the caller then writes
# nothing (edamame_repo_add_line).
edamame_repo_file_size() {
    if [ -r "$1" ]; then
        _repo_size=$(wc -c < "$1") || return 1
    elif [ -n "$SUDO" ] && $SUDO test -r "$1" 2>/dev/null; then
        _repo_size=$($SUDO wc -c "$1" 2>/dev/null) || return 1
    else
        return 1
    fi
    # Some implementations of wc put blanks before the number, and wc names
    # after it the file it was given.
    _repo_size="${_repo_size#"${_repo_size%%[! ]*}"}"
    _repo_size="${_repo_size%%[!0-9]*}"
    if [ -z "$_repo_size" ]; then
        return 1
    fi
    printf '%s\n' "$_repo_size"
}

# Print the lines of standard input that are neither blank nor comments.
edamame_repo_active_lines() {
    grep -v '^[[:space:]]*#' | grep -v '^[[:space:]]*$'
}

# Print the state of the key file <path>, given the SHA-256 of the embedded
# bytes and the SHA-256 of the earlier files of ours:
#   absent    no file, or an empty one
#   good      the embedded bytes, in a file every account can read
#   mode      the embedded bytes, in a file other accounts cannot read
#   previous  a file an earlier installer wrote, which this one replaces
#   other     anything else, whatever it holds: left as it is
#   unread    a file that could not be read or checked: left as it is
# A directory is "other". So is a symbolic link, unless the file it leads to
# is good: a link is the administrator's, it is never replaced and nothing is
# written or changed through it. The comparison is on the whole digest.
edamame_repo_key_state() {
    _repo_link="false"
    if [ -L "$1" ]; then
        _repo_link="true"
        if [ ! -f "$1" ] || [ ! -s "$1" ]; then
            echo "other"
            return 0
        fi
    elif [ ! -e "$1" ]; then
        echo "absent"
        return 0
    elif [ ! -f "$1" ]; then
        echo "other"
        return 0
    elif [ ! -s "$1" ]; then
        echo "absent"
        return 0
    fi
    _repo_sum=$(edamame_repo_file_sha256 "$1") || _repo_sum=""
    if [ -z "$_repo_sum" ]; then
        echo "unread"
    elif [ "$_repo_sum" = "$2" ]; then
        case "$(ls -lLd "$1" 2>/dev/null)" in
            -??????r*)
                echo "good"
                ;;
            *)
                if [ "$_repo_link" = "true" ]; then
                    echo "other"
                else
                    echo "mode"
                fi
                ;;
        esac
    else
        if [ "$_repo_link" != "true" ]; then
            for _repo_previous in $3; do
                if [ "$_repo_sum" = "$_repo_previous" ]; then
                    echo "previous"
                    return 0
                fi
            done
        fi
        echo "other"
    fi
}

# Write the bytes <producer> prints as the key file <path>, whose SHA-256
# must be <sha256>. The bytes are checked before anything is written (a cut
# or altered script, a missing or broken base64), and again in a temporary
# file beside the target (a short write), which is then renamed over the
# target: the target is never read half-written, and it is read once more in
# place. On failure EDAMAME_REPO_FAILURE says why and the target is as it
# was.
edamame_repo_key_write() {
    _repo_sum=$("$1" 2>/dev/null | edamame_repo_sha256) || _repo_sum=""
    if [ -z "$_repo_sum" ] || [ "$_repo_sum" != "$3" ]; then
        EDAMAME_REPO_FAILURE="this installer could not reproduce the signing key it carries (it needs base64 and sha256sum, and a complete copy of itself)"
        return 1
    fi
    _repo_tmp=$($SUDO mktemp "$2.XXXXXX" 2>/dev/null) || _repo_tmp=""
    if [ -z "$_repo_tmp" ]; then
        EDAMAME_REPO_FAILURE="could not write $2"
        return 1
    fi
    if ! "$1" 2>/dev/null | $SUDO tee "$_repo_tmp" >/dev/null 2>&1 ||
        ! $SUDO chmod 644 "$_repo_tmp" 2>/dev/null ||
        [ "$(edamame_repo_file_sha256 "$_repo_tmp")" != "$3" ] ||
        ! $SUDO mv -f "$_repo_tmp" "$2" 2>/dev/null; then
        $SUDO rm -f "$_repo_tmp" 2>/dev/null || true
        EDAMAME_REPO_FAILURE="could not write $2"
        return 1
    fi
    if [ "$(edamame_repo_key_state "$2" "$3" "")" != "good" ]; then
        EDAMAME_REPO_FAILURE="$2 does not hold the signing key after it was written"
        return 1
    fi
}

# Bring the key file <path>, in <state>, to the embedded bytes: <producer>
# <path> <sha256> <state>. Only a file that is absent, previous or good in the
# wrong mode is written or changed. EDAMAME_REPO_KEY_CREATED is "true" when
# there was no file before.
edamame_repo_key_settle() {
    EDAMAME_REPO_KEY_CREATED="false"
    case "$4" in
        good)
            return 0
            ;;
        mode)
            if ! $SUDO chmod 644 "$2" 2>/dev/null; then
                EDAMAME_REPO_FAILURE="could not make $2 readable by every account"
                return 1
            fi
            return 0
            ;;
        absent | previous)
            _repo_created="false"
            if [ ! -e "$2" ]; then
                _repo_created="true"
            fi
            edamame_repo_key_write "$1" "$2" "$3" || return 1
            EDAMAME_REPO_KEY_CREATED="$_repo_created"
            return 0
            ;;
    esac
    EDAMAME_REPO_FAILURE="$2 is not a file this installer writes"
    return 1
}

# Add <line> to <file>, on a line of its own. A file that exists is appended
# to, so that its other lines, its mode, its owner and a symbolic link are
# kept; a new one is made readable by every account, through a temporary file
# beside it. The line is then read back. Fails, with the reason in
# EDAMAME_REPO_FAILURE, when the line is not there on a line of its own; the
# caller then takes back what a write that failed or stopped half way left
# (edamame_repo_take_back). Nothing is written to a path that is not a
# regular file: a write to a FIFO nobody reads would never return.
#
# One privileged command at a time: the last byte of the file is read before
# the append starts, not inside the pipeline that feeds it. Two sudo processes
# alive at once can both ask for a password on one terminal, where the run
# then stops or shows the password typed.
edamame_repo_add_line() {
    EDAMAME_REPO_LINE_CREATED="false"
    EDAMAME_REPO_LINE_SIZE=""
    EDAMAME_REPO_FAILURE="could not write $1"
    if [ -e "$1" ] && [ ! -f "$1" ]; then
        EDAMAME_REPO_FAILURE="$1 is not a regular file"
        return 1
    fi
    if [ -e "$1" ] || [ -L "$1" ]; then
        if [ -e "$1" ]; then
            EDAMAME_REPO_LINE_SIZE=$(edamame_repo_file_size "$1") || return 1
        else
            # A link that leads nowhere: the append creates its target.
            EDAMAME_REPO_LINE_SIZE="0"
        fi
        # The last byte; nothing when it is a line end or when the read
        # failed. An entry then written behind a last line without a line end
        # does not read back as a line of its own, and the add fails.
        _repo_last=""
        if [ "$EDAMAME_REPO_LINE_SIZE" -gt 0 ]; then
            _repo_last=$(edamame_repo_cat "$1" | tail -c 1) || _repo_last=""
        fi
        _repo_appended="true"
        if [ -n "$_repo_last" ]; then
            printf '\n%s\n' "$2"
        else
            printf '%s\n' "$2"
        fi | $SUDO tee -a "$1" >/dev/null 2>&1 || _repo_appended="false"
        if [ "$_repo_appended" = "true" ] && edamame_repo_cat "$1" | grep -q -x -F -- "$2"; then
            return 0
        fi
    else
        _repo_tmp=$($SUDO mktemp "$1.XXXXXX" 2>/dev/null) || _repo_tmp=""
        if [ -z "$_repo_tmp" ]; then
            return 1
        fi
        if ! printf '%s\n' "$2" | $SUDO tee "$_repo_tmp" >/dev/null 2>&1 ||
            ! $SUDO chmod 644 "$_repo_tmp" 2>/dev/null ||
            ! $SUDO mv -f "$_repo_tmp" "$1" 2>/dev/null; then
            $SUDO rm -f "$_repo_tmp" 2>/dev/null || true
            return 1
        fi
        EDAMAME_REPO_LINE_CREATED="true"
        if edamame_repo_cat "$1" | grep -q -x -F -- "$2"; then
            return 0
        fi
    fi
    return 1
}

# Take back what the last edamame_repo_add_line wrote to <file>, whether it
# succeeded or not. A file it created is removed. One it appended to is cut
# back, in place, to the size it had: its other lines, its mode, its owner
# and a symbolic link are kept, and the target a link that led nowhere got is
# left empty. The cut is by size: a line another program appended to the file
# after this run's line (while apt was asked about the list) goes with it.
# Nothing is done when it wrote nothing (it stopped before its first write).
# Fails when the file is not as it was afterwards.
edamame_repo_drop_line() {
    if [ "$EDAMAME_REPO_LINE_CREATED" = "true" ]; then
        $SUDO rm -f "$1" 2>/dev/null || true
        if [ -e "$1" ] || [ -L "$1" ]; then
            return 1
        fi
        return 0
    fi
    if [ -z "$EDAMAME_REPO_LINE_SIZE" ]; then
        return 0
    fi
    if [ ! -e "$1" ]; then
        return 0
    fi
    _repo_now=$(edamame_repo_file_size "$1") || return 1
    if [ "$_repo_now" -gt "$EDAMAME_REPO_LINE_SIZE" ]; then
        $SUDO dd if=/dev/null of="$1" bs=1 seek="$EDAMAME_REPO_LINE_SIZE" >/dev/null 2>&1 || true
        _repo_now=$(edamame_repo_file_size "$1") || return 1
    fi
    [ "$_repo_now" -eq "$EDAMAME_REPO_LINE_SIZE" ]
}

# Take back what this run wrote for a repository whose list <list> could not
# be written, or was refused: the line of the last edamame_repo_add_line,
# then the key file <key> when this run created it. The key goes only when
# the list is as it was: an entry that could not be taken out keeps the key
# it names. Fails when the list is not as it was.
edamame_repo_take_back() {
    edamame_repo_drop_line "$1" || return 1
    if [ "$EDAMAME_REPO_KEY_CREATED" = "true" ]; then
        $SUDO rm -f "$2" 2>/dev/null || true
    fi
}

# ── APT ──────────────────────────────────────────────────────────

# One warning for the APT repository in a run.
edamame_apt_warn() {
    if [ "$EDAMAME_APT_WARNED" != "true" ]; then
        warn "$1"
    fi
    EDAMAME_APT_WARNED="true"
}

# Classify the EDAMAME source list by its active lines:
#   absent    no file, or an empty one
#   inactive  no active line: every entry is commented out
#   ours      every active line names the EDAMAME repository and the EDAMAME
#             keyring: the list this installer writes
#   managed   an active line names the EDAMAME repository in another form
#             (another keyring, http, other entries beside it)
#   foreign   active lines, none of which names the EDAMAME repository
#   unread    a file that could not be read, or a path that is not a regular
#             file (a directory, a FIFO, a device, a link to one): left as
#             it is, and never opened
# The repository is matched on its host and path, whatever the scheme.
edamame_apt_own_list_state() {
    if [ -e "$EDAMAME_APT_LIST" ] && [ ! -f "$EDAMAME_APT_LIST" ]; then
        echo "unread"
        return 0
    fi
    if [ ! -s "$EDAMAME_APT_LIST" ]; then
        echo "absent"
        return 0
    fi
    if ! _apt_text=$(edamame_repo_cat "$EDAMAME_APT_LIST"); then
        echo "unread"
        return 0
    fi
    _apt_entries=$(printf '%s\n' "$_apt_text" | edamame_repo_active_lines) || true
    if [ -z "$_apt_entries" ]; then
        echo "inactive"
    elif ! printf '%s\n' "$_apt_entries" | grep -q -F "${EDAMAME_APT_REPO_URL#*://}"; then
        echo "foreign"
    elif printf '%s\n' "$_apt_entries" | grep -v -F "$EDAMAME_APT_REPO_URL" | grep -q .; then
        echo "managed"
    elif printf '%s\n' "$_apt_entries" | grep -v -F "signed-by=$EDAMAME_APT_KEYRING" | grep -q .; then
        echo "managed"
    else
        echo "ours"
    fi
}

# Read a file of sources in the deb822 format on standard input and print
# how it names the EDAMAME repository: "enabled" when a stanza apt uses names
# it, "disabled" when every stanza that names it is switched off (Enabled
# with one of the values apt reads as no; of several Enabled fields the last
# one counts, as for apt), nothing when no stanza names it. A line of blanks
# ends a stanza here, and not for apt: the fields after it are then not read
# as part of the stanza, which can only find a repository in use that apt
# has switched off, and then nothing is written.
edamame_apt_stanzas() {
    awk -v repo="${EDAMAME_APT_REPO_URL#*://}" '
        function stanza_end() {
            if (names && off) {
                disabled = 1
            } else if (names) {
                enabled = 1
            }
            names = 0
            off = 0
        }
        /^[ \t]*$/ { stanza_end(); next }
        /^#/ { next }
        {
            if (index($0, repo) > 0) {
                names = 1
            }
            if (tolower($0) ~ /^enabled[ \t]*:/) {
                off = (tolower($0) ~ /^enabled[ \t]*:[ \t]*(no|false|off|0|without|disable)[ \t]*$/)
            }
        }
        END {
            stanza_end()
            if (enabled) {
                print "enabled"
            } else if (disabled) {
                print "disabled"
            }
        }'
}

# The same, looking further when the list is not in use: the repository is
# "managed" when an active line of another source apt reads names it (the
# other files of the directory, in either format, and sources.list). A
# second entry for one repository gives apt a duplicate, and with another
# Signed-By value apt refuses every source of the host. When the only files
# that name it are deb822 files whose stanzas for it are all switched off,
# the state is "disabled <file>", with the first of them: the administrator
# switched the repository off, and it is not switched on again here.
edamame_apt_list_state() {
    _apt_state=$(edamame_apt_own_list_state)
    case "$_apt_state" in
        ours | managed | unread)
            echo "$_apt_state"
            return 0
            ;;
    esac
    _apt_dir=$(dirname "$EDAMAME_APT_LIST")
    _apt_disabled=""
    for _apt_other in "$_apt_dir"/*.list "$_apt_dir"/*.sources "$(dirname "$_apt_dir")/sources.list"; do
        if [ "$_apt_other" = "$EDAMAME_APT_LIST" ] || [ ! -f "$_apt_other" ]; then
            continue
        fi
        if ! edamame_repo_cat "$_apt_other" | edamame_repo_active_lines | grep -q -F "${EDAMAME_APT_REPO_URL#*://}"; then
            continue
        fi
        case "$_apt_other" in
            *.sources)
                if [ "$(edamame_repo_cat "$_apt_other" | edamame_apt_stanzas 2>/dev/null)" = "disabled" ]; then
                    if [ -z "$_apt_disabled" ]; then
                        _apt_disabled="$_apt_other"
                    fi
                    continue
                fi
                ;;
        esac
        echo "managed"
        return 0
    done
    if [ -n "$_apt_disabled" ]; then
        echo "disabled $_apt_disabled"
        return 0
    fi
    echo "$_apt_state"
}

# Run `apt-get update` with the arguments given and return its status. When
# another program uses apt it waits, EDAMAME_APT_LOCK_WAIT seconds at most:
# DPkg::Lock::Timeout is about dpkg's lock, and an update that finds the lock
# of the package lists taken fails at once. EDAMAME_APT_UPDATE_SAID is what
# apt printed the last time it ran.
edamame_apt_update() {
    _apt_waited=0
    while :; do
        _apt_update_status=0
        EDAMAME_APT_UPDATE_SAID=$(
            LC_ALL=C
            export LC_ALL
            $SUDO apt-get update "$@" < /dev/null 2>&1
        ) || _apt_update_status=$?
        if [ "$_apt_update_status" -eq 0 ] || [ "$_apt_waited" -ge "$EDAMAME_APT_LOCK_WAIT" ]; then
            return "$_apt_update_status"
        fi
        case "$EDAMAME_APT_UPDATE_SAID" in
            *"Could not get lock "*) ;;
            *) return "$_apt_update_status" ;;
        esac
        if [ "$_apt_waited" -eq 0 ]; then
            info "Another program is using apt: waiting for it, $EDAMAME_APT_LOCK_WAIT seconds at most..."
        fi
        sleep 5
        _apt_waited=$((_apt_waited + 5))
    done
}

# Ask apt whether it accepts the EDAMAME source list: `apt-get update`
# restricted to that list, which leaves the lists of the other sources as
# they are. Status 0 when apt accepts the repository, and also when it cannot
# reach it (no network leaves warnings and status 0). Another status, the one
# apt-get gave, when apt refuses the repository, as it does when the keyring
# cannot check the signature of the repository, and when apt could not run
# the update at all, as while another package manager holds its lock for
# longer than edamame_apt_update waits.
# EDAMAME_APT_CHECK_SAID is then the first error apt printed, or empty: the
# text of its first "E: " line that holds printable ASCII only (a line with
# any other byte is passed over), cut at 200 bytes. apt runs in the C locale
# for this question, so that the text is its untranslated one. The locale is
# set inside the command substitution and not by an assignment before the
# command: with that form bash prints a warning of its own when the locale
# of the session is one the host does not have. Nothing else of what apt
# prints is kept or shown.
edamame_apt_check_list() {
    edamame_apt_update \
        -o Dir::Etc::sourcelist="$EDAMAME_APT_LIST" \
        -o Dir::Etc::sourceparts=- \
        -o APT::Get::List-Cleanup=0 && return 0
    _apt_check_status=$?
    EDAMAME_APT_CHECK_SAID=$(printf '%s\n' "$EDAMAME_APT_UPDATE_SAID" | LC_ALL=C grep -m 1 '^E: [ -~]*$' | cut -b 4-203) || EDAMAME_APT_CHECK_SAID=""
    return "$_apt_check_status"
}

# <mode> is "setup" (make the repository usable, add it when it is nowhere)
# or "repair" (only restore the keyring of a list that is ours).
# shellcheck disable=SC2034 # EDAMAME_APT_REPO_CHANGED is read by the caller
edamame_apt_run() {
    EDAMAME_APT_REPO_CHANGED="false"
    EDAMAME_REPO_KEY_CREATED="false"
    if [ "$1" = "repair" ]; then
        _apt_list_state=$(edamame_apt_own_list_state)
        if [ "$_apt_list_state" != "ours" ]; then
            return 0
        fi
    else
        _apt_list_state=$(edamame_apt_list_state)
    fi
    case "$_apt_list_state" in
        managed | unread)
            return 0
            ;;
        foreign)
            edamame_apt_warn "EDAMAME APT repository not added: $EDAMAME_APT_LIST exists and names another repository (left as it is)"
            return 1
            ;;
        "disabled "*)
            edamame_apt_warn "EDAMAME APT repository not used: it is configured in ${_apt_list_state#disabled } and disabled there (left as it is)"
            return 1
            ;;
    esac
    _apt_key_state=$(edamame_repo_key_state "$EDAMAME_APT_KEYRING" "$EDAMAME_APT_KEYRING_SHA256" "$EDAMAME_APT_KEYRING_PREVIOUS_SHA256")
    case "$_apt_key_state" in
        other | unread)
            # Not a keyring this installer wrote: never replaced. Under a
            # list that is ours apt decides; no list is added that would
            # point apt at a key this installer did not check.
            if [ "$_apt_list_state" = "ours" ]; then
                return 0
            fi
            edamame_apt_warn "EDAMAME APT repository not added: $EDAMAME_APT_KEYRING exists and is not the keyring this installer writes (left as it is)"
            return 1
            ;;
    esac
    if [ "$_apt_list_state" != "ours" ]; then
        info "Adding EDAMAME APT repository..."
    elif [ "$_apt_key_state" != "good" ]; then
        info "Repairing the EDAMAME APT keyring..."
    fi
    if [ "$_apt_key_state" != "good" ]; then
        if ! edamame_repo_key_settle edamame_apt_keyring_bytes "$EDAMAME_APT_KEYRING" "$EDAMAME_APT_KEYRING_SHA256" "$_apt_key_state"; then
            if [ "$_apt_list_state" != "ours" ]; then
                edamame_apt_warn "EDAMAME APT repository not added: $EDAMAME_REPO_FAILURE"
                return 1
            fi
            edamame_apt_warn "EDAMAME APT keyring not repaired: $EDAMAME_REPO_FAILURE"
            # A keyring that is in place is left to apt. Without one apt
            # cannot use the repository.
            if [ "$_apt_key_state" = "absent" ]; then
                return 1
            fi
            return 0
        fi
        EDAMAME_APT_REPO_CHANGED="true"
        info "Signing key in place ($EDAMAME_APT_KEYRING)"
    fi
    if [ "$_apt_list_state" != "ours" ]; then
        _apt_arch=$(dpkg --print-architecture 2>/dev/null) || _apt_arch=""
        if [ -z "$_apt_arch" ]; then
            _apt_arch="amd64"
        fi
        if ! edamame_repo_add_line "$EDAMAME_APT_LIST" "deb [arch=$_apt_arch signed-by=$EDAMAME_APT_KEYRING] $EDAMAME_APT_REPO_URL stable main"; then
            if edamame_repo_take_back "$EDAMAME_APT_LIST" "$EDAMAME_APT_KEYRING"; then
                edamame_apt_warn "EDAMAME APT repository not added: $EDAMAME_REPO_FAILURE"
            else
                edamame_apt_warn "EDAMAME APT repository: $EDAMAME_REPO_FAILURE, which may now hold an incomplete line"
            fi
            return 1
        fi
        # apt has the last word on what this run wrote. A repository it
        # refuses with the keyring this installer carries (the repository
        # changed its signing key after this copy was made) would make every
        # `apt-get update` of the host fail: the entry is taken back, and the
        # keyring with it when this run created it. The same when apt could
        # not run the update at all (another package manager holds its lock):
        # a later run adds the repository. The warning gives the status and
        # the first error apt printed, which says which of the two it was.
        _apt_check=0
        edamame_apt_check_list || _apt_check=$?
        if [ "$_apt_check" -ne 0 ]; then
            _apt_check_said="status $_apt_check${EDAMAME_APT_CHECK_SAID:+: $EDAMAME_APT_CHECK_SAID}"
            if edamame_repo_take_back "$EDAMAME_APT_LIST" "$EDAMAME_APT_KEYRING"; then
                edamame_apt_warn "EDAMAME APT repository not added: apt-get update failed on it ($_apt_check_said); if apt does not accept the signature of the repository, a newer copy of this installer is needed"
            else
                edamame_apt_warn "EDAMAME APT repository: apt-get update failed on it ($_apt_check_said), and its entry could not be taken out of $EDAMAME_APT_LIST"
            fi
            return 1
        fi
        EDAMAME_APT_REPO_CHANGED="true"
        info "Repository added ($EDAMAME_APT_LIST)"
    fi
    return 0
}

# Make sure apt can use the EDAMAME repository, before a package is installed
# from it. Returns 0 when apt is to be used: the repository was set up, was
# already there, or is configured in a form this installer leaves alone. In
# that case EDAMAME_APT_REPO_CHANGED is "true" when the keyring or the list
# was written. Returns 1, with the reason in one warning, when the repository
# is not there and was not added, was added and taken back because
# `apt-get update` failed on it, or is configured in another file and
# switched off there: the caller installs the binary instead, and
# EDAMAME_APT_REPO_CHANGED is "false" whatever the run wrote on its way.
# shellcheck disable=SC2034 # EDAMAME_APT_REPO_CHANGED is read by the caller
ensure_edamame_apt_repository() {
    edamame_apt_run setup && return 0
    EDAMAME_APT_REPO_CHANGED="false"
    return 1
}

# What every run does first: under a list this installer wrote, restore a
# keyring that is missing, empty, an earlier one of ours, or unreadable by
# apt. It reads as the invoking account, uses no network and no temporary
# directory, prints nothing when nothing is to be done, does nothing in every
# other state, and never fails.
repair_edamame_apt_repository() {
    edamame_apt_run repair || true
}

# ── APK (Alpine) ─────────────────────────────────────────────────

# One warning for the APK repository in a run.
edamame_apk_warn() {
    if [ "$EDAMAME_APK_WARNED" != "true" ]; then
        warn "$1"
    fi
    EDAMAME_APK_WARNED="true"
}

# Classify the EDAMAME entry among the active lines of apk's repositories:
#   absent   no active line names the repository
#   ours     an active line of the repositories file is the repository URL
#            alone: what this installer writes
#   managed  an active line names it in another form (a tag, http), or a file
#            of the repositories.d directory (apk-tools 3) names it
#   unread   the repositories file could not be read, or its path is not a
#            regular file (a directory, a FIFO, a device, a link to one):
#            left as it is, and never opened
edamame_apk_repo_state() {
    if [ -e "$EDAMAME_APK_REPOSITORIES" ] && [ ! -f "$EDAMAME_APK_REPOSITORIES" ]; then
        echo "unread"
        return 0
    fi
    if [ -s "$EDAMAME_APK_REPOSITORIES" ]; then
        if ! _apk_text=$(edamame_repo_cat "$EDAMAME_APK_REPOSITORIES"); then
            echo "unread"
            return 0
        fi
        _apk_entries=$(printf '%s\n' "$_apk_text" | edamame_repo_active_lines) || true
        if printf '%s\n' "$_apk_entries" | grep -q -x -F "$EDAMAME_APK_REPO_URL"; then
            echo "ours"
            return 0
        elif printf '%s\n' "$_apk_entries" | grep -q -F "${EDAMAME_APK_REPO_URL#*://}"; then
            echo "managed"
            return 0
        fi
    fi
    for _apk_other in "$(dirname "$EDAMAME_APK_REPOSITORIES")"/repositories.d/*.list; do
        if [ ! -f "$_apk_other" ]; then
            continue
        fi
        if edamame_repo_cat "$_apk_other" | edamame_repo_active_lines | grep -q -F "${EDAMAME_APK_REPO_URL#*://}"; then
            echo "managed"
            return 0
        fi
    done
    echo "absent"
}

# Write the key the repository changes to beside the present one, under an
# entry that is ours, when it is not there. A file that is there is left as it
# is, and a failure is said and is no failure of the repository: apk goes on
# with the present key.
edamame_apk_settle_next_key() {
    if [ -z "$EDAMAME_APK_NEXT_KEY" ] ||
        [ "$(edamame_repo_key_state "$EDAMAME_APK_NEXT_KEY" "$EDAMAME_APK_NEXT_KEY_SHA256" "")" != "absent" ]; then
        return 0
    fi
    if edamame_repo_key_settle edamame_apk_next_key_bytes "$EDAMAME_APK_NEXT_KEY" "$EDAMAME_APK_NEXT_KEY_SHA256" absent; then
        info "Next signing key in place ($EDAMAME_APK_NEXT_KEY)"
    else
        edamame_apk_warn "EDAMAME APK repository: its next signing key is not in place: $EDAMAME_REPO_FAILURE"
    fi
}

# <mode> is "setup" (make the repository usable, add it when it is nowhere)
# or "repair" (only restore the keys of an entry that is ours).
edamame_apk_run() {
    EDAMAME_REPO_KEY_CREATED="false"
    _apk_repo_state=$(edamame_apk_repo_state)
    case "$_apk_repo_state" in
        managed | unread)
            return 0
            ;;
        absent)
            if [ "$1" = "repair" ]; then
                return 0
            fi
            # The repository has packages for two architectures. On another
            # one its entry would be an index apk cannot fetch, at every
            # `apk update` of the host: nothing is added.
            _apk_arch=$(apk --print-arch 2>/dev/null) || _apk_arch=""
            case "$_apk_arch" in
                x86_64 | aarch64) ;;
                *)
                    edamame_apk_warn "EDAMAME APK repository not added: it has no packages for this architecture (${_apk_arch:-not reported by apk})"
                    return 1
                    ;;
            esac
            ;;
    esac
    _apk_key_state=$(edamame_repo_key_state "$EDAMAME_APK_KEY" "$EDAMAME_APK_KEY_SHA256" "$EDAMAME_APK_KEY_PREVIOUS_SHA256")
    case "$_apk_key_state" in
        mode)
            # apk reads its keys as root: the mode does not matter to it.
            _apk_key_state="good"
            ;;
        other | unread)
            # Not a key file this installer wrote: never replaced. Under an
            # entry that is ours apk decides; no entry is added beside a key
            # this installer did not check.
            if [ "$_apk_repo_state" = "ours" ]; then
                return 0
            fi
            edamame_apk_warn "EDAMAME APK repository not added: $EDAMAME_APK_KEY exists and is not the key file this installer writes (left as it is)"
            return 1
            ;;
    esac
    if [ "$_apk_repo_state" != "ours" ]; then
        info "Adding EDAMAME APK repository..."
    elif [ "$_apk_key_state" != "good" ]; then
        info "Repairing the EDAMAME APK signing key..."
    fi
    if [ "$_apk_key_state" != "good" ]; then
        if ! edamame_repo_key_settle edamame_apk_key_bytes "$EDAMAME_APK_KEY" "$EDAMAME_APK_KEY_SHA256" "$_apk_key_state"; then
            if [ "$_apk_repo_state" != "ours" ]; then
                edamame_apk_warn "EDAMAME APK repository not added: $EDAMAME_REPO_FAILURE"
                return 1
            fi
            edamame_apk_warn "EDAMAME APK signing key not repaired: $EDAMAME_REPO_FAILURE"
            # A key that is in place is left to apk. Without one apk cannot
            # use the repository.
            if [ "$_apk_key_state" = "absent" ]; then
                return 1
            fi
            return 0
        fi
        info "Signing key in place ($EDAMAME_APK_KEY)"
    fi
    if [ "$_apk_repo_state" != "ours" ]; then
        if ! edamame_repo_add_line "$EDAMAME_APK_REPOSITORIES" "$EDAMAME_APK_REPO_URL"; then
            if edamame_repo_take_back "$EDAMAME_APK_REPOSITORIES" "$EDAMAME_APK_KEY"; then
                edamame_apk_warn "EDAMAME APK repository not added: $EDAMAME_REPO_FAILURE"
            else
                edamame_apk_warn "EDAMAME APK repository: $EDAMAME_REPO_FAILURE, which may now hold an incomplete line"
            fi
            return 1
        fi
        info "Repository added ($EDAMAME_APK_REPOSITORIES)"
    fi
    edamame_apk_settle_next_key
    return 0
}

# Make sure apk can use the EDAMAME repository, before a package is installed
# from it. Returns 0 when apk is to be used: the repository was set up, was
# already there, or is configured in a form this installer leaves alone.
# Returns 1, with the reason in one warning, when the repository is not there
# and was not added (it has no packages for the architecture of the host, or
# something could not be written): the caller installs the binary instead.
ensure_edamame_apk_repository() {
    edamame_apk_run setup
}

# What every run does first: under an entry this installer wrote, restore a
# signing key that is missing, empty or an earlier one of ours. Like its APT
# counterpart it does nothing in every other state.
repair_edamame_apk_repository() {
    edamame_apk_run repair || true
}
#
# <<< EDAMAME package repositories (APT, APK) <<<

# All that this script does, up to the last line of the file, which calls it
# (see edamame_install_ended). The lines keep the indentation they had.
edamame_install_main() {
EDAMAME_INSTALL_STARTED="true"

# ── Parse arguments ──────────────────────────────────────────────

CONFIG_INSTALL_DIR=""
CONFIG_FORCE_BINARY="false"
CONFIG_VERSION=""

while [ $# -gt 0 ]; do
    case "$1" in
        --install-dir)   CONFIG_INSTALL_DIR="$2"; shift 2 ;;
        --force-binary)  CONFIG_FORCE_BINARY="true"; shift ;;
        --version)       CONFIG_VERSION="$2"; shift 2 ;;
        *)               warn "Unknown option: $1"; shift ;;
    esac
done

# ── Platform detection ───────────────────────────────────────────

PLATFORM=$(detect_platform)
ARCH=$(uname -m 2>/dev/null || echo "unknown")
LINUX_ARCH_NORMALIZED="$ARCH"
LINUX_LIBC_FLAVOR="gnu"

case "$PLATFORM" in
    linux)
        case "$ARCH" in
            armv7l|armhf) LINUX_ARCH_NORMALIZED="armv7" ;;
        esac
        if [ -f /etc/os-release ]; then
            . /etc/os-release
            if [ "$ID" = "alpine" ]; then
                LINUX_LIBC_FLAVOR="musl"
            else
                GLIBC_VERSION=$(detect_glibc_version)
                case "$ARCH" in
                    x86_64)
                        if [ -n "$GLIBC_VERSION" ] && version_lt "$GLIBC_VERSION" "2.29"; then
                            LINUX_LIBC_FLAVOR="musl"
                        fi ;;
                    aarch64)
                        if [ -n "$GLIBC_VERSION" ] && version_lt "$GLIBC_VERSION" "2.35"; then
                            LINUX_LIBC_FLAVOR="musl"
                        fi ;;
                esac
            fi
        fi ;;
    macos)   ID="macos" ;;
    windows) ID="windows" ;;
    *)       error "Unsupported platform." ;;
esac

# ── Resolve install directory and sudo ───────────────────────────

INSTALL_DIR="$CONFIG_INSTALL_DIR"
if [ -z "$INSTALL_DIR" ]; then
    case "$PLATFORM" in
        linux|macos) INSTALL_DIR="/usr/local/bin" ;;
        windows)     INSTALL_DIR="$HOME" ;;
    esac
fi

SUDO=""
if [ "$PLATFORM" != "windows" ] && [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    fi
fi

# A repository entry this installer wrote whose signing key is missing makes
# every `apt-get update` of the host fail, and leaves apk a repository it
# cannot check, whatever this run goes on to do (install the binary, use the
# package manager). Restore the key before anything else uses the package
# manager. Nothing is removed, and a host that is already right is left
# untouched.
if [ "$PLATFORM" = "linux" ]; then
    repair_edamame_apt_repository || true
    repair_edamame_apk_repository || true
fi

# ── Resolve version ─────────────────────────────────────────────

VERSION="$CONFIG_VERSION"
if [ -z "$VERSION" ]; then
    # May stay empty (no network, a proxy, a rate limit). A package manager
    # install below does not need it; the binary download stops with an error
    # instead of installing a hardcoded old release, whose compiled-in RPC stub
    # registry misses methods current daemons serve.
    VERSION=$(fetch_latest_version)
fi

# ── Build artifact name and URL ──────────────────────────────────

ARTIFACT_EXT=""
case "$PLATFORM" in
    # Empty: no program is published for this computer. The download below
    # says so, after the package managers had their turn.
    linux)   SUFFIX=$(determine_linux_suffix "$LINUX_ARCH_NORMALIZED" "$LINUX_LIBC_FLAVOR") || SUFFIX="" ;;
    macos)   SUFFIX="universal-apple-darwin" ;;
    windows) SUFFIX="x86_64-pc-windows-msvc"; ARTIFACT_EXT=".exe" ;;
esac

TARGET_NAME="edamame_cli${ARTIFACT_EXT}"
TARGET_PATH="$INSTALL_DIR/$TARGET_NAME"
# Where the APT and the APK package put the program, and Alpine its libgcc.
PACKAGED_BIN="/usr/bin/edamame_cli"
MUSL_LIBGCC="/usr/lib/libgcc_s.so.1"

# ── APT / APK package path (Linux, non-forced) ──────────────────

pkg_installed="false"

if [ "$PLATFORM" = "linux" ] && [ "$CONFIG_FORCE_BINARY" != "true" ]; then
    case "${ID:-}" in
        alpine)
            if command -v apk >/dev/null 2>&1; then
                # The repository is added only with its signing key in
                # place. When it is not there and cannot be added, the binary
                # is installed instead.
                if ensure_edamame_apk_repository; then
                    # An index that cannot be refreshed (another repository
                    # of the host that does not answer, no network) does not
                    # end the installer: the package is tried all the same.
                    $SUDO apk update < /dev/null || warn "apk update failed (status $?); trying the package all the same"
                    # A package install that fails falls back to the binary.
                    # The repository stays: it is added only with its signing
                    # key in place, and nothing that was on the host before
                    # this run is removed.
                    $SUDO apk add --no-cache --upgrade edamame-cli < /dev/null && pkg_installed="true"
                fi
            fi
            ;;
        ubuntu|debian|raspbian|pop|linuxmint|elementary|zorin)
            if command -v apt-get >/dev/null 2>&1; then
                # The repository is added only with its signing key in
                # place. When it is not there and cannot be added, the binary
                # is installed instead.
                if ensure_edamame_apt_repository; then
                    # A refresh that fails (another source of the host that
                    # is broken, no network) does not end the installer: the
                    # package is tried all the same.
                    if ! edamame_apt_update -qq; then
                        warn "apt-get update failed; trying the package all the same"
                        printf '%s\n' "$EDAMAME_APT_UPDATE_SAID" | tail -n 5
                    fi
                    # A package install that fails falls back to the binary.
                    # The repository stays: when this run added it,
                    # `apt-get update` accepted it with its signing key; when
                    # it was there before, it is left as it was.
                    $SUDO apt-get -o DPkg::Lock::Timeout=300 install -y edamame-cli < /dev/null && pkg_installed="true"
                fi
            fi
            ;;
    esac
fi

# macOS: try Homebrew first unless forced
if [ "$PLATFORM" = "macos" ] && [ "$CONFIG_FORCE_BINARY" != "true" ]; then
    if command -v brew >/dev/null 2>&1; then
        # Homebrew 6.0.0 Tap Trust: fully-qualified name self-trusts (and auto-taps)
        # the EDAMAME tap; a short name from an untrusted tap is refused.
        if brew list edamame-cli >/dev/null 2>&1; then
            brew upgrade edamametechnologies/tap/edamame-cli >/dev/null 2>&1 || true
        else
            brew install edamametechnologies/tap/edamame-cli >/dev/null 2>&1 || true
        fi
        if command -v edamame_cli >/dev/null 2>&1; then
            pkg_installed="true"
        fi
    fi
fi

# Windows: try Chocolatey first unless forced
if [ "$PLATFORM" = "windows" ] && [ "$CONFIG_FORCE_BINARY" != "true" ]; then
    if command -v choco >/dev/null 2>&1; then
        if choco list --local-only --exact edamame-cli 2>/dev/null | grep -q "^edamame-cli "; then
            choco upgrade edamame-cli -y 2>/dev/null < /dev/null || true
        else
            choco install edamame-cli -y 2>/dev/null < /dev/null || true
        fi
        if command -v edamame_cli.exe >/dev/null 2>&1 || command -v edamame_cli >/dev/null 2>&1; then
            pkg_installed="true"
        fi
    fi
fi

# ── Binary download fallback ────────────────────────────────────

if [ "$pkg_installed" != "true" ]; then
    if [ -z "$VERSION" ]; then
        error "Could not determine the latest edamame_cli release (${REPO_BASE_URL}/releases/latest and the GitHub API did not answer). Pass --version <VERSION> to install a specific release; the list is at ${REPO_BASE_URL}/releases"
    fi
    if [ -z "$SUFFIX" ]; then
        if [ "$LINUX_LIBC_FLAVOR" = "musl" ]; then
            error "There is no edamame_cli for this computer: the build for Alpine (musl) exists for x86_64 and aarch64, and this one is $LINUX_ARCH_NORMALIZED. Nothing was installed."
        fi
        error "There is no edamame_cli for this computer: unsupported Linux architecture $LINUX_ARCH_NORMALIZED. Nothing was installed."
    fi
    ARTIFACT_NAME="edamame_cli-${VERSION}-${SUFFIX}${ARTIFACT_EXT}"
    ARTIFACT_URL="${REPO_BASE_URL}/releases/download/v${VERSION}/${ARTIFACT_NAME}"
    info "Downloading edamame_cli ${VERSION} (${SUFFIX})..."
    TMP_BIN=$(mktemp)
    if ! download_file "$ARTIFACT_URL" "$TMP_BIN"; then
        rm -f "$TMP_BIN"
        # No fallback to an older release: that installed a CLI missing the RPC
        # methods current daemons serve, behind a warning.
        error "Failed to download edamame_cli ${VERSION} from ${ARTIFACT_URL}"
    fi

    verify_release_download "$VERSION" "$ARTIFACT_NAME" "$TMP_BIN"
    if [ "$LINUX_LIBC_FLAVOR" = "musl" ]; then
        musl_program_can_start "$TMP_BIN"
    fi

    if [ "$PLATFORM" != "windows" ]; then
        chmod +x "$TMP_BIN"
    fi

    if [ -n "$SUDO" ]; then
        $SUDO mkdir -p "$INSTALL_DIR"
        $SUDO install -m 755 "$TMP_BIN" "$TARGET_PATH"
    else
        mkdir -p "$INSTALL_DIR"
        if command -v install >/dev/null 2>&1; then
            install -m 755 "$TMP_BIN" "$TARGET_PATH"
        else
            cp "$TMP_BIN" "$TARGET_PATH"
            chmod 755 "$TARGET_PATH" 2>/dev/null || true
        fi
    fi
    rm -f "$TMP_BIN"
    info "Installed at $TARGET_PATH"
fi

# ── Verify ───────────────────────────────────────────────────────

# The program this run installed. Another copy that comes first on PATH is
# named below and never started: this run did not check it, and it may run
# as root.
PATH_BIN=$(command -v edamame_cli 2>/dev/null || command -v edamame-cli 2>/dev/null || true)
if [ "$pkg_installed" != "true" ]; then
    BIN_PATH="$TARGET_PATH"
elif [ "$PLATFORM" = "linux" ] && [ -x "$PACKAGED_BIN" ]; then
    BIN_PATH="$PACKAGED_BIN"
else
    BIN_PATH="$PATH_BIN"
fi

if [ -z "$BIN_PATH" ] || [ ! -e "$BIN_PATH" ]; then
    error "edamame_cli not found after installation."
fi

# The APT and APK packages install /usr/bin/edamame_cli. A binary an earlier
# run installed elsewhere (the binary install goes to /usr/local/bin) stays
# when the package is installed, and a plain `edamame_cli` reaches it when
# its directory comes first on PATH.
if [ "$PLATFORM" = "linux" ] && [ "$pkg_installed" = "true" ] && [ -n "$PATH_BIN" ] && ! [ "$PATH_BIN" -ef "$BIN_PATH" ]; then
    warn "Another edamame_cli comes first on PATH: $PATH_BIN. The package installed $BIN_PATH: remove the other copy, or put $(dirname "$BIN_PATH") first on PATH."
fi

info "edamame_cli installed: $BIN_PATH"
if ! "$BIN_PATH" --version; then
    warn "$BIN_PATH is installed and does not start on this computer: the lines above say why."
fi
}

{ edamame_install_main "$@"; }
