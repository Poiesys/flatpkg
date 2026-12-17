#!/bin/sh
# linux-cc.sh - compile a Linux ELF with the FreeDesktop SDK's gcc.
#
# The host has no x86_64 Linux cross compiler.  The SDK is a Linux root
# filesystem, so a temporary chroot is enough: mount its files/ tree as /usr
# and mirror the build's input and output directories at their host paths.
# Chroot is used rootlessly where FreeBSD allows it (vfs.usermount=1 and
# security.bsd.unprivileged_chroot=1); otherwise fall back to `flatpak run`.
# Usage: linux-cc.sh OUTPUT [CFLAGS...] SOURCE...
set -eu

[ "$#" -ge 2 ] || {
	echo "usage: $0 OUTPUT [CFLAGS...] SOURCE..." >&2
	exit 2
}

here=$(pwd -P)
out=$1
shift
case $out in
/*) ;;
*) out=$here/$out ;;
esac

FLATPAK=${FLATPAK:-flatpak}
SDK=${FLATPAK_SDK:-org.freedesktop.Sdk}
LINUX_CC=${LINUX_CC:-gcc}

# Every path given to the compiler has to exist in the chroot on the same
# path.  The caller's directory covers relative arguments; grant it, the
# output's directory and each existing absolute non-option argument's
# directory.  An option that embeds a path is covered by the source's tree.
grants=
add_grant() {
	[ -d "$1" ] || return 0
	dir=$(cd "$1" && pwd -P) || return 0
	[ "$dir" = / ] && {
		echo "$0: refusing to grant / to the SDK" >&2
		exit 2
	}
	case "
$grants
" in
	*"
$dir
"*) return 0 ;;
	esac
	if [ -n "$grants" ]; then
		grants="$grants
$dir"
	else
		grants=$dir
	fi
}

add_grant "$here"
add_grant "$(dirname "$out")"
for arg do
	case $arg in
	/*) ;;
	*) continue ;;
	esac
	[ -e "$arg" ] && add_grant "$(dirname "$arg")"
done

[ -n "$grants" ] || {
	echo "$0: no existing input and no output directory" >&2
	exit 2
}

# A parent grant already exposes everything below it.  Mounting only parents
# also keeps a later /tmp mount from covering a /tmp/build mount.
prune_grants() {
	old_ifs=$IFS
	IFS='
'
	kept=
	for dir in $grants; do
		skip=0
		for other in $grants; do
			[ "$dir" = "$other" ] && continue
			case $dir in
			"$other"/*)
				skip=1
				break
				;;
			esac
		done
		[ "$skip" = 1 ] && continue
		if [ -n "$kept" ]; then
			kept="$kept
$dir"
		else
			kept=$dir
		fi
	done
	IFS=$old_ifs
	grants=$kept
}
prune_grants

find_sdk() {
	if [ -n "${SDK_ROOT:-}" ]; then
		sdk=$(cd "$SDK_ROOT" && pwd -P) || return 1
		[ -d "$sdk/files" ] && sdk=$sdk/files
		[ -x "$sdk/bin/gcc" ] || return 1
		printf '%s\n' "$sdk"
		return 0
	fi
	case $SDK in
	*/* | .* | *..*) return 1 ;;
	esac

	stores=
	add_store() {
		[ -n "$1" ] || return 0
		case "
$stores
" in
		*"
$1
"*) return 0 ;;
		esac
		if [ -n "$stores" ]; then
			stores="$stores
$1"
		else
			stores=$1
		fi
	}
	add_store "${FLATPKG_STORE:-}"
	add_store "${XDG_DATA_HOME:-${HOME:-}/.local/share}/flatpak"
	add_store "/var/db/flatpkg"
	add_store "/var/lib/flatpkg"
	if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
		home=$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6) ||
			home=
		add_store "$home/.local/share/flatpak"
	fi

	old_ifs=$IFS
	IFS='
