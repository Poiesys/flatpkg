#!/bin/sh
# install-lifecycle.sh - a local remote through install, exports, history,
# simulate, and uninstall: the worldfile records apps, the solver keeps a
# runtime while another app needs it, removing the last dependent drops the
# orphan runtime, the exports farm follows the deploys, and history records
# both installs and removes.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/scratchd.sh"

command -v ostree >/dev/null 2>&1 ||
	{ echo "SKIP: no ostree to build the remote"; exit 0; }

T=$(mktemp -d /tmp/.fpkg-lifecycle.XXXXXX)
tmp=$T
trap 'scratchd_stop; rm -rf "$tmp"' EXIT INT TERM

fail=0
note() {
	echo "FAIL: $*"
	fail=1
}

mkdir -p "$T/rt/files" \
	"$T/one/files/bin" \
	"$T/one/export/share/applications" \
	"$T/one/export/share/icons/hicolor/64x64/apps" \
	"$T/one/export/share/metainfo" \
	"$T/two/files/bin" \
	"$T/two/export/share/applications"
printf '[Runtime]\nname=org.example.Platform\n' >"$T/rt/metadata"
echo runtime >"$T/rt/files/runtime.txt"

printf '[Application]\nname=org.example.One\ncommand=/app/bin/one\nruntime=org.example.Platform/x86_64/stable\nversion=1.0\n' \
	>"$T/one/metadata"
cat >"$T/one/files/bin/one" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$T/one/export/share/applications/org.example.One.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=One
TryExec=/app/bin/one
Exec=/app/bin/one %U
EOF
printf 'icon\n' \
	>"$T/one/export/share/icons/hicolor/64x64/apps/org.example.One.png"
printf '<component type="desktop-application"/>\n' \
	>"$T/one/export/share/metainfo/org.example.One.metainfo.xml"

printf '[Application]\nname=org.example.Two\ncommand=/app/bin/two\nruntime=org.example.Platform/x86_64/stable\nversion=2.0\n' \
	>"$T/two/metadata"
cat >"$T/two/files/bin/two" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$T/two/export/share/applications/org.example.Two.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Two
Exec=/app/bin/two
EOF

ostree --repo="$T/repo" init --mode=archive >/dev/null
ostree --repo="$T/repo" commit -b runtime/org.example.Platform/x86_64/stable \
	--tree="dir=$T/rt" -s runtime >/dev/null 2>&1
ostree --repo="$T/repo" commit -b app/org.example.One/x86_64/stable \
	--tree="dir=$T/one" -s one >/dev/null 2>&1
ostree --repo="$T/repo" commit -b app/org.example.Two/x86_64/stable \
	--tree="dir=$T/two" -s two >/dev/null 2>&1
ostree --repo="$T/repo" summary -u >/dev/null

scratchd_start
FLATPKG_STORE=$SD_STORE
HOME=$T/home
XDG_RUNTIME_DIR=$T/run
PATH=/usr/bin:/bin:/usr/local/bin
TERM=dumb
NO_COLOR=1
export FLATPKG_STORE HOME XDG_RUNTIME_DIR PATH TERM NO_COLOR
unset FORCE_COLOR
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"

run() {
	"$SD_BIN" "$@" </dev/null
}
history_has() {
	[ -f "$SD_STORE/history" ] &&
		awk -F '\t' -v action="$1" -v ref="$2" \
			'$2 == action && ($3 == ref || substr($3, length($3) - length(ref) + 1) == ref) { found = 1 } END { exit !found }' \
			"$SD_STORE/history"
}

run remote-add --if-not-exists local "file://$T/repo" >/dev/null 2>&1 ||
	note "remote-add failed"
run remote-modify --no-gpg-verify local >/dev/null 2>&1 ||
	note "disabling GPG verification failed"

run install -y local org.example.One >/dev/null 2>&1 ||
	note "install of the first app failed"
[ -d "$SD_STORE/app/org.example.One/x86_64/stable" ] ||
	note "the app deploy is missing"
[ -d "$SD_STORE/runtime/org.example.Platform/x86_64/stable" ] ||
	note "the runtime dependency was not installed"
run complete world >"$T/world" 2>/dev/null ||
	note "reading the world after install failed"
grep -qxF 'org.example.One' "$T/world" ||
	note "the installed app is not in the world"
if grep -qxF 'org.example.Platform' "$T/world"; then
	note "an automatically pulled runtime became a world entry"
fi
run list >"$T/list" 2>/dev/null || note "list failed after install"
grep -q 'org.example.One' "$T/list" ||
	note "list does not show the installed app"

