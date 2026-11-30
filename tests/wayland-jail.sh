#!/bin/sh
# wayland-jail.sh - the child is inside the jail, where the host's runtime
# dir is not visible.  Re-asking sandbox_wayland_usable() there made an app
# with fallback-x11;wayland lose WAYLAND_DISPLAY and keep DISPLAY, so Qt
# loaded xcb and aborted with "could not connect to display".  The decision
# has to be made as root and carried across the fork.  The same session's
# D-Bus address carries ,guid=, which the strict parser must accept without
# opening the door to a second transport.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-waylandjail.XXXXXX)
trap 'rm -rf "$T"' EXIT

bug() {
	echo "FAIL: $1"
	exit 1
}

prove() {
	what=$1
	shift
	if ("$@") >/dev/null 2>&1; then
		bug "the guard passes with $what"
	fi
}

strip_comments "$ROOT/src/daemon/sandbox_exec.c" > "$T/exec.c"
carve_function '^int sandbox_exec\(' "$T/exec.c" > "$T/exec.inc" ||
	bug "sandbox_exec() not found"
carve_function '^static void child_set_socket_env\(' "$T/exec.c" \
	> "$T/sockenv.inc" ||
	bug "child_set_socket_env() not found"
carve_function '^static void child_unset_inherited_env\(' "$T/exec.c" \
	> "$T/unset.inc" ||
	bug "child_unset_inherited_env() not found"

check_cached() {
	grep -q 'sb->wayland_usable = sandbox_wayland_usable(plan);' "$1" ||
		return 1
	cache=$(grep -n 'sb->wayland_usable = sandbox_wayland_usable' "$1" |
		cut -d: -f1)
	fork=$(grep -n 'fork()' "$1" | head -1 | cut -d: -f1)
	[ -n "$cache" ] && [ -n "$fork" ] && [ "$cache" -lt "$fork" ] || return 1
	return 0
}
check_cached "$T/exec.inc" ||
	bug "the Wayland decision is not cached before the fork"
sed 's/sb->wayland_usable = sandbox_wayland_usable(plan);//' \
	"$T/exec.inc" > "$T/exec-plant.inc"
cmp -s "$T/exec.inc" "$T/exec-plant.inc" &&
	bug "the cache plant was not applied"
prove "no cached decision" check_cached "$T/exec-plant.inc"

check_child() {
	grep -q 'sb->wayland_usable' "$1" || return 1
	grep -q 'sandbox_wayland_usable(plan)' "$1" && return 1
	return 0
}
check_child "$T/sockenv.inc" ||
	bug "child_set_socket_env() re-probes the host runtime dir"
check_child "$T/unset.inc" ||
	bug "child_unset_inherited_env() re-probes the host runtime dir"
sed 's/sb->wayland_usable/sandbox_wayland_usable(plan)/g' \
	"$T/sockenv.inc" > "$T/sockenv-plant.inc"
cmp -s "$T/sockenv.inc" "$T/sockenv-plant.inc" &&
	bug "the child plant was not applied"
prove "a child that re-probes" check_child "$T/sockenv-plant.inc"

# The address parser is compiled and run: only the caller's unix:path socket
# may be proxied, but dbus-launch's ,guid= suffix is part of that address.
strip_comments "$ROOT/src/daemon/ops/dbus_proxy.c" > "$T/proxy.c"
carve_function '^static char\* address_unix_path\(' "$T/proxy.c" \
	> "$T/addr.inc" ||
	bug "address_unix_path() not found"
cat > "$T/addrprobe.c" <<'PROBE'
#include <assert.h>
#include <ctype.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
PROBE
cat "$T/addr.inc" >> "$T/addrprobe.c"
cat >> "$T/addrprobe.c" <<'PROBE'
static int check(const char* in, const char* want) {
	char* got = address_unix_path(in);
	int ok = want == NULL ? got == NULL
			      : got != NULL && strcmp(got, want) == 0;

	free(got);
	return ok;
}
int main(void) {
	if (!check("unix:path=/tmp/bus", "/tmp/bus")) return 1;
	if (!check("unix:path=/tmp/bus,guid=abc123", "/tmp/bus")) return 2;
	if (!check("unix:path=/tmp/bus,guid=", NULL)) return 3;
	if (!check("unix:path=/tmp/bus,guid=xyz", NULL)) return 4;
	if (!check("unix:path=/tmp/bus,guid=abc;unixexec:cmd=sh", NULL))
		return 5;
	if (!check("unix:path=/tmp/bus,unixexec:cmd=sh", NULL)) return 6;
	if (!check("unix:path=/tmp/bus;unixexec:cmd=sh", NULL)) return 7;
	if (!check("unix:abstract=bus", NULL)) return 8;
	if (!check("unix:path=/tmp/bus,abc123", NULL)) return 9;
	return 0;
}
PROBE
cc -std=gnu11 -Wall -Wextra -Werror -o "$T/addrprobe" "$T/addrprobe.c" \
	> "$T/addrprobe.log" 2>&1 ||
	bug "the address probe did not build: $(tail -2 "$T/addrprobe.log")"
"$T/addrprobe" || bug "the D-Bus address parser rejects ,guid= or accepts another transport"
sed 's/strncmp(guid, "guid=", 5) != 0/0/' \
	"$T/addrprobe.c" > "$T/addrplant.c"
cmp -s "$T/addrprobe.c" "$T/addrplant.c" && bug "the address plant was not applied"
cc -std=gnu11 -o "$T/addrplant" "$T/addrplant.c" >/dev/null 2>&1 &&
	"$T/addrplant" && bug "the address probe passes without the guid key check"

echo "PASS: the Wayland decision is made before the jail and used by the"
echo "      child, and the D-Bus parser accepts ,guid= but no second transport"
