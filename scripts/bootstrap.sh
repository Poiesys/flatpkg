#!/bin/sh
# bootstrap.sh - native flatpkg, the Linux shims, and the install.
#
# The SDK is a Linux root filesystem.  scripts/shim-sdk.sh fetches it into a
# temporary --user store, scripts/linux-cc.sh mounts it as /usr in a temporary
# chroot to build the shims, and the SDK store is discarded afterwards: the
# real installation's store and worldfile are never touched by the build.
# `--user` is the default; `--system` also enables and restarts the root daemon.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-user}
case $MODE in
user | --user) MODE=user ;;
system | --system) MODE=system ;;
*)
	echo "usage: $0 [user|system]" >&2
	exit 2
	;;
esac

[ "$(id -u)" -ne 0 ] || {
	echo "$0: run as your user; it escalates only for the install" >&2
	exit 2
}
if command -v sudo >/dev/null 2>&1; then
	SUDO=sudo
elif command -v mdo >/dev/null 2>&1; then
	SUDO=mdo
else
	echo "$0: need sudo or mdo for the install" >&2
	exit 2
fi
cd "$ROOT"
make native

# The chroot compiler mounts the temporary SDK tree with nullfs as the user.
# Load the module first: an unprivileged mount cannot autoload it.
$SUDO kldload nullfs >/dev/null 2>&1 || true
if ! kldstat | grep -q 'nullfs.ko'; then
	echo "$0: nullfs.ko is not loaded and the chroot compiler needs it" >&2
	exit 1
fi

# The chroot compiler only needs the temporary SDK tree to be readable.
$SUDO sysctl vfs.usermount=1 security.bsd.unprivileged_chroot=1 >/dev/null 2>&1 ||
	true
if [ "$(sysctl -n vfs.usermount 2>/dev/null || echo 0)" != 1 ] ||
	[ "$(sysctl -n security.bsd.unprivileged_chroot 2>/dev/null || echo 0)" != 1 ]; then
	echo "$0: rootless chroot needs vfs.usermount=1 and" >&2
	echo "    security.bsd.unprivileged_chroot=1" >&2
	exit 1
fi

sh scripts/shim-sdk.sh
$SUDO make install
if [ "$MODE" = system ]; then
	$SUDO sysrc flatpkgd_enable=YES
fi
# A running system daemon keeps the old binary in memory until it restarts.
if [ "$MODE" = system ] ||
	$SUDO service flatpkgd status >/dev/null 2>&1; then
	$SUDO service flatpkgd restart
fi
echo "$0: installed flatpkg with SDK-built shims"