'
	for store in $stores; do
		last=
		for active in "$store/runtime/$SDK/x86_64"/*/active; do
			[ -d "$active/files" ] || continue
			last=$active
		done
		[ -n "$last" ] || continue
		IFS=$old_ifs
		printf '%s\n' "$last/files"
		return 0
	done
	IFS=$old_ifs
	return 1
}

chroot_root=
chroot_mounts=
cleanup_chroot() {
	trap - EXIT HUP INT TERM
	if [ -n "$chroot_mounts" ]; then
		printf '%s\n' "$chroot_mounts" | sort -r |
		while IFS= read -r target; do
			[ -n "$target" ] || continue
			umount "$target" 2>/dev/null || true
		done
	fi
	# Never delete through a mount that would not come down.
	if [ -n "$chroot_root" ] &&
		! mount | grep -F " on $chroot_root/" >/dev/null 2>&1; then
		rm -rf "$chroot_root"
	fi
	chroot_root=
	chroot_mounts=
}

# Mount SOURCE at TARGET and remember it for cleanup.  Returns non-zero when
# the mount is not permitted, which sends the caller to the flatpak fallback.
chroot_mount() {
	if [ "$#" -ge 3 ]; then
		mount -t nullfs -o "$3" "$1" "$2" || return 1
	else
		mount -t nullfs "$1" "$2" || return 1
	fi
	if [ -n "$chroot_mounts" ]; then
		chroot_mounts="$chroot_mounts
$2"
	else
		chroot_mounts=$2
	fi
}

# Build a minimal root: the SDK at /usr, the flatpak-style root symlinks, and
# every grant at its own host path.  The caller owns the tree; no root needed.
make_chroot() {
	sdk=$1
	base=${SDKCC_TMPDIR:-/var/tmp}
	chroot_root=$(mktemp -d "$base/.fpkg-sdkcc.XXXXXX") || return 1
	trap cleanup_chroot EXIT
	trap 'cleanup_chroot; exit 130' HUP INT TERM
	mkdir -p "$chroot_root/usr" "$chroot_root/tmp" || return 1
	chmod 1777 "$chroot_root/tmp" 2>/dev/null || true

	# An SDK whose files/ tree already has usr/ is mounted whole.  The
	# current SDK has top-level bin/, lib/ and include/, so mount each
	# top-level entry at / and make /usr a directory of symlinks.  That keeps
	# /usr writable: a build under /usr/ports or /usr/home needs a mount
	# point there, and a single read-only mount of /usr cannot hold one.
	sdk_whole=0
	[ -d "$sdk/usr" ] && sdk_whole=1
	if [ "$sdk_whole" = 1 ]; then
		chroot_mount "$sdk" "$chroot_root/usr" ro || return 1
		ln -s usr/bin "$chroot_root/bin" || return 1
		ln -s usr/lib "$chroot_root/lib" || return 1
		ln -s usr/lib64 "$chroot_root/lib64" || return 1
		ln -s usr/sbin "$chroot_root/sbin" || return 1
		ln -s usr/etc "$chroot_root/etc" || return 1
	else
		old_ifs=$IFS
		IFS='
'
		for path in "$sdk"/*; do
			[ -e "$path" ] || continue
			name=${path##*/}
			[ "$name" = usr ] && continue
			if [ -d "$path" ]; then
				mkdir -p "$chroot_root/$name" || return 1
			else
				: > "$chroot_root/$name" || return 1
			fi
			chroot_mount "$path" "$chroot_root/$name" ro || return 1
		done
		IFS=$old_ifs
		# gcc's default prefix is /usr, so point /usr at the top level.
		for path in "$chroot_root"/*; do
			name=${path##*/}
			[ "$name" = usr ] && continue
			ln -s "../$name" "$chroot_root/usr/$name" || return 1
		done
	fi

	old_ifs=$IFS
	IFS='
'
	for dir in $grants; do
		if [ "$dir" = /usr ]; then
			echo "$0: cannot grant /usr over the SDK" >&2
			return 1
		fi
		case $dir in
		/usr/*)
			[ "$sdk_whole" = 1 ] && {
				echo "$0: this SDK layout cannot grant $dir" >&2
				return 1
			}
			rest=${dir#/usr/}
			first=${rest%%/*}
			# /usr/<first> is a symlink to /<first>; create it once and
			# let the grant's mount point land in the writable top level.
			if [ ! -e "$chroot_root/usr/$first" ] &&
			    [ ! -L "$chroot_root/usr/$first" ]; then
				mkdir -p "$chroot_root/$first" || return 1
				ln -s "../$first" "$chroot_root/usr/$first" ||
					return 1
			fi
			;;
		esac
		mkdir -p "$chroot_root$dir" || return 1
		chroot_mount "$dir" "$chroot_root$dir" || return 1
	done
	IFS=$old_ifs
	return 0
}

run_chroot() {
	# The SDK's noisy flatpak environment must not leak in; its loader and
	# tools only exist inside the mount.
	chroot -n "$chroot_root" /bin/sh -c '
		PATH=/usr/bin:/bin
		HOME=/tmp
		TMPDIR=/tmp
		LC_ALL=C
		export PATH HOME TMPDIR LC_ALL
		unset LD_PRELOAD LD_LIBRARY_PATH LD_DEBUG
		cd "$1" || exit 1
		shift
		exec "$@"
	' linux-cc "$here" "$LINUX_CC" -o "$out" "$@"
}

# Prefer the chroot: it needs no daemon and works for a rootless --user SDK.
# Only a setup failure falls back; a compiler failure is the compiler's answer.
if sdk=$(find_sdk); then
	if make_chroot "$sdk"; then
		run_chroot "$@"
		rc=$?
		cleanup_chroot
		exit "$rc"
	fi
	cleanup_chroot
fi

command -v "$FLATPAK" >/dev/null 2>&1 || {
	echo "$0: no deployed $SDK and no flatpak to run it" >&2
	echo "$0: install the SDK (flatpkg --user install $SDK), set SDK_ROOT," >&2
	echo "$0: or run 'sh scripts/shim-sdk.sh' to use a temporary SDK" >&2
	exit 2
}

# Fallback: run inside the flatpak jail.  Build the argv without word
# splitting; the shell cd's to the caller's directory, because the compiler's
# own cwd inside the sandbox is not the build tree.
set -- -o "$out" "$@"
set -- "$here" "$LINUX_CC" "$@"
set -- -c 'd=$1; cc=$2; shift 2; cd "$d" || exit 1; exec "$cc" "$@"' \
    linux-cc "$@"
set -- "$SDK" "$@"
while IFS= read -r dir; do
	set -- "--filesystem=$dir" "$@"
done <<EOF
$grants
EOF
set -- --command=sh "$@"
set -- run "$@"

exec "$FLATPAK" "$@"
