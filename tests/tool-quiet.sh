#!/bin/sh
# tool-quiet.sh - once the tool has exited, a descendant holding its pipes open
# and silent must not fail the command or draw a signal to a reaped pid.  The
# wait for the child itself stays: ostree writes config after its last line.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-toolquiet.XXXXXX)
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

strip_comments "$ROOT/src/ostree.c" > "$T/ostree.c"
carve_function '^static int capture_child\(' "$T/ostree.c" > "$T/child.inc" ||
	bug "capture_child() not found"
case "$(cat "$T/child.inc")" in
*'capture_child'*) : ;;
*) bug "could not carve capture_child()" ;;
esac
grep -q '^}$' "$T/child.inc" || bug "the carve stopped before the closing brace"

check_quiet() {
	bound=$(sed -nE 's/.*\+\+grace > ([0-9]+).*/\1/p' "$1" | head -1)
	[ -n "$bound" ] && [ "$bound" -le 20 ] || return 1
	grep -qE '\+\+grace > [0-9]+\) break' "$1" || return 1
	# The child has been reaped: signalling its pid can hit a recycled one.
	grep -q 'kill(' "$1" && return 1
	# Quiet pipes are not finished, but the child's exit is.
	grep -q 'waitpid(pid, &status, WNOHANG)' "$1" || return 1
	grep -q 'waitpid(pid, &status, 0)' "$1" || return 1
	return 0
}
check_quiet "$T/child.inc" ||
	bug "a quiet descendant fails a finished tool or gets its pid signalled"

sed 's/++grace > 10/++grace > 600/' "$T/child.inc" > "$T/long.inc"
cmp -s "$T/child.inc" "$T/long.inc" && bug "the long-grace plant was not applied"
prove "a two-minute wait after the child exited" check_quiet "$T/long.inc"

awk '/\+\+grace > 10/ { print "(void)kill(pid, SIGKILL);" } { print }' \
	"$T/child.inc" > "$T/kill.inc"
cmp -s "$T/child.inc" "$T/kill.inc" && bug "the signal plant was not applied"
prove "a signal sent to a reaped pid" check_quiet "$T/kill.inc"

echo "PASS: a finished tool returns with the child's status after a short drain"
echo "      even when a descendant keeps its pipes open; the child is still"
echo "      waited for, and no reaped pid is signalled"
