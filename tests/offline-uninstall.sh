#!/bin/sh
# offline-uninstall.sh - removal is planned and displayed from the local
# store only.  No ref list may be fetched, and the toggle must always be
# cleared on every path out of the planner.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-offline.XXXXXX)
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

strip_comments "$ROOT/src/ostree_plan.c" > "$T/plan.c"
carve_function '^int ostree_plan_remove\(' "$T/plan.c" > "$T/remove.inc" ||
	bug "ostree_plan_remove() not found"
carve_function '^remote_refs_t\* remote_refs_cached\(' "$T/plan.c" \
	> "$T/cache.inc" || bug "remote_refs_cached() not found"
grep -q '^}$' "$T/remove.inc" || bug "the remove carve stopped early"
grep -q '^}$' "$T/cache.inc" || bug "the cache carve stopped early"

check_remove() {
	on=$(grep -n 'ostree_set_offline_refs(true)' "$1" | head -1 |
		cut -d: -f1)
	off=$(grep -c 'ostree_set_offline_refs(false)' "$1" || true)
	[ -n "$on" ] || return 1
	[ "${off:-0}" -ge 2 ] || return 1
	return 0
}
check_remove "$T/remove.inc" ||
	bug "the uninstall planner is not entirely offline"
sed 's/ostree_set_offline_refs(true)//' "$T/remove.inc" \
	> "$T/online.inc"
cmp -s "$T/remove.inc" "$T/online.inc" && bug "the offline plant was not applied"
prove "a planner that may fetch refs" check_remove "$T/online.inc"

check_cache() {
	guard=$(grep -n 'if (g_offline_refs) return NULL;' "$1" | head -1 |
		cut -d: -f1)
	fetch=$(grep -n 'fetch_remote_refs(' "$1" | head -1 | cut -d: -f1)
	[ -n "$guard" ] && [ -n "$fetch" ] || return 1
	[ "$guard" -lt "$fetch" ] || return 1
	return 0
}
check_cache "$T/cache.inc" ||
	bug "the ref-list cache fetches even in offline mode"
sed '/if (g_offline_refs) return NULL;/d' "$T/cache.inc" \
	> "$T/fetch.inc"
cmp -s "$T/cache.inc" "$T/fetch.inc" && bug "the fetch plant was not applied"
prove "a cache that fetches while offline" check_cache "$T/fetch.inc"

echo "PASS: uninstall plans and draws its table offline; an uncached remote"
echo "      ref list is treated as unknown rather than fetched"
