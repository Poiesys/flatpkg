#!/bin/sh
# info-effective.sh - `info` reports the permissions the app runs with:
# metadata grants, then user and system overrides layered on top.  A reset
# returns the report to the metadata the deploy shipped with.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/scratchd.sh"

command -v ostree >/dev/null 2>&1 ||
	{ echo "SKIP: no ostree to build the remote"; exit 0; }

T=$(mktemp -d /tmp/.fpkg-infoeff.XXXXXX)
tmp=$T
trap 'scratchd_stop; rm -rf "$tmp"' EXIT INT TERM

fail=0
note() {
	echo "FAIL: $*"
	fail=1
}

mkdir -p "$T/app/files" "$T/rt/files"
cat >"$T/app/metadata" <<'EOF'
[Application]
name=org.example.Effective
command=/bin/true
runtime=org.example.Platform/x86_64/stable

[Context]
shared=network;
sockets=wayland;fallback-x11;
devices=dri;
EOF
echo app >"$T/app/files/app.txt"
printf '[Runtime]\nname=org.example.Platform\n' >"$T/rt/metadata"
echo runtime >"$T/rt/files/runtime.txt"

ostree --repo="$T/repo" init --mode=archive >/dev/null
ostree --repo="$T/repo" commit -b runtime/org.example.Platform/x86_64/stable \
	--tree="dir=$T/rt" -s runtime >/dev/null 2>&1
ostree --repo="$T/repo" commit -b app/org.example.Effective/x86_64/stable \
	--tree="dir=$T/app" -s app >/dev/null 2>&1
ostree --repo="$T/repo" summary -u >/dev/null

scratchd_start
FLATPKG_STORE=$SD_STORE
HOME=$T/home
XDG_RUNTIME_DIR=$T/run
PATH=/usr/bin:/bin:/usr/local/bin
TERM=dumb
NO_COLOR=1
export FLATPKG_STORE HOME XDG_RUNTIME_DIR PATH TERM NO_COLOR
unset FORCE_COLOR
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"

run() {
	"$SD_BIN" "$@" </dev/null
}

run remote-add --if-not-exists local "file://$T/repo" >/dev/null 2>&1 ||
	note "remote-add failed"
run remote-modify --no-gpg-verify local >/dev/null 2>&1 ||
	note "disabling GPG verification failed"
run install -y local org.example.Effective >/dev/null 2>&1 ||
	note "install failed"

run info --show-permissions org.example.Effective >"$T/base" 2>/dev/null ||
	note "info --show-permissions failed on the metadata alone"
grep -qxF 'shared=network;' "$T/base" ||
	note "the metadata shared grant is missing from info"
grep -qxF 'sockets=wayland;fallback-x11;' "$T/base" ||
	note "the metadata sockets are missing from info"
grep -qxF 'devices=dri;' "$T/base" ||
	note "the metadata devices are missing from info"

# A later setting for one key replaces that entry; unrelated metadata stays.
run override --user org.example.Effective --nosocket=wayland \
	--device=kvm --env=MODE=user >/dev/null 2>&1 ||
	note "writing the user override failed"
run info --show-permissions org.example.Effective >"$T/user" 2>/dev/null ||
	note "info failed after the user override"
grep -qxF 'sockets=fallback-x11;!wayland;' "$T/user" ||
	note "the user override did not replace wayland and keep fallback-x11"
grep -qxF 'devices=dri;kvm;' "$T/user" ||
	note "the user override did not add kvm to the metadata devices"
grep -qxF 'shared=network;' "$T/user" ||
	note "the user override dropped the metadata shared grant"
grep -qxF 'MODE=user' "$T/user" ||
	note "the user override environment value is missing from info"

# The system override is layered on top of the user override, and `--show`
# remains the override file's own text rather than the merged effective view.
run override --system org.example.Effective --filesystem=host \
	>/dev/null 2>&1 || note "writing the system override failed"
run info --show-permissions org.example.Effective >"$T/merged" 2>/dev/null ||
	note "info failed after the system override"
grep -qxF 'filesystems=host;' "$T/merged" ||
	note "the system override is missing from the effective permissions"
grep -qxF 'sockets=fallback-x11;!wayland;' "$T/merged" ||
	note "the user override was lost when the system override was added"
run override --user --show org.example.Effective >"$T/said" 2>/dev/null ||
	note "override --show failed"
if grep -qxF 'filesystems=host;' "$T/said"; then
	note "--show printed the system override in the user override file"
fi

# Machine fields stay separate from the permission text.
run info --show-ref org.example.Effective >"$T/ref" 2>/dev/null ||
	note "info --show-ref failed"
grep -qxF 'app/org.example.Effective/x86_64/stable' "$T/ref" ||
	note "info --show-ref printed the wrong ref"

run override --user --reset org.example.Effective >/dev/null 2>&1 ||
	note "resetting the user override failed"
run override --system --reset org.example.Effective >/dev/null 2>&1 ||
	note "resetting the system override failed"
run info --show-permissions org.example.Effective >"$T/reset" 2>/dev/null ||
	note "info failed after reset"
grep -qxF 'sockets=wayland;fallback-x11;' "$T/reset" ||
	note "reset did not restore the metadata sockets"
if grep -qxF 'filesystems=host;' "$T/reset"; then
	note "the system override survived reset"
fi
if grep -q 'MODE=user' "$T/reset"; then
	note "the user override survived reset"
fi

[ "$fail" -eq 0 ] &&
	echo "PASS: info reports metadata plus user and system overrides, and"
echo "      reset returns the effective permissions to the deployed metadata"
exit "$fail"
