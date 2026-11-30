#!/bin/sh
# progress-lines.sh - a result replaces the start line instead of following it;
# a failed tool leaves one diagnostic, not a bare "failed" from its bar; and a
# terminal that cannot answer the cursor query falls back to plain lines that
# take turns rather than drawing several bars over each other.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-proglines.XXXXXX)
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

strip_comments "$ROOT/src/cli/tb_progress.c" > "$T/progress.c"
carve_function '^static void finish_progress\(' "$T/progress.c" \
	> "$T/finish.inc" || bug "finish_progress() not found"
carve_function '^static void engage_area\(' "$T/progress.c" \
	> "$T/engage.inc" || bug "engage_area() not found"

check_finish() {
	grep -q 'fp_logf(sn, desc, lv, "%s", full)' "$1" || return 1
	# print_line_locked() clears the live progress line.  An extra newline
	# before the result would keep the start line on the screen.
	grep -q "tb_add(&t, &nl, 1)" "$1" && return 1
	grep -q "fp_set_was_progress_line(false)" "$1" && return 1
	return 0
}
check_finish "$T/finish.inc" ||
	bug "the result line does not replace the progress line it ends"

awk '/fp_logf\(sn, desc, lv, "%s", full\)/ && !done {
	     print "\tfp_set_was_progress_line(false);"; done = 1 }
     { print }' "$T/finish.inc" > "$T/newline.inc"
cmp -s "$T/finish.inc" "$T/newline.inc" && bug "the newline plant was not applied"
prove "a result written below the start line" check_finish "$T/newline.inc"

check_pin() {
	grep -q 'g_no_pin = true' "$1" || return 1
	grep -q 'g_anchor = false' "$1" || return 1
	grep -q '!query_cursor_row(&row)' "$1" || return 1
	return 0
}
check_pin "$T/engage.inc" ||
	bug "a failed cursor query still pins bars at a guessed row"
sed '/g_no_pin = true/d' "$T/engage.inc" > "$T/nofail.inc"
cmp -s "$T/engage.inc" "$T/nofail.inc" && bug "the pin plant was not applied"
prove "a pin that ignores a failed cursor query" check_pin "$T/nofail.inc"
grep -q '!g_no_pin' "$T/progress.c" ||
	bug "anchor_possible() does not remember the failed query"

# A failed pull's bar is taken down; the error line that follows is the one
# diagnostic.  "failed" from fp_bar_finishf() was a second, contentless line.
if grep -q 'fp_bar_finishf(&pb, 0, "failed")' "$ROOT/src/ostree.c"; then
	bug "a failed tool still prints a bare 'failed' line from its bar"
fi
n=$(grep -c 'fp_bar_dismiss(&pb)' "$ROOT/src/ostree.c" || true)
[ "${n:-0}" -ge 4 ] || bug "the tool bars are not dismissed on failure"

# A worker's "Started ..." line cannot be overwritten by its result line in a
# log, so it is not emitted at all: the bar names the running work.
if grep -q 'fpkg_infof("Started ' "$ROOT/src/ostree.c"; then
	bug "a worker still logs a start line that its result cannot replace"
fi
awk 'NR == 499 { print "\tfpkg_infof(\"Started %s\", label);" } { print }' \
	"$ROOT/src/ostree.c" > "$T/started.c"
cmp -s "$ROOT/src/ostree.c" "$T/started.c" &&
	bug "the start-line plant was not applied"
if ! grep -q 'fpkg_infof("Started ' "$T/started.c"; then
	bug "the start-line check passes with the line planted back"
fi

echo "PASS: a result replaces its start line, a failed tool reports once, and"
echo "      a terminal without a cursor answer falls back to shared plain lines"
