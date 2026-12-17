#!/bin/sh
# shim-sdk.sh - fetch the FreeDesktop SDK into a temporary --user store and
# run a command (default: `make shims`) with SDK_ROOT pointing at that store.
# The store and its private daemon are removed when the command exits, so
# building the Linux shims never writes the real user or system store.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SDK=${FLATPAK_SDK:-org.freedesktop.Sdk}

case $SDK in
"" | */* | .* | *..*)
	echo "$0: invalid SDK id '$SDK'" >&2
	exit 2
	;;
esac

[ "$(id -u)" -ne 0 ] || {
	echo "$0: run as your user, not root" >&2
	exit 2
}
BIN=$ROOT/build/flatpkg
DAEMON=$ROOT/build/flatpkgd
[ -x "$BIN" ] && [ -x "$DAEMON" ] || {
	echo "$0: build/flatpkg and build/flatpkgd are missing; run 'make native' first" >&2
	exit 1
}
command -v ostree >/dev/null 2>&1 || {
	echo "$0: ostree is required to read the remote's refs" >&2
	exit 1
}

[ "$#" -gt 0 ] || set -- make shims

tmp=$(mktemp -d "${TMPDIR:-/tmp}/.fpkg-shimsdk.XXXXXX")
started=
cleanup() {
	if [ -n "$started" ]; then
		kill "$started" 2>/dev/null || true
		wait "$started" 2>/dev/null || true
		started=
	fi
	rm -rf "$tmp"
}
trap cleanup EXIT
trap 'cleanup; exit 130' HUP INT TERM

store=$tmp/store
run=$tmp/run
mkdir -p "$run"
chmod 700 "$run"
export FLATPKG_STORE=$store
export XDG_RUNTIME_DIR=$run
LD_LIBRARY_PATH="$ROOT/build${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH

"$DAEMON" --user >"$tmp/daemon.log" 2>&1 &
started=$!
sock=$run/flatpkg/control.sock
i=0
while [ ! -S "$sock" ] && [ "$i" -lt 200 ]; do
	sleep 0.1
	i=$((i + 1))
done
if [ ! -S "$sock" ]; then
	cat "$tmp/daemon.log" >&2 || true
	echo "$0: the temporary user daemon did not start" >&2
	exit 1
fi

"$BIN" --user remote-add --if-not-exists flathub \
	https://dl.flathub.org/repo/flathub.flatpakrepo
# The remote carries every historical branch; noninteractive install needs
# one, and the newest numeric branch is the current SDK.
sdk_branch=$(ostree remote refs flathub --repo="$store/repo" 2>/dev/null |
	sed -n "s|^flathub:runtime/$SDK/x86_64/||p" |
	sort -V | tail -1)
[ -n "$sdk_branch" ] || {
	echo "$0: no $SDK branch in the flathub remote" >&2
	exit 1
}
"$BIN" --user install -y "$SDK//$sdk_branch"

sdk_root=$store/runtime/$SDK/x86_64/$sdk_branch/active
[ -d "$sdk_root/files" ] || {
	echo "$0: the temporary SDK was not deployed at $sdk_root" >&2
	exit 1
}
SDK_ROOT=$sdk_root
export SDK_ROOT
"$@"
