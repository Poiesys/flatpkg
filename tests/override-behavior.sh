#!/bin/sh
# override-behavior.sh - persistent overrides through the CLI: flags merge
# across invocations, a later value for the same key replaces the earlier one,
# bus policies accumulate by name, reset removes only the named file, and the
# system-scope write round-trips through the daemon's store.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/scratchd.sh"

T=$(mktemp -d /tmp/.fpkg-override.XXXXXX)
tmp=$T
trap 'scratchd_stop; rm -rf "$tmp"' EXIT INT TERM

scratchd_start
FLATPKG_STORE=$SD_STORE
export FLATPKG_STORE
HOME=$T/home
XDG_RUNTIME_DIR=$T/run
PATH=/usr/bin:/bin:/usr/local/bin
TERM=dumb
NO_COLOR=1
export HOME XDG_RUNTIME_DIR PATH TERM NO_COLOR
unset FORCE_COLOR
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"

fail=0
note() {
	echo "FAIL: $*"
	fail=1
}
run() {
	"$SD_BIN" "$@" </dev/null
}

ufile=$HOME/.local/share/flatpak/overrides/org.example.Demo

run override --user org.example.Demo --socket=wayland \
	--nosocket=ssh-auth >/dev/null 2>&1 ||
	note "writing the first user override failed"
run override --user org.example.Demo --device=dri --nodevice=kvm \
	>/dev/null 2>&1 ||
	note "writing a second user override failed"
[ -f "$ufile" ] || note "the user override file was not created"
run override --user --show org.example.Demo >"$T/show" 2>/dev/null ||
	note "--show failed on an existing override"
grep -qxF 'sockets=wayland;!ssh-auth;' "$T/show" ||
	note "the socket flags did not survive the second write"
grep -qxF 'devices=dri;!kvm;' "$T/show" ||
	note "the device flags were not merged into the override"

# Environment variables merge by key: setting MODE again replaces the earlier
# value rather than leaving two definitions.
run override --user org.example.Demo --env=MODE=one --env=OTHER=two \
	>/dev/null 2>&1 || note "writing environment overrides failed"
run override --user org.example.Demo --env=MODE=changed \
	>/dev/null 2>&1 || note "updating one environment override failed"
run override --user --show org.example.Demo >"$T/show" 2>/dev/null ||
	note "--show failed after the environment update"
grep -qxF 'MODE=changed' "$T/show" ||
	note "the updated environment value is missing"
grep -qxF 'OTHER=two' "$T/show" ||
	note "the other environment value was lost"
if grep -qxF 'MODE=one' "$T/show"; then
	note "the replaced environment value is still present"
fi

# A filesystem grant is keyed by path, ignoring the :ro/:rw suffix, so the
# later mode replaces the earlier one for the same path.
run override --user org.example.Demo --filesystem=~/docs:ro \
	>/dev/null 2>&1 || note "writing a read-only filesystem grant failed"
run override --user org.example.Demo --filesystem=~/docs:rw \
	>/dev/null 2>&1 || note "replacing it with a read-write grant failed"
run override --user --show org.example.Demo >"$T/show" 2>/dev/null ||
	note "--show failed after the filesystem update"
grep -qxF 'filesystems=~/docs:rw;' "$T/show" ||
	note "the updated filesystem mode is missing"
if grep -q 'docs:ro' "$T/show"; then
	note "the old filesystem mode is still present"
fi

# Bus policies are keyed by bus name, so distinct names accumulate while a
# later policy for the same name replaces it.
run override --user org.example.Demo --talk-name=org.example.First \
	--own-name=org.example.Own \
	--system-talk-name=org.freedesktop.Flatpak.SystemHelper \
	>/dev/null 2>&1 || note "writing bus policy overrides failed"
run override --user org.example.Demo --talk-name=org.example.Second \
	>/dev/null 2>&1 || note "adding a second session bus policy failed"
run override --user --show org.example.Demo >"$T/show" 2>/dev/null ||
	note "--show failed after the bus policy update"
for line in \
	org.example.First=talk \
	org.example.Second=talk \
	org.example.Own=own \
	org.freedesktop.Flatpak.SystemHelper=talk
do
	grep -qxF "$line" "$T/show" ||
		note "missing bus policy '$line'"
done

# The global override has its own file and is not touched by an app reset.
gfile=$HOME/.local/share/flatpak/overrides/global
run override --user --filesystem=host --share=network >/dev/null 2>&1 ||
	note "writing the global override failed"
[ -f "$gfile" ] || note "the global override file was not created"
run override --user --show >"$T/global" 2>/dev/null ||
	note "--show failed for the global override"
grep -qxF 'filesystems=host;' "$T/global" ||
	note "the global filesystem override is missing"
grep -qxF 'shared=network;' "$T/global" ||
	note "the global shared override is missing"

run override --user --reset org.example.Demo >/dev/null 2>&1 ||
	note "reset of the per-app override failed"
[ ! -e "$ufile" ] || note "reset left the per-app override file behind"
[ -f "$gfile" ] || note "resetting one app removed the global override"
run override --user --show org.example.Demo >"$T/empty" 2>/dev/null ||
	note "--show failed after reset"
[ ! -s "$T/empty" ] || note "a reset override still prints content"

# System scope goes through the scratch daemon and writes under its store.
sfile=$SD_STORE/overrides/org.example.System
run override --system org.example.System --filesystem=host \
	--env=APP_MODE=system >/dev/null 2>&1 ||
	note "writing the system override failed"
run override --system org.example.System --socket=wayland \
	>/dev/null 2>&1 ||
	note "merging a second system override failed"
[ -f "$sfile" ] || note "the system override file is missing"
grep -qxF 'sockets=wayland;' "$sfile" ||
	note "the second system override dropped the first section"
grep -qxF 'filesystems=host;' "$sfile" ||
	note "the system override lost its filesystem grant"
grep -qxF 'APP_MODE=system' "$sfile" ||
	note "the system override lost its environment value"
run override --system --show org.example.System >"$T/sysshow" 2>/dev/null ||
	note "--show failed for the system override"
grep -qxF 'sockets=wayland;' "$T/sysshow" ||
	note "--show did not read the system override"
run override --system --reset org.example.System >/dev/null 2>&1 ||
	note "reset of the system override failed"
[ ! -e "$sfile" ] || note "system reset left the override file behind"

# An app id that is a path is refused, not turned into a file outside the
# overrides directory.
if run override --user '../Escaper' --filesystem=host >/dev/null 2>&1; then
	note "an app id with a path component was accepted"
fi
[ ! -e "$HOME/.local/share/flatpak/Escaper" ] ||
	note "the refused app id wrote a file outside the overrides directory"

[ "$fail" -eq 0 ] &&
	echo "PASS: overrides merge across invocations, replace values by key,"
echo "      reset one scope at a time, and write system scope via the daemon"
exit "$fail"
