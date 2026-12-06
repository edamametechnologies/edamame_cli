#!/usr/bin/env bash
# Tests of the places where install.sh uses the package repository block.
#
# The whole installer runs, as a copy whose only differences are the paths of
# the repository files and of os-release (pointed at a scratch root), with
# stand-ins first on PATH for the system (uname, id), the package managers and
# the download tools. No root, no network. install_repo_test.sh covers the
# block itself; the cases here cover what the installer does around it.
#
#   bash tests/installer/install_callsite_test.sh
#   dash tests/installer/install_callsite_test.sh

set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INSTALL_SH="$REPO_ROOT/install.sh"
APK_FIXTURE="$REPO_ROOT/tests/installer/fixtures/edamame-apk-public.rsa.pub"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok   - %s\n' "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'FAIL - %s\n' "$1"; }
assert_eq() {
    if [ "$2" = "$3" ]; then ok "$1"; else not_ok "$1 (expected [$3], got [$2])"; fi
}
assert_absent() {
    if [ -e "$2" ] || [ -L "$2" ]; then not_ok "$1 ($2 exists)"; else ok "$1"; fi
}
sum_of() { sha256sum < "$1" 2>/dev/null | cut -d' ' -f1; }

# The block is for Linux hosts and needs their base64 and sha256sum. On
# another system the suite runs when both are there and says so when they are
# not.
for _tool in base64 sha256sum; do
    if ! command -v "$_tool" >/dev/null 2>&1; then
        if [ "$(uname -s)" = "Linux" ]; then
            printf 'FAIL - this suite needs %s\n' "$_tool"
            exit 1
        fi
        printf 'skip - this host has no %s: the suite runs on Linux\n' "$_tool"
        exit 0
    fi
done

# The installer runs under the shell that runs this file.
if [ -n "${BASH_VERSION:-}" ]; then
    RUN_SH="bash"
elif command -v dash >/dev/null 2>&1; then
    RUN_SH="dash"
else
    RUN_SH="sh"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ROOT="$WORK/root"
KEYRING="$ROOT/usr/share/keyrings/edamame.gpg"
LIST="$ROOT/etc/apt/sources.list.d/edamame.list"
APK_KEY="$ROOT/etc/apk/keys/edamame.rsa.pub"
APK_REPOSITORIES="$ROOT/etc/apk/repositories"
OS_RELEASE="$ROOT/etc/os-release"
INSTALL_DIR="$WORK/install_dir"

# The copy under test: the same script, its fixed paths under the scratch root.
COPY="$WORK/install.sh"
sed -e "s|^EDAMAME_APT_KEYRING=.*|EDAMAME_APT_KEYRING=\"$KEYRING\"|" \
    -e "s|^EDAMAME_APT_LIST=.*|EDAMAME_APT_LIST=\"$LIST\"|" \
    -e "s|^EDAMAME_APK_KEY=.*|EDAMAME_APK_KEY=\"$APK_KEY\"|" \
    -e "s|^EDAMAME_APK_REPOSITORIES=.*|EDAMAME_APK_REPOSITORIES=\"$APK_REPOSITORIES\"|" \
    -e "s|^PACKAGED_BIN=.*|PACKAGED_BIN=\"$WORK/pkg_bin/edamame_cli\"|" \
    -e "s|/etc/os-release|$OS_RELEASE|g" "$INSTALL_SH" > "$COPY"
# How many lines differ between two files of the same length (the output of
# `diff` is not the same in every implementation).
changed_lines() {
    awk 'NR == FNR { a[FNR] = $0; n = FNR; next } a[FNR] != $0 { c++ } END { if (FNR != n) c = -1; print c + 0 }' "$1" "$2"
}
assert_eq "the copy under test differs from install.sh by its seven paths only" "$(changed_lines "$INSTALL_SH" "$COPY")" "7"

