#!/bin/sh
# install-kind-resolve.sh - a ref that does not spell its kind is looked up in
# the remote's ref list, which is what upstream flatpak does: the runtime id
# `org.freedesktop.Sdk` is a runtime, and `flatpak install` must offer it.  A
# branch alone does not make the kind known, a kind the ref spells wins over
# the flags, and `--app`/`--runtime` restrict the match to one kind.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/tests/scratchd.sh"

command -v ostree >/dev/null 2>&1 ||
	{ echo "SKIP: no ostree to build the remote"; exit 0; }

T=$(mktemp -d /tmp/.fpkg-instkind.XXXXXX)
tmp=$T
trap 'scratchd_stop; rm -rf "$tmp"' EXIT INT TERM

fail=0
note() {
	echo "FAIL: $*"
	fail=1
}

mkdir -p "$T/app/files" "$T/rt/files" "$T/sdk/files" "$T/int/files"
printf '[Application]\nname=org.example.App\ncommand=/bin/true\n' \
	>"$T/app/metadata"
echo app >"$T/app/files/app.txt"
printf '[Runtime]\nname=org.example.Platform\n' >"$T/rt/metadata"
echo runtime >"$T/rt/files/runtime.txt"
printf '[Runtime]\nname=org.example.Sdk\n' >"$T/sdk/metadata"
echo sdk >"$T/sdk/files/sdk.txt"
printf '[Runtime]\nname=org.example.Private\n' >"$T/int/metadata"
echo private >"$T/int/files/private.txt"
ostree --repo="$T/repo" init --mode=archive >/dev/null
ostree --repo="$T/repo" commit -b app/org.example.App/x86_64/stable \
	--tree="dir=$T/app" -s app >/dev/null 2>&1
ostree --repo="$T/repo" commit -b runtime/org.example.Platform/x86_64/stable \
	--tree="dir=$T/rt" -s runtime >/dev/null 2>&1
ostree --repo="$T/repo" commit -b runtime/org.example.Sdk/x86_64/stable \
	--tree="dir=$T/sdk" -s sdk >/dev/null 2>&1
# A kind a summary carries that is not an installable ref.  It sits in the
# same list, so an unfiltered lookup answers with it.
ostree --repo="$T/repo" commit -b internal/org.example.Private/x86_64/stable \
	--tree="dir=$T/int" -s internal >/dev/null 2>&1
ostree --repo="$T/repo" summary -u >/dev/null

scratchd_start
FLATPKG_STORE=$SD_STORE
export FLATPKG_STORE

run() {
	"$SD_BIN" "$@" </dev/null
}

run remote-add --if-not-exists local "file://$T/repo" >/dev/null 2>&1 ||
	note "remote-add of a local repository failed"

# A complete id that names no kind: the remote's list decides.
out=$(run remote-info local org.example.Platform --show-ref 2>&1) ||
	note "remote-info could not resolve a kind-less runtime id: $out"
[ "$out" = "runtime/org.example.Platform/x86_64/stable" ] ||
	note "a kind-less runtime id resolved to '$out'"
out=$(run remote-info local org.example.App --show-ref 2>&1) ||
	note "remote-info could not resolve a kind-less app id: $out"
[ "$out" = "app/org.example.App/x86_64/stable" ] ||
	note "a kind-less app id resolved to '$out'"

# The flags restrict the match; neither is the default.
if run remote-info --app local org.example.Platform --show-ref >/dev/null 2>&1
then
	note "--app matched a runtime"
fi
if run remote-info --runtime local org.example.App --show-ref >/dev/null 2>&1
then
	note "--runtime matched an application"
fi
# A kind the ref spells is the answer even without a flag.
if run remote-info local runtime/org.example.App --show-ref >/dev/null 2>&1
then
	note "a runtime/ prefix matched the application of the same id"
fi
# A summary kind that is neither app nor runtime is not a ref to install.
if run remote-info local org.example.Private --show-ref >/dev/null 2>&1
then
	note "a non-installable summary kind was offered as a ref"
fi

# End to end: the install lookup passes the same answer to the planner, which
# records a runtime deploy and not an app one.
run install -y local org.example.Platform >/dev/null 2>&1 ||
	note "install of a kind-less runtime id failed"
[ -d "$SD_STORE/runtime/org.example.Platform/x86_64/stable" ] ||
	note "a kind-less runtime id did not install as a runtime"
[ -e "$SD_STORE/app/org.example.Platform" ] &&
	note "a kind-less runtime id was installed as an application"

# A resolved runtime stays a runtime all the way to `run`: the deploy is found
# under runtime/, and only the missing command (there is no [Application]) is
# left to report.
out=$(run run local:org.example.Platform 2>&1) &&
	note "run of a runtime without --command succeeded"
case "$out" in
*"is a runtime; pass --command"*) : ;;
*) note "run of a runtime did not reach the runtime's --command error: $out" ;;
esac
# A branch that is not deployed must not fall back to the one that is.
out=$(run run local:org.example.Platform//nope 2>&1) &&
	note "run of a missing branch succeeded"
case "$out" in
*"is a runtime"*)
	note "run of a missing branch fell back to a deployed one"
	;;
esac

# A branch does not make the kind known: the same lookup, spelled complete.
run install -y local org.example.Sdk/x86_64/stable >/dev/null 2>&1 ||
	note "install of a complete kind-less runtime ref failed"
[ -d "$SD_STORE/runtime/org.example.Sdk/x86_64/stable" ] ||
	note "a complete kind-less runtime ref did not install as a runtime"
[ -e "$SD_STORE/app/org.example.Sdk" ] &&
	note "a complete kind-less runtime ref was installed as an application"

run install -y local org.example.App >/dev/null 2>&1 ||
	note "install of a kind-less app id failed"
[ -d "$SD_STORE/app/org.example.App/x86_64/stable" ] ||
	note "a kind-less app id did not install as an application"

# Both flags on the command line mean what they say.
if run install -y --app local org.example.Platform >/dev/null 2>&1; then
	note "install --app matched a runtime"
fi
if run install -y --runtime local org.example.App >/dev/null 2>&1; then
	note "install --runtime matched an application"
fi
# A complete ref no remote publishes is not silently taken as an app.
out=$(run install -n local org.example.Nope/x86_64/stable 2>&1) &&
	note "install accepted a ref no remote publishes"
case "$out" in
*"nothing matches"*) : ;;
*) note "a missing kind-less ref failed without the lookup's reason: $out" ;;
esac

if [ "$fail" -eq 0 ]; then
	echo "PASS: a kind-less ref is looked up as an app or a runtime, a"
	echo "      spelled kind wins over the flags, and a runtime stays one"
fi
exit "$fail"
