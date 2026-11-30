#!/bin/sh
# stale-lock.sh - a killed launch leaves a PID lock in the app's private temp
# dir.  Easy Effects then reads it as another live instance, tries to talk to
# a socket nobody owns ("QIODevice::write (QLocalSocket): device not open")
# and exits without a window.  The launcher has to drop locks whose process
# is gone, as a fresh per-launch tmp would.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-stalelock.XXXXXX)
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

strip_comments "$ROOT/src/daemon/sandbox_root.c" > "$T/root.c"
carve_function '^static void clear_dead_app_locks\(' "$T/root.c" \
	> "$T/clear.inc" ||
	bug "clear_dead_app_locks() not found"
carve_function '^static int stage_var\(' "$T/root.c" > "$T/var.inc" ||
	bug "stage_var() not found"
carve_function '^static bool lock_owned_by_caller\(' "$T/root.c" \
	> "$T/owned.inc" ||
	bug "lock_owned_by_caller() not found"

check_clear() {
	grep -q 'unlinkat(dfd, nm, 0)' "$1" || return 1
	grep -q 'kill((pid_t)pid, 0) == -1' "$1" || return 1
	grep -q 'errno == ESRCH' "$1" || return 1
	grep -q 'st_ino == st.st_ino' "$1" || return 1
	return 0
}
check_clear "$T/clear.inc" ||
	bug "a dead process's lock is not dropped through the opened descriptor"
sed 's/kill((pid_t)pid, 0) == -1/0/' "$T/clear.inc" > "$T/clear-plant.inc"
cmp -s "$T/clear.inc" "$T/clear-plant.inc" && bug "the liveness plant was not applied"
prove "a lock whose owner is never checked" check_clear "$T/clear-plant.inc"

# The ownership refusal lives in the predicate so that every st_uid test is a
# return inside the statement it guards (runtime-dir.sh reads them all).
check_owner() {
	grep -q 'S_ISREG(lst->st_mode)' "$1" || return 1
	grep -q 'lst->st_uid != plan->uid' "$1" || return 1
	grep -q 'return false' "$1" || return 1
	return 0
}
check_owner "$T/owned.inc" ||
	bug "a lock the caller does not own is not refused"
sed 's/lst->st_uid != plan->uid/0/' "$T/owned.inc" > "$T/owned-plant.inc"
cmp -s "$T/owned.inc" "$T/owned-plant.inc" && bug "the ownership plant was not applied"
prove "a lock whose owner is never checked" check_owner "$T/owned-plant.inc"

check_call() {
	call=$(grep -n 'clear_dead_app_locks(plan);' "$1" | head -1 | cut -d: -f1)
	mount=$(grep -n 'm_nullfs(sb, from, to, false)' "$1" | head -1 | cut -d: -f1)
	[ -n "$call" ] && [ -n "$mount" ] && [ "$call" -lt "$mount" ] || return 1
	return 0
}
check_call "$T/var.inc" ||
	bug "stale locks are not cleared before the temp dir is mounted"
sed '/clear_dead_app_locks(plan);/d' "$T/var.inc" > "$T/var-plant.inc"
cmp -s "$T/var.inc" "$T/var-plant.inc" && bug "the call plant was not applied"
prove "a launcher that never clears stale locks" check_call "$T/var-plant.inc"

echo "PASS: a lock whose recorded process is gone is dropped before the app's"
echo "      temp dir is mounted, so a killed launch does not strand the next one"
