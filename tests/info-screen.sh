#!/bin/sh
# info-screen.sh - the visible screen after closing the info pager has the
# changes table and one confirmation prompt, not pager text or a second
# prompt.  Raw escape captures cannot answer this; use a real terminal.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)

command -v tmux >/dev/null 2>&1 ||
	{ echo "SKIP: no tmux to render a terminal"; exit 0; }
[ -x /usr/local/sbin/flatpkg ] ||
	{ echo "SKIP: no installed flatpkg"; exit 0; }

SOCK=fpginfo
SESSION=fpginfo
tmux -L "$SOCK" kill-session -t "$SESSION" >/dev/null 2>&1 || true
trap 'tmux -L "$SOCK" kill-session -t "$SESSION" >/dev/null 2>&1 || true; ' EXIT

tmux -L "$SOCK" new-session -d -s "$SESSION" -x 120 -y 24 \
	"cd $ROOT && /usr/local/sbin/flatpkg install io.github.kolunmi.Bazaar"
wait_for() {
	needle=$1
	i=0
	while [ "$i" -lt 60 ]; do
		tmux -L "$SOCK" capture-pane -p -t "$SESSION" 2>/dev/null |
			grep -q "$needle" && return 0
		i=$((i + 1))
		sleep 0.5
	done
	echo "FAIL: never saw '$needle'"
	return 1
}
wait_for 'Apply changes?'
tmux -L "$SOCK" send-keys -t "$SESSION" i
# A plan with runtime rows offers a menu before the info page; one app is
# chosen automatically.  Pick the first entry only when the menu is there.
i=0
while [ "$i" -lt 60 ]; do
	pane=$(tmux -L "$SOCK" capture-pane -p -t "$SESSION" 2>/dev/null)
	case "$pane" in
	*Field*) break ;;
	*"which app to see?"*)
		tmux -L "$SOCK" send-keys -t "$SESSION" Enter
		break
		;;
	esac
	i=$((i + 1))
	sleep 0.5
done
wait_for 'Field'
tmux -L "$SOCK" send-keys -t "$SESSION" q
sleep 1

screen=$(tmux -L "$SOCK" capture-pane -p -t "$SESSION")
prompts=$(printf '%s\n' "$screen" | grep -c 'Apply changes?' || true)
if [ "${prompts:-0}" -ne 1 ]; then
	echo "FAIL: $prompts confirmation prompts on screen after the pager closed"
	exit 1
fi
printf '%s\n' "$screen" | grep -q 'Yes/no/info' ||
	{ echo "FAIL: the prompt is not the un-answered confirmation"; exit 1; }
printf '%s\n' "$screen" | grep -q 'Operation  Remote' ||
	{ echo "FAIL: the changes table is no longer on screen"; exit 1; }
if printf '%s\n' "$screen" | grep -q '^Field '; then
	echo "FAIL: pager text is still on the main screen"
	exit 1
fi
tmux -L "$SOCK" send-keys -t "$SESSION" n

echo "PASS: closing the pager leaves the table and one confirmation prompt"
