#!/bin/sh
# typed-progress.sh - parallel progress stages need one bar each.  The client
# used to keep a single bar and dismiss it whenever the stage name changed, so
# simultaneous pulls drew on top of one another.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-typedbar.XXXXXX)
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

src="$ROOT/src/cli/client_typed.c"
strip_comments "$src" > "$T/src.c"
carve_function '^static int typed_render\(' "$T/src.c" > "$T/render.inc" ||
	bug "typed_render() not found"
carve_function '^static fp_bar_t\* typed_bar_for\(' "$T/src.c" > "$T/for.inc" ||
	bug "typed_bar_for() not found"
carve_function '^static void typed_bars_clear\(' "$T/src.c" > "$T/clear.inc" ||
	bug "typed_bars_clear() not found"
for f in render for clear; do
	grep -q '^}$' "$T/$f.inc" || bug "the $f carve stopped before its closing brace"
	tr '\n\t' '  ' < "$T/$f.inc" > "$T/$f.flat"
done

# The renderer asks the table for each stage; it never dismisses a bar just
# because a different stage spoke, and it clears every bar on both exits.
check_render() {
	grep -Eq 'typed_bar_for\([[:space:]]*&bars,' "$1" || return 1
	grep -q 'typed_bar_drop(&bars, b)' "$1" || return 1
	grep -q 'fp_bar_dismiss(&bar)' "$1" && return 1
	grep -q 'have_bar' "$1" && return 1
	n=$(grep -o 'typed_bars_clear(&bars)' "$1" | wc -l | tr -d ' ')
	[ "${n:-0}" -ge 2 ] || return 1
	return 0
}
check_render "$T/render.flat" ||
	bug "the client still draws parallel stages on one bar"

sed -E 's/typed_bar_for\([[:space:]]*&bars,/typed_bar_none(\&bars,/' \
	"$T/render.flat" > "$T/no-for.flat"
cmp -s "$T/render.flat" "$T/no-for.flat" && bug "the bar-table plant was not applied"
prove "a renderer that never asks the table for a bar" check_render "$T/no-for.flat"

sed '/typed_bars_clear(&bars);/d' "$T/render.flat" > "$T/no-clear.flat"
cmp -s "$T/render.flat" "$T/no-clear.flat" && bug "the clear plant was not applied"
prove "a renderer that leaves bars on the screen" check_render "$T/no-clear.flat"

# A stage is a key, not a position: the lookup must compare stage names and
# walk every slot before giving up.
check_lookup() {
	grep -Eq 'strcmp\(bars->slot\[i\]\.stage,[[:space:]]*stage\)' "$1" || return 1
	grep -Eq 'bars->slot\[i\]\.stage[[:space:]]*=[[:space:]]*xstrdup\(stage\)' "$1" || return 1
	n=$(grep -o 'i < TYPED_MAX_BARS' "$1" | wc -l | tr -d ' ')
	[ "${n:-0}" -ge 2 ] || return 1
	return 0
}
check_lookup "$T/for.flat" ||
	bug "the lookup does not key bars by stage"

sed 's/strcmp(bars->slot\[i\].stage, stage) == 0/0/' "$T/for.flat" \
	> "$T/no-key.flat"
cmp -s "$T/for.flat" "$T/no-key.flat" && bug "the stage-key plant was not applied"
prove "a lookup that reuses the first bar for every stage" check_lookup "$T/no-key.flat"

echo "PASS: each progress stage gets its own bar, a finished stage drops only"
echo "      its own bar, and all bars are cleared when the operation ends"
