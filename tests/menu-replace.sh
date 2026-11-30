#!/bin/sh
# menu-replace.sh - picking from a menu removes the title and the whole item
# block and leaves one "Chose: ..." line in their place.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-menu.XXXXXX)
trap 'rm -rf "$T"' EXIT

bug() {
	echo "FAIL: $1"
	exit 1
}

strip_comments "$ROOT/src/cli/tb_tui.c" > "$T/tui.c"
carve_function '^static int tui_run_menu\(' "$T/tui.c" > "$T/menu.inc" ||
	bug "tui_run_menu() not found"
grep -q '^}$' "$T/menu.inc" || bug "the carve stopped before the closing brace"

check_menu() {
	pick=$(grep -n '^pick:' "$1" | head -1 | cut -d: -f1)
	[ -n "$pick" ] || return 1
	awk -v S="$pick" 'NR > S && NR <= S + 8' "$1" | grep -q 'tui_cuu(n + 1)' || return 1
	awk -v S="$pick" 'NR > S && NR <= S + 8' "$1" | grep -q 'FP_CR_ED_DOWN' || return 1
	awk -v S="$pick" 'NR > S && NR <= S + 8' "$1" | grep -q 'Chose: ' || return 1
	return 0
}
check_menu "$T/menu.inc" ||
	bug "the menu is not replaced by the choice after Enter"
sed 's/tui_cuu(n + 1)/tui_cuu(0)/' "$T/menu.inc" > "$T/noerase.inc"
cmp -s "$T/menu.inc" "$T/noerase.inc" && bug "the erase plant was not applied"
check_menu "$T/noerase.inc" &&
	bug "the menu check passes with the erase planted out"
sed 's/"Chose: "/"Selected: "/' "$T/menu.inc" > "$T/noresult.inc"
cmp -s "$T/menu.inc" "$T/noresult.inc" && bug "the result plant was not applied"
check_menu "$T/noresult.inc" &&
	bug "the menu check passes with the result line planted out"

echo "PASS: a menu choice replaces the title and item block with one result"