# Exports are built from the deploy's own export tree: the checked-out tree
# carries the original files, then `exports` rebuilds the farm with a rewritten
# desktop entry (TryExec removed) and readable links for the other files.
[ -f "$SD_STORE/app/org.example.One/x86_64/stable/active/export/share/applications/org.example.One.desktop" ] ||
	note "the deploy has no export tree of its own"
run exports >/dev/null 2>&1 ||
	note "exports rebuild failed"
desk=$SD_STORE/exports/share/applications/org.example.One.desktop
[ -f "$desk" ] ||
	note "the desktop entry was not exported to the farm"
if [ -f "$desk" ]; then
	grep -q '^Exec=/usr/local/bin/flatpak run --branch=stable --arch=x86_64 --command=/app/bin/one --file-forwarding org.example.One @@u %U @@$' \
		"$desk" ||
		note "the exported Exec line was not rewritten with file forwarding"
	if grep -q '^TryExec=' "$desk"; then
		note "TryExec was left in the exported desktop entry"
	fi
fi
[ -r "$SD_STORE/exports/share/icons/hicolor/64x64/apps/org.example.One.png" ] ||
	note "the exported icon is not readable through the farm"
[ -r "$SD_STORE/exports/share/metainfo/org.example.One.metainfo.xml" ] ||
	note "the exported metainfo is not readable through the farm"

# History records the deployment rows, not just a final summary line.
history_has install 'app/org.example.One/x86_64/stable' ||
	note "history has no install record for the app"
history_has install 'runtime/org.example.Platform/x86_64/stable' ||
	note "history has no install record for the runtime"
run history >"$T/hist" 2>&1 || note "history command failed"
grep -q 'install' "$T/hist" &&
	grep -q 'org.example.One' "$T/hist" ||
	note "history command does not show the install"

# A simulated uninstall changes neither the store, the world nor the log.
history_before=$(cat "$SD_STORE/history")
world_before=$(cat "$SD_STORE/clients/flatpkg/world")
run -n uninstall -y org.example.One >"$T/sim" 2>&1 ||
	note "simulated uninstall failed"
[ -d "$SD_STORE/app/org.example.One/x86_64/stable" ] ||
	note "a simulated uninstall removed the deploy"
[ "$(cat "$SD_STORE/history")" = "$history_before" ] ||
	note "a simulated uninstall appended to history"
[ "$(cat "$SD_STORE/clients/flatpkg/world")" = "$world_before" ] ||
	note "a simulated uninstall rewrote the world"

# With a second app on the same runtime, removing the first keeps the runtime.
run install -y local org.example.Two >/dev/null 2>&1 ||
	note "install of the second app failed"
run uninstall -y org.example.One >/dev/null 2>&1 ||
	note "uninstall of the first app failed"
[ ! -e "$SD_STORE/app/org.example.One" ] ||
	note "the first app deploy is still present"
[ -d "$SD_STORE/app/org.example.Two/x86_64/stable" ] ||
	note "uninstalling the first app removed the second"
[ -d "$SD_STORE/runtime/org.example.Platform/x86_64/stable" ] ||
	note "the shared runtime was removed while another app needed it"
run complete world >"$T/world" 2>/dev/null ||
	note "reading the world after partial uninstall failed"
grep -qxF 'org.example.Two' "$T/world" ||
	note "the remaining app fell out of the world"
if grep -qxF 'org.example.One' "$T/world"; then
	note "the removed app is still in the world"
fi
history_has remove 'app/org.example.One/x86_64/stable' ||
	note "history has no remove record for the first app"
[ ! -e "$desk" ] ||
	note "the removed app's desktop entry is still in the exports farm"

# Removing the last dependent takes the orphan runtime with it.
run uninstall -y org.example.Two >/dev/null 2>&1 ||
	note "uninstall of the second app failed"
[ ! -e "$SD_STORE/app/org.example.Two" ] ||
	note "the second app deploy is still present"
[ ! -e "$SD_STORE/runtime/org.example.Platform" ] ||
	note "the orphan runtime was not removed with the last app"
history_has remove 'runtime/org.example.Platform/x86_64/stable' ||
	note "history has no remove record for the orphan runtime"
[ ! -e "$SD_STORE/exports/share/applications/org.example.Two.desktop" ] ||
	note "the second app's desktop entry is still in the exports farm"
run complete apps >"$T/apps" 2>/dev/null ||
	note "complete apps failed after uninstalling everything"
[ ! -s "$T/apps" ] ||
	note "an app is still reported installed after both were removed"

[ "$fail" -eq 0 ] &&
	echo "PASS: install, exports, history, simulate and uninstall follow the"
echo "      world, keep shared runtimes, and drop orphans with the last app"
exit "$fail"