# Stand-ins. The package managers log their calls. `apt-get update`
# restricted to one list, the question the installer asks apt about a list
# it wrote, answers with APT_CHECK_RC; every other refresh answers with
# PKG_UPDATE_RC; an install puts a program on PATH unless PKG_INSTALL_FAILS
# is set. apk says the architecture is x86_64, or APK_ARCH. curl serves the
# release binary and nothing else.
MOCK_BIN="$WORK/mock_bin"
PKG_BIN="$WORK/pkg_bin"
CALL_LOG="$WORK/calls"
mkdir -p "$MOCK_BIN" "$PKG_BIN"
export CALL_LOG PKG_BIN
# shellcheck disable=SC2016 # expanded by the stand-in, not here
printf '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) echo Linux ;; esac\n' > "$MOCK_BIN/uname"
printf '#!/bin/sh\necho 0\n' > "$MOCK_BIN/id"
printf '#!/bin/sh\necho amd64\n' > "$MOCK_BIN/dpkg"
printf '#!/bin/sh\nexit 1\n' > "$MOCK_BIN/getconf"
for _tool in apt-get apk; do
    {
        printf '#!/bin/sh\nTOOL=%s\n' "$_tool"
        cat <<'STAND_IN'
if [ "$*" = "--print-arch" ]; then
    printf '%s\n' "${APK_ARCH-x86_64}"
    exit 0
fi
printf '%s %s\n' "$TOOL" "$*" >> "$CALL_LOG"
case "$*" in
    "update -o Dir::Etc::sourcelist="*) exit "${APT_CHECK_RC:-0}" ;;
    update*) exit "${PKG_UPDATE_RC:-0}" ;;
esac
case "$1" in
    install | add)
        if [ -n "${PKG_INSTALL_FAILS:-}" ]; then exit 1; fi
        printf '#!/bin/sh\necho packaged\n' > "$PKG_BIN/edamame_cli"
        chmod +x "$PKG_BIN/edamame_cli"
        ;;
esac
exit 0
STAND_IN
    } > "$MOCK_BIN/$_tool"
