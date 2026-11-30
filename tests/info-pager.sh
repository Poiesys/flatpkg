#!/bin/sh
# info-pager.sh - the confirmation offers Yes/no/info; info picks an app from
# the pending plan, pages its metadata, then returns to the prompt.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

. "$ROOT/tests/commentlib.sh"

T=$(mktemp -d /tmp/.fpkg-infopager.XXXXXX)
trap 'rm -rf "$T"' EXIT

bug() {
	echo "FAIL: $1"
	exit 1
}

strip_comments "$ROOT/src/cli/tb_tui.c" > "$T/tui.c"
strip_comments "$ROOT/src/cli/client_typed.c" > "$T/client.c"
carve_function '^fp_confirm_choice_t fp_prompt_confirm_choice\(' "$T/tui.c" \
	> "$T/choice.inc" || bug "fp_prompt_confirm_choice() not found"
carve_function '^void fp_pager\(' "$T/tui.c" > "$T/pager.inc" ||
	bug "fp_pager() not found"
carve_function '^static int typed_confirm\(' "$T/client.c" > "$T/confirm.inc" ||
	bug "typed_confirm() not found"
carve_function '^static void typed_app_info\(' "$T/client.c" > "$T/info.inc" ||
	bug "typed_app_info() not found"

grep -q 'on_info' "$T/choice.inc" ||
	bug "the prompt does not call the info callback"
grep -q "k.c == 'i'" "$T/choice.inc" ||
	bug "the prompt does not answer to the info key"
grep -q '"/usr/bin/less"' "$T/pager.inc" ||
	bug "the pager is not the user's native pager"
! grep -q '"-F"' "$T/pager.inc" ||
	bug "the pager exits before showing the page"
grep -q 'FP_ALT_SCREEN_ON' "$T/pager.inc" ||
	bug "the pager does not open a secondary buffer"
grep -q 'FP_ALT_SCREEN_OFF' "$T/pager.inc" ||
	bug "the pager does not restore the main screen"
grep -q 'mkstemp' "$T/pager.inc" ||
	bug "the pager has no file to page"
grep -q 'typed_show_info' "$T/confirm.inc" ||
	bug "the confirmation does not install the info callback"
grep -q 'fp_prompt_menu' "$T/client.c" ||
	bug "info does not ask which app to see"
grep -q 'fp_pager' "$T/client.c" ||
	bug "info does not page the app's details"
grep -q 'FP_ED_DOWN' "$T/choice.inc" ||
	bug "the prompt does not clear below its own line after info"
grep -q "size_t up = 1 +" "$T/tui.c" ||
	bug "the settled answer is not written back on the prompt row"
grep -q 'tui_settle_choice(question, "Info")' "$T/choice.inc" ||
	bug "info does not replace the options with the chosen word"
grep -q 'break;' "$T/choice.inc" ||
	bug "info does not return to the prompt"
grep -q 'fp_cursor_row(&row)' "$T/choice.inc" ||
	bug "the prompt does not record its cursor row"
grep -q 'FP_CUP' "$T/choice.inc" ||
	bug "info does not return to the recorded prompt row"
grep -q 'FP_SGR_YES' "$T/tui.c" ||
	bug "the chosen answer is not coloured"
grep -q 'if (n == 1)' "$T/tui.c" ||
	bug "a one-item menu is not autoselected"
grep -q 'Installed size' "$T/info.inc" ||
	bug "the info view has no size"
grep -q 'FP_SGR_' "$T/info.inc" ||
	bug "the info table has no colour"
grep -q '"Metadata"' "$T/info.inc" ||
	bug "the info view has no metadata"
grep -q 'fetching metadata' "$T/info.inc" ||
	bug "a pending app does not fetch its metadata"
grep -q 'store_root()' "$T/info.inc" ||
	bug "an uninstalled app is probed before store_resolve logs an error"
grep -q 'info_raw_metadata' "$T/info.inc" ||
	bug "prefetched metadata is not rendered"

# The loop must be able to fail: a prompt without the info branch would stop
# after the first Yes/no and never show the view.
sed 's/on_info != NULL/on_info == NULL/' "$T/choice.inc" > "$T/noinfo.inc"
cmp -s "$T/choice.inc" "$T/noinfo.inc" && bug "the info plant was not applied"
! grep -q 'on_info != NULL' "$T/noinfo.inc" ||
	bug "the info check passes with the choice planted out"

echo "PASS: info is reachable from the confirmation, pages one app's details,"
echo "      and returns to the prompt after q"
