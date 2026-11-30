#!/bin/sh
# parallel-remove.sh - a removal batch runs side by side, each with its own
# bar, and the shared tail of each removal is serialized.  The old "(n/m)
# removing" start lines are gone: the result is the one record.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-parremove.XXXXXX)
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

strip_comments "$ROOT/src/daemon/apply.c" > "$T/apply.c"
strip_comments "$ROOT/src/cli/solver.c" > "$T/solver.c"
strip_comments "$ROOT/src/daemon/ostree_store.c" > "$T/store.c"
strip_comments "$ROOT/src/daemon/ops/store_write.c" > "$T/tree.c"
carve_function '^int changeset_apply\(' "$T/apply.c" > "$T/apply.inc" ||
	bug "changeset_apply() not found"
carve_function '^static int parallel_remove\(' "$T/apply.c" > "$T/par.inc" ||
	bug "parallel_remove() not found"
carve_function '^void flatpkg_txn_op\(' "$T/solver.c" > "$T/txn.inc" ||
	bug "flatpkg_txn_op() not found"
carve_function '^int remove_deploy_ref\(' "$T/store.c" > "$T/remove.inc" ||
	bug "remove_deploy_ref() not found"

check_apply() {
	grep -q 'parallel_remove(refs, skip, n, &txn)' "$1" || return 1
	grep -q 'FP_CHANGE_REMOVE' "$1" || return 1
	grep -q 'remove_deploy_ref(c->ref)' "$1" && return 1
	return 0
}
check_apply "$T/apply.inc" ||
	bug "removals are still done one at a time in the apply loop"
sed 's/parallel_remove(refs, skip, n, \&txn)/sequential_remove(refs, n)/' \
	"$T/apply.inc" > "$T/seq.inc"
cmp -s "$T/apply.inc" "$T/seq.inc" && bug "the parallel plant was not applied"
prove "a sequential removal loop" check_apply "$T/seq.inc"

carve_function '^static void\* remove_worker\(' "$T/apply.c" \
	> "$T/worker.inc" || bug "remove_worker() not found"
check_pool() {
	grep -q 'pthread_create' "$1" || return 1
	grep -q 'pthread_join' "$1" || return 1
	grep -q 'remove_deploy_ref(p->refs\[i\])' "$T/worker.inc" || return 1
	return 0
}
check_pool "$T/par.inc" ||
	bug "the removal pool does not hand refs to worker threads"
sed 's/pthread_create/pthread_no_create/' "$T/par.inc" > "$T/nothreads.inc"
cmp -s "$T/par.inc" "$T/nothreads.inc" && bug "the thread plant was not applied"
prove "a pool that never starts a worker" check_pool "$T/nothreads.inc"

check_tail() {
	n=$(grep -c 'pthread_mutex_lock(&g_remove_tail)' "$1" || true)
	[ "${n:-0}" -ge 2 ] || return 1
	grep -q 'history_append("remove"' "$1" || return 1
	grep -q 'prune_repo()' "$1" || return 1
	return 0
}
check_tail "$T/remove.inc" ||
	bug "the shared removal tail is not serialized"
sed 's/pthread_mutex_lock(&g_remove_tail)/(void)0/' "$T/remove.inc" \
	> "$T/unlocked.inc"
cmp -s "$T/remove.inc" "$T/unlocked.inc" && bug "the tail-lock plant was not applied"
prove "an unlocked removal tail" check_tail "$T/unlocked.inc"

grep -q 'fpkg_infof("(' "$T/txn.inc" &&
	bug "the transaction still logs a start line its result cannot replace"

# Branch rows of one id share a tree; only the first may remove it.
grep -q 'same_remove_target(refs\[k\]' "$T/apply.inc" ||
	bug "branch rows of one id are not deduplicated"
grep -q 'p->skip\[i\]' "$T/worker.inc" ||
	bug "the pool does not honour the duplicate marker"
sed 's/p->skip\[i\]/false/' "$T/worker.inc" > "$T/noskip.inc"
cmp -s "$T/worker.inc" "$T/noskip.inc" && bug "the skip plant was not applied"
grep -q 'p->skip\[i\]' "$T/noskip.inc" &&
	bug "the skip check passes with the marker planted out"

carve_function '^int store_remove_tree\(' "$T/tree.c" > "$T/tree.inc" ||
	bug "store_remove_tree() not found"
n=$(grep -c 'errno == ENOENT' "$T/tree.inc" || true)
[ "${n:-0}" -ge 2 ] ||
	bug "a tree already taken by a sibling branch is treated as an error"

n=$(grep -c 'FTS_NOCHDIR' "$T/tree.inc" || true)
[ "${n:-0}" -ge 2 ] ||
	bug "a parallel fts walk would change the process-wide cwd"
sed 's/FTS_NOCHDIR/0/' "$T/tree.inc" > "$T/nochdir.inc"
cmp -s "$T/tree.inc" "$T/nochdir.inc" && bug "the NOCHDIR plant was not applied"
[ "$(grep -c 'FTS_NOCHDIR' "$T/nochdir.inc" || true)" -eq 0 ] ||
	bug "the NOCHDIR check passes with the flag planted out"

carve_function '^static void uninstall_deploy\(' "$T/store.c" \
	> "$T/uninstall.inc" || bug "uninstall_deploy() not found"
grep -q 'r.branch' "$T/uninstall.inc" ||
	bug "two branches of one extension would share a single bar"
sed 's/r\.branch/NULL/g' "$T/uninstall.inc" > "$T/nobranch.inc"
cmp -s "$T/uninstall.inc" "$T/nobranch.inc" &&
	bug "the branch plant was not applied"
grep -q 'r\.branch' "$T/nobranch.inc" &&
	bug "the branch check passes with the label planted out"

echo "PASS: removals run in a bounded thread pool with one bar each, their"
echo "      shared tail is serialized, and no start line shadows the result"
