#!/bin/sh
# single-result.sh - an install reports each ref once.  Prefetched pulls and
# the checkout in a transaction stay silent; the executor's "installed" line
# is the single result, not "Pulling" + "Pulled" + "installed".
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-oneresult.XXXXXX)
trap 'rm -rf "$T"' EXIT

bug() {
	echo "FAIL: $1"
	exit 1
}

strip_comments "$ROOT/src/ostree.c" > "$T/ostree.c"
strip_comments "$ROOT/src/daemon/apply.c" > "$T/apply.c"
strip_comments "$ROOT/src/daemon/ops/evui.c" > "$T/evui.c"
carve_function '^static void\* pull_thread\(' "$T/ostree.c" \
	> "$T/pull.inc" || bug "pull_thread() not found"
carve_function '^static int tool_ok_bar_q\(' "$T/ostree.c" \
	> "$T/tool.inc" || bug "tool_ok_bar_q() not found"
carve_function '^static void prefetch_installs\(' "$T/apply.c" \
	> "$T/prefetch.inc" || bug "prefetch_installs() not found"
carve_function '^void fp_bar_update\(' "$T/evui.c" > "$T/update.inc" ||
	bug "evui's fp_bar_update() not found"

grep -q '\.quiet = true' "$T/prefetch.inc" ||
	bug "prefetched refs still report their own pull result"
grep -q 'fp_bar_update(&pb, 0)' "$T/pull.inc" ||
	bug "the pull bar was removed instead of just its result line"
grep -q 'if (job->quiet)' "$T/pull.inc" ||
	bug "a quiet pull still logs 'Pulled' after the install result"
grep -q 'fp_bar_dismiss(&pb)' "$T/pull.inc" ||
	bug "the quiet pull bar is never taken down"
grep -q 'fp_bar_update(&pb, 0)' "$T/tool.inc" ||
	bug "the checkout bar was removed"
grep -q 'b == NULL || b->finished' "$T/update.inc" ||
	bug "the daemon replays progress for a finished bar"
carve_function '^void fp_bar_dismiss\(' "$T/evui.c" > "$T/dismiss.inc" ||
	bug "evui's fp_bar_dismiss() not found"
grep -q 'fp_record_progress(b->label, b->total, b->total)' "$T/dismiss.inc" ||
	bug "a dismissed bar never sends its final progress"

# Each structural rule must be able to fail.
sed 's/\.quiet = true/.quiet = false/' "$T/prefetch.inc" \
	> "$T/loud.inc"
cmp -s "$T/prefetch.inc" "$T/loud.inc" && bug "the quiet plant was not applied"
grep -q '\.quiet = true' "$T/loud.inc" &&
	bug "the quiet check passes with the plant applied"
sed 's/if (job->quiet)/if (true)/' "$T/pull.inc" > "$T/pulled.inc"
cmp -s "$T/pull.inc" "$T/pulled.inc" && bug "the Pulled plant was not applied"
grep -q 'if (job->quiet)' "$T/pulled.inc" &&
	bug "the Pulled check passes with the plant applied"

# Two branches of one extension are two installs; name the branch in the
# result so the lines are not indistinguishable duplicates.
n=$(grep -c 'installed extension %s%s%s' "$ROOT/src/daemon/apply.c" || true)
[ "${n:-0}" -ge 2 ] ||
	bug "installed-extension results do not name their branch"

echo "PASS: an install reports each ref once - the checkout result replaces"
echo "      the pull result, and silent bars emit no progress events"
