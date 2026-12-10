#!/bin/sh
# host-filesystem.sh - `filesystems=host` includes the caller's home.  The
# private home mount used to sit on top of the host's /home, so a file the
# user could see on the host was missing inside the sandbox.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FLATPKG="$ROOT/build/flatpkg"
[ -x "$FLATPKG" ] || { echo "SKIP: build/flatpkg not built"; exit 0; }
id -Gn | tr ' ' '\n' | grep -qx flatpkg ||
	{ echo "SKIP: not in the flatpkg group; the root worker is the subject"; exit 0; }
[ -S /var/run/flatpkg/control.sock ] ||
	{ echo "SKIP: no control socket; the daemon is not running"; exit 0; }

app=$("$FLATPKG" complete apps 2>/dev/null | head -1)
[ -n "$app" ] || { echo "SKIP: no app is installed to borrow a runtime"; exit 0; }

home=$(getent passwd "$(id -u)" | cut -d: -f6)
[ -n "$home" ] || home=$HOME
probe_dir=$(mktemp -d "$home/.fpkg-hostfs.XXXXXX")
cleanup() {
	rm -rf "$probe_dir" 2>/dev/null || true
}
trap cleanup EXIT
probe="$probe_dir/probe"
printf 'visible\n' > "$probe"

export NO_COLOR=1 TERM=dumb
out=$(timeout 90 "$FLATPKG" run --filesystem=host --command=/bin/sh \
	"$app" -c "test -f '$probe' && echo visible" 2>/dev/null || true)
case "$out" in
*visible*)
	echo "PASS: a host-granted sandbox sees the caller's home"
	;;
*)
	echo "FAIL: filesystems=host did not expose '$probe'"
	exit 1
	;;
esac
