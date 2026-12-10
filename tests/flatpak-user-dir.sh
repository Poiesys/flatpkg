#!/bin/sh
# flatpak-user-dir.sh - an xdg-data/flatpak grant, including a subpath such
# as Flatseal's xdg-data/flatpak/overrides, makes libflatpak name the host user
# installation.  Without FLATPAK_USER_DIR Flatseal writes overrides into its
# private app data, where flatpkg never reads them.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FLATPKG="$ROOT/build/flatpkg"
APP=com.github.tchx84.Flatseal
[ -x "$FLATPKG" ] || { echo "SKIP: build/flatpkg not built"; exit 0; }
id -Gn | tr ' ' '\n' | grep -qx flatpkg ||
	{ echo "SKIP: not in the flatpkg group; the root worker is the subject"; exit 0; }
[ -S /var/run/flatpkg/control.sock ] ||
	{ echo "SKIP: no control socket; the daemon is not running"; exit 0; }
"$FLATPKG" complete apps 2>/dev/null | grep -qx "$APP" ||
	{ echo "SKIP: $APP is not installed"; exit 0; }

home=$(getent passwd "$(id -u)" | cut -d: -f6)
[ -n "$home" ] || home=$HOME
want="$home/.local/share/flatpak"
probe=".fpkg-userdir.$$"
run_env=$(mktemp -d /tmp/.fpkg-userdir.XXXXXX)
cleanup() {
	rm -f "$want/overrides/$probe" 2>/dev/null || true
	rm -rf "$run_env" 2>/dev/null || true
}
trap cleanup EXIT

export HOME="$run_env"
export XDG_RUNTIME_DIR="$run_env/run"
export PATH="/usr/bin:/bin"
export TERM=dumb
export XDG_CURRENT_DESKTOP= DBUS_SESSION_BUS_ADDRESS= WAYLAND_DISPLAY=
export NO_COLOR= FORCE_COLOR=
mkdir -p "$XDG_RUNTIME_DIR"
got=$(timeout 60 "$FLATPKG" run --command=printenv "$APP" FLATPAK_USER_DIR \
	2>/dev/null | tail -1)
if [ "$got" != "$want" ]; then
	echo "FAIL: $APP saw FLATPAK_USER_DIR='$got', not '$want'"
	exit 1
fi

out=$(timeout 60 "$FLATPKG" run --command=/bin/sh "$APP" \
	-c "touch '$want/overrides/$probe' && echo written" 2>/dev/null || true)
case "$out" in
*written*) : ;;
*)
	echo "FAIL: $APP could not write to its overrides directory"
	exit 1
	;;
esac
[ -f "$want/overrides/$probe" ] || {
	echo "FAIL: the override landed somewhere other than the host user installation"
	exit 1
}
echo "PASS: a flatpak user-installation subpath names and writes the host install"