done
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf "curl %%s\\n" "$*" >> "$CALL_LOG"\nurl=""\nout=""\nwhile [ $# -gt 0 ]; do\n    case "$1" in\n        -o) out="$2"; shift ;;\n        http*) url="$1" ;;\n    esac\n    shift\ndone\ncase "$url" in\n    */releases/download/*) printf "#!/bin/sh\\necho binary\\n" > "$out"; exit 0 ;;\nesac\nexit 1\n' > "$MOCK_BIN/curl"
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf "wget %%s\\n" "$*" >> "$CALL_LOG"\nexit 1\n' > "$MOCK_BIN/wget"
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf "gpg %%s\\n" "$*" >> "$CALL_LOG"\nexit 1\n' > "$MOCK_BIN/gpg"
chmod +x "$MOCK_BIN"/*
RUN_PATH="$MOCK_BIN:$PKG_BIN:$PATH"

OUT="$WORK/out"
RC=0
reset_case() {
    rm -rf "$ROOT" "$INSTALL_DIR" "$PKG_BIN/edamame_cli"
    mkdir -p "$ROOT/usr/share/keyrings" "$ROOT/etc/apt/sources.list.d" "$ROOT/etc/apt/keyrings" "$ROOT/etc/apk/keys"
    printf 'ID=%s\n' "$1" > "$OS_RELEASE"
    printf 'https://dl-cdn.alpinelinux.org/alpine/v3.20/main\n' > "$APK_REPOSITORIES"
    : > "$CALL_LOG"
    unset PKG_INSTALL_FAILS PKG_UPDATE_RC APT_CHECK_RC APK_ARCH
}
# Run the installer copy with <arguments>.
run_installer() {
    PATH="$RUN_PATH" "$RUN_SH" "$COPY" "$@" > "$OUT" 2>&1
    RC=$?
}
pkg_calls() { grep -E '^(apt-get|apk) ' "$CALL_LOG" | tr '\n' ';'; }
binary_downloads() { grep -c 'releases/download' "$CALL_LOG"; }
warn_count() { grep -c 'WARN' "$OUT"; }
OUR_ENTRY="deb [arch=amd64 signed-by=$KEYRING] https://edamame.s3.eu-west-1.amazonaws.com/repo stable main"
APK_URL="https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main"
# The question the installer asks apt about a list it wrote.
APT_CHECK_CALL="apt-get update -o Dir::Etc::sourcelist=$LIST -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0;"
BINARY_ARGS="--version 9.9.9 --install-dir $INSTALL_DIR"

# The keyring the installer writes, taken from a first run.
reset_case ubuntu
# shellcheck disable=SC2086 # arguments
run_installer $BINARY_ARGS
assert_eq "apt, fresh host: status" "$RC" "0"
assert_eq "apt, fresh host: apt is asked about the new list, the package lists are refreshed, then the package is installed" "$(pkg_calls)" "${APT_CHECK_CALL}apt-get update -qq;apt-get install -y edamame-cli;"
assert_eq "apt, fresh host: the list" "$(cat "$LIST" 2>/dev/null)" "$OUR_ENTRY"
assert_eq "apt, fresh host: no binary is downloaded" "$(binary_downloads)" "0"
assert_eq "apt, fresh host: no warning" "$(warn_count)" "0"
GOOD_SUM="$(sum_of "$KEYRING")"
assert_eq "apt, fresh host: the keyring has the size of the embedded one" "$(wc -c < "$KEYRING" | tr -d ' ')" "1748"
cp "$KEYRING" "$WORK/good.gpg"

# The repair runs first, on every run: with --force-binary nothing else of the
# installer looks at the repository.
reset_case ubuntu
printf '%s\n' "$OUR_ENTRY" > "$LIST"
# shellcheck disable=SC2086
run_installer --force-binary $BINARY_ARGS
assert_eq "apt, our list and no keyring, --force-binary: status" "$RC" "0"
assert_eq "apt, our list and no keyring, --force-binary: the keyring is restored at the start" "$(sum_of "$KEYRING")" "$GOOD_SUM"
assert_eq "apt, our list and no keyring, --force-binary: the package manager is not used" "$(pkg_calls)" ""
assert_eq "apt, our list and no keyring, --force-binary: the binary is installed" "$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "binary"

# A setup that fails: APT is not used, the binary is installed.
reset_case ubuntu
printf 'a keyring this installer did not write\n' > "$KEYRING"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, setup refused: status" "$RC" "0"
assert_eq "apt, setup refused: the package manager is not used" "$(pkg_calls)" ""
assert_eq "apt, setup refused: one warning" "$(warn_count)" "1"
assert_eq "apt, setup refused: the binary is installed" "$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "binary"
assert_absent "apt, setup refused: no list" "$LIST"

# The repository in another file: nothing is written and APT is used.
reset_case ubuntu
printf 'Types: deb\nURIs: https://edamame.s3.eu-west-1.amazonaws.com/repo\nSuites: stable\nComponents: main\nSigned-By: %s\n' "$ROOT/etc/apt/keyrings/edamame.gpg" > "$ROOT/etc/apt/sources.list.d/edamame.sources"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, repository in another file: APT is used" "$RC:$(pkg_calls)" "0:apt-get update -qq;apt-get install -y edamame-cli;"
assert_absent "apt, repository in another file: no second entry" "$LIST"
assert_absent "apt, repository in another file: no keyring written" "$KEYRING"

# The repository in a stanza that is switched off: the administrator's
# choice is kept, one warning names the file, the binary is installed.
reset_case ubuntu
printf 'Types: deb\nURIs: https://edamame.s3.eu-west-1.amazonaws.com/repo\nSuites: stable\nComponents: main\nSigned-By: %s\nEnabled: no\n' "$ROOT/etc/apt/keyrings/edamame.gpg" > "$ROOT/etc/apt/sources.list.d/edamame.sources"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, repository switched off in another file: APT is not used, one warning, the binary" "$RC:$(pkg_calls):$(warn_count):$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0::1:binary"
assert_eq "apt, repository switched off in another file: the warning names the file" "$(grep -c -F "it is configured in $ROOT/etc/apt/sources.list.d/edamame.sources and disabled there" "$OUT")" "1"
assert_absent "apt, repository switched off in another file: no list is added" "$LIST"
assert_absent "apt, repository switched off in another file: no keyring is written" "$KEYRING"

# The package install fails after a correct setup: the binary is installed
# and the repository stays.
reset_case ubuntu
PKG_INSTALL_FAILS=1
export PKG_INSTALL_FAILS
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, package install fails: the binary is installed" "$RC:$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0:binary"
assert_eq "apt, package install fails: the repository stays" "$(cat "$LIST" 2>/dev/null):$(sum_of "$KEYRING")" "$OUR_ENTRY:$GOOD_SUM"

# A variable of the environment does not stop the installer.
reset_case ubuntu
EDAMAME_INSTALL_SH_LIB=1
export EDAMAME_INSTALL_SH_LIB
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
unset EDAMAME_INSTALL_SH_LIB
assert_eq "apt, EDAMAME_INSTALL_SH_LIB=1 in the environment: the installer installs" "$RC:$(pkg_calls)" "0:${APT_CHECK_CALL}apt-get update -qq;apt-get install -y edamame-cli;"

# apt refuses the list this run wrote (the repository is signed by a key this
# copy of the installer does not carry): the list and the keyring of this run
# are taken back, the package manager is not used further, the binary is
# installed.
reset_case ubuntu
APT_CHECK_RC=100
export APT_CHECK_RC
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt refuses the new list: status, one warning" "$RC:$(warn_count)" "0:1"
assert_eq "apt refuses the new list: nothing else is asked of the package manager" "$(pkg_calls)" "$APT_CHECK_CALL"
assert_eq "apt refuses the new list: the binary is installed" "$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "binary"
assert_absent "apt refuses the new list: no list is left" "$LIST"
assert_absent "apt refuses the new list: no keyring is left" "$KEYRING"

# A refresh of the package lists that fails (another source of the host that
# is broken) does not end the installer: the package is tried all the same,
# and the binary is installed when the package fails too.
reset_case ubuntu
PKG_UPDATE_RC=100
export PKG_UPDATE_RC
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, the refresh fails: the installer goes on to the package, one warning" "$RC:$(pkg_calls):$(warn_count)" "0:${APT_CHECK_CALL}apt-get update -qq;apt-get install -y edamame-cli;:1"
assert_eq "apt, the refresh fails: no binary is downloaded" "$(binary_downloads)" "0"
reset_case ubuntu
PKG_UPDATE_RC=100
PKG_INSTALL_FAILS=1
export PKG_UPDATE_RC PKG_INSTALL_FAILS
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apt, the refresh and the package fail: the binary is installed" "$RC:$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0:binary"
assert_eq "apt, the refresh and the package fail: the repository apt accepted stays" "$(cat "$LIST" 2>/dev/null):$(sum_of "$KEYRING")" "$OUR_ENTRY:$GOOD_SUM"

# Alpine.
reset_case alpine
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apk, fresh host: status" "$RC" "0"
assert_eq "apk, fresh host: the index is refreshed, then the package is installed" "$(pkg_calls)" "apk update;apk add --no-cache --upgrade edamame-cli;"
assert_eq "apk, fresh host: the entry is the last line" "$(tail -n 1 "$APK_REPOSITORIES")" "$APK_URL"
if cmp -s "$APK_KEY" "$APK_FIXTURE"; then ok "apk, fresh host: the key is the fixture key"; else not_ok "apk, fresh host: the key is the fixture key"; fi
reset_case alpine
printf '%s\n' "$APK_URL" >> "$APK_REPOSITORIES"
# shellcheck disable=SC2086
run_installer --force-binary $BINARY_ARGS
if cmp -s "$APK_KEY" "$APK_FIXTURE"; then
    ok "apk, our entry and no key, --force-binary: the key is restored at the start"
else
    not_ok "apk, our entry and no key, --force-binary: the key is restored at the start"
fi
assert_eq "apk, our entry and no key, --force-binary: the package manager is not used" "$(pkg_calls)" ""
reset_case alpine
printf 'a key file this installer did not write\n' > "$APK_KEY"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apk, setup refused: the package manager is not used, one warning, the binary" "$RC:$(pkg_calls):$(warn_count):$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0::1:binary"
# An architecture the repository has no packages for: nothing is added, the
# binary is installed.
reset_case alpine
cp "$APK_REPOSITORIES" "$WORK/repositories_before"
APK_ARCH="armv7"
export APK_ARCH
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apk, armv7: apk is not used, one warning, the binary" "$RC:$(pkg_calls):$(warn_count):$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0::1:binary"
if cmp -s "$APK_REPOSITORIES" "$WORK/repositories_before"; then ok "apk, armv7: the repositories file is as it was"; else not_ok "apk, armv7: the repositories file is as it was"; fi
assert_absent "apk, armv7: no key is written" "$APK_KEY"
# An index that cannot be refreshed does not end the installer.
reset_case alpine
PKG_UPDATE_RC=2
export PKG_UPDATE_RC
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apk, the refresh fails: the installer goes on to the package, one warning" "$RC:$(pkg_calls):$(warn_count)" "0:apk update;apk add --no-cache --upgrade edamame-cli;:1"
reset_case alpine
PKG_UPDATE_RC=2
PKG_INSTALL_FAILS=1
export PKG_UPDATE_RC PKG_INSTALL_FAILS
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "apk, the refresh and the package fail: the binary is installed" "$RC:$("$INSTALL_DIR/edamame_cli" 2>/dev/null)" "0:binary"

# A binary an earlier run installed outside the package. The package's program
# is $PKG_BIN/edamame_cli here (/usr/bin/edamame_cli on a host). The other
# binary stays when the package is installed; the installer says so when its
# directory comes first on PATH, and only then.
earlier_binary() {
    mkdir -p "$INSTALL_DIR"
    printf '#!/bin/sh\necho earlier\n' > "$INSTALL_DIR/edamame_cli"
    chmod +x "$INSTALL_DIR/edamame_cli"
}
EARLIER_WARNING="Another edamame_cli comes first on PATH: $INSTALL_DIR/edamame_cli. The package installed $PKG_BIN/edamame_cli: remove the other copy, or put $PKG_BIN first on PATH."
RUN_PATH_WAS="$RUN_PATH"
for _id in ubuntu alpine; do
    reset_case "$_id"
    earlier_binary
    RUN_PATH="$MOCK_BIN:$INSTALL_DIR:$PKG_BIN:$PATH"
    # shellcheck disable=SC2086
    run_installer $BINARY_ARGS
    assert_eq "$_id, an earlier binary first on PATH, the package is installed: status, one warning that names it" \
        "$RC:$(warn_count):$(grep 'WARN' "$OUT" | sed 's/^.*WARN[^ ]* //')" "0:1:$EARLIER_WARNING"
    assert_eq "$_id, an earlier binary first on PATH: it stays, beside the package's program, and nothing is downloaded" \
        "$("$INSTALL_DIR/edamame_cli" 2>/dev/null):$("$PKG_BIN/edamame_cli" 2>/dev/null):$(binary_downloads)" "earlier:packaged:0"
    reset_case "$_id"
    earlier_binary
    RUN_PATH="$MOCK_BIN:$PKG_BIN:$INSTALL_DIR:$PATH"
    # shellcheck disable=SC2086
    run_installer $BINARY_ARGS
    assert_eq "$_id, an earlier binary behind the package's program on PATH: no warning" "$RC:$(warn_count)" "0:0"
done
# The package's program under another name is not another copy.
reset_case ubuntu
mkdir -p "$INSTALL_DIR"
ln -s "$PKG_BIN/edamame_cli" "$INSTALL_DIR/edamame_cli"
RUN_PATH="$MOCK_BIN:$INSTALL_DIR:$PKG_BIN:$PATH"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "a link to the package's program first on PATH: no warning" "$RC:$(warn_count)" "0:0"
# A run that installs the binary says nothing about a package an earlier run
# installed: the binary it installed is the one that answers.
reset_case ubuntu
printf '#!/bin/sh\necho packaged\n' > "$PKG_BIN/edamame_cli"
chmod +x "$PKG_BIN/edamame_cli"
RUN_PATH="$MOCK_BIN:$INSTALL_DIR:$PKG_BIN:$PATH"
# shellcheck disable=SC2086
run_installer --force-binary $BINARY_ARGS
assert_eq "the binary installed by this run first on PATH, a package of an earlier run behind it: nothing about another copy" \
    "$RC:$("$INSTALL_DIR/edamame_cli" 2>/dev/null):$(grep -c 'Another edamame_cli' "$OUT")" "0:binary:0"
reset_case ubuntu
earlier_binary
PKG_INSTALL_FAILS=1
export PKG_INSTALL_FAILS
RUN_PATH="$MOCK_BIN:$INSTALL_DIR:$PKG_BIN:$PATH"
# shellcheck disable=SC2086
run_installer $BINARY_ARGS
assert_eq "an earlier binary first on PATH, the package install fails: the binary replaces it, nothing about another copy" \
    "$RC:$("$INSTALL_DIR/edamame_cli" 2>/dev/null):$(grep -c 'Another edamame_cli' "$OUT")" "0:binary:0"
RUN_PATH="$RUN_PATH_WAS"

assert_eq "no case ran gpg" "$(grep -c '^gpg ' "$CALL_LOG")" "0"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
