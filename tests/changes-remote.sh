#!/bin/sh
# changes-remote.sh - every changes-table row names its own remote.  A single
# remote for the whole table is wrong for a multi-app install, and uninstall
# rows have no request to take one from: the deploy's .origin is the source.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-chremote.XXXXXX)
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

# 1. The row carries its own remote, and both free paths release it.
grep -q 'char\* remote;' "$ROOT/include/flatpkg.h" ||
	bug "flatpkg_change_t has no per-row remote"
for file in "$ROOT/src/cli/solver.c" "$ROOT/src/daemon/ops/typed_worker.c"; do
	carve_function '^void changeset_free\(' "$file" > "$T/free1.inc" 2>/dev/null || true
	carve_function '^static void changeset_rows_free\(' "$file" \
		> "$T/free2.inc" 2>/dev/null || true
	if [ "$file" = "$ROOT/src/cli/solver.c" ]; then
		grep -q 'free(cs->items\[i\].remote)' "$T/free1.inc" ||
			bug "changeset_free() leaks the row remote"
	else
		grep -q 'free(cs->items\[k\].remote)' "$T/free2.inc" ||
			bug "changeset_rows_free() leaks the row remote"
	fi
done

# 2. The request's remote is recorded per row, not as one table-wide value.
strip_comments "$ROOT/src/ostree_plan.c" > "$T/plan.c"
carve_function '^static void install_req_add_row\(' "$T/plan.c" \
	> "$T/req.inc" || bug "install_req_add_row() not found"
n=$(grep -c 'changeset_set_row_remote(cs, nref, rowremote)' "$T/req.inc" || true)
[ "${n:-0}" -ge 3 ] ||
	bug "the request's remote is not put on every row it belongs to"
sed 's/changeset_set_row_remote(cs, nref, rowremote)//g' "$T/req.inc" \
	> "$T/noset.inc"
cmp -s "$T/req.inc" "$T/noset.inc" && bug "the per-row remote plant was not applied"
! grep -q 'changeset_set_row_remote' "$T/noset.inc" ||
	bug "the per-row remote check passes with the calls planted out"

# 3. The table falls back to the deploy's .origin when a row has no request.
carve_function '^static void row_origin\(' "$T/plan.c" > "$T/origin.inc" ||
	bug "row_origin() not found"
grep -q '/.origin"' "$T/origin.inc" ||
	bug "row_origin() does not read the deploy's origin"
carve_function '^void changeset_show_full\(' "$T/plan.c" > "$T/show.inc" ||
	bug "changeset_show_full() not found"
grep -q 'c->remote' "$T/show.inc" ||
	bug "the table ignores a row's own remote"
grep -q 'row_origin(c->ref, origin, sizeof(origin))' "$T/show.inc" ||
	bug "the table does not fall back to the deploy's origin"
sed '/row_origin(c->ref, origin, sizeof(origin))/d' "$T/show.inc" \
	> "$T/noorigin.inc"
cmp -s "$T/show.inc" "$T/noorigin.inc" && bug "the origin plant was not applied"
! grep -q 'row_origin(c->ref' "$T/noorigin.inc" ||
	bug "the origin check passes with the fallback planted out"

# A dependency row has no request and no deploy yet: ask the remotes which
# one carries the ref rather than leaving its column empty.
grep -q 'remote_for_ref(remote, c->ref)' "$T/show.inc" ||
	bug "dependency rows never ask which remote carries their ref"
sed 's/remote_for_ref(remote, c->ref)/NULL/' "$T/show.inc" > "$T/nodep.inc"
cmp -s "$T/show.inc" "$T/nodep.inc" && bug "the dependency-remote plant was not applied"
! grep -q 'remote_for_ref(remote, c->ref)' "$T/nodep.inc" ||
	bug "the dependency check passes with the lookup planted out"

echo "PASS: each changes row carries its own remote, install rows take it from"
echo "      the request, and solver-made rows read the deploy's .origin"
