#!/bin/sh
# bootstrap.sh - native flatpkg, then the SDK, then the Linux shims.
#
# The SDK is a Linux root filesystem.  scripts/linux-cc.sh mounts it as /usr
# in a temporary chroot and builds the shims without root; this script only
# fetches the SDK first.  `--user` uses a rootless daemon and the user store;
# `--system` installs the native half and uses the root daemon.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SDK=${FLATPAK_SDK:-org.freedesktop.Sdk}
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

if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
	user_socket=$XDG_RUNTIME_DIR/flatpkg/control.sock
else
	user_socket=$HOME/.cache/flatpkg/control.sock
fi

started=
run_dir=
cleanup() {
	if [ -n "$started" ]; then
		kill "$started" 2>/dev/null || true
		wait "$started" 2>/dev/null || true
		started=
	fi
	if [ -n "$run_dir" ]; then
		rm -rf "$run_dir"
		run_dir=
	fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' HUP INT TERM

if [ "$MODE" = user ]; then
	if [ ! -S "$user_socket" ]; then
		# A private runtime dir keeps this from racing a daemon the user
		# already has; the store is still the real user store.
		run_dir=$(mktemp -d "${TMPDIR:-/tmp}/.fpkg-bootstrap.XXXXXX")
		XDG_RUNTIME_DIR=$run_dir
		export XDG_RUNTIME_DIR
		user_socket=$run_dir/flatpkg/control.sock
		LD_LIBRARY_PATH="$ROOT/build${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
			./build/flatpkgd --user > "$ROOT/build/flatpkgd-bootstrap.log" 2>&1 &
		started=$!
		i=0
		while [ ! -S "$user_socket" ] && [ "$i" -lt 200 ]; do
			sleep 0.1
			i=$((i + 1))
		done
		if [ ! -S "$user_socket" ]; then
			cat "$ROOT/build/flatpkgd-bootstrap.log" >&2 || true
			echo "$0: the user daemon did not start" >&2
			exit 1
		fi
	fi
	./build/flatpkg --user remote-add --if-not-exists flathub \
		https://dl.flathub.org/repo/flathub.flatpakrepo
	# The remote carries every historical branch; noninteractive install
	# needs one, and the newest numeric branch is the current SDK.
	sdk_branch=$(ostree remote refs flathub \
		--repo="$HOME/.local/share/flatpak/repo" 2>/dev/null |
		sed -n "s|^flathub:runtime/$SDK/x86_64/||p" |
		sort -V | tail -1)
	[ -n "$sdk_branch" ] || {
		echo "$0: no $SDK branch in the flathub remote" >&2
		exit 1
	}
	./build/flatpkg --user install -y "$SDK//$sdk_branch"
	cleanup
	trap - EXIT HUP INT TERM
else
	$SUDO make install-native
	$SUDO sysrc flatpkgd_enable=YES
	$SUDO service flatpkgd restart
	$SUDO flatpkg remote-add --if-not-exists flathub \
		https://dl.flathub.org/repo/flathub.flatpakrepo
	sdk_branch=$($SUDO ostree remote refs flathub \
		--repo=/var/db/flatpkg/repo 2>/dev/null |
		sed -n "s|^flathub:runtime/$SDK/x86_64/||p" |
		sort -V | tail -1)
	[ -n "$sdk_branch" ] || {
		echo "$0: no $SDK branch in the flathub remote" >&2
		exit 1
	}
	$SUDO flatpkg install -y "$SDK//$sdk_branch"
fi

# The chroot compiler is the reason this can build after a rootless fetch:
# only the SDK tree has to be readable, not a daemon or a root-owned store.
$SUDO sysctl vfs.usermount=1 security.bsd.unprivileged_chroot=1 >/dev/null 2>&1 ||
	true
if [ "$(sysctl -n vfs.usermount 2>/dev/null || echo 0)" != 1 ] ||
	[ "$(sysctl -n security.bsd.unprivileged_chroot 2>/dev/null || echo 0)" != 1 ]; then
	echo "$0: rootless chroot needs vfs.usermount=1 and" >&2
	echo "    security.bsd.unprivileged_chroot=1" >&2
	exit 1
fi

make shims
$SUDO make install
# A running system daemon keeps the old binary in memory until it restarts.
if [ "$MODE" = system ] ||
	$SUDO service flatpkgd status >/dev/null 2>&1; then
	$SUDO service flatpkgd restart
fi
echo "$0: installed flatpkg with SDK-built shims"
