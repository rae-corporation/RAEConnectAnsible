#!/bin/bash
# Failure tests for updater/rae-update, after the "Tests before any field kit" table in the update plan.
# Each scenario builds a pretend kit in a scratch folder: an old install in RAEConnect/ that is running,
# a local release feed (feed.py), and fake-systemctl running fake-dotnet. Nothing outside the scratch
# folder is touched. Needs bash, python3, wget, unzip, flock and setsid; runs as any user.
#   bash tests/updater/run-tests.sh             every scenario
#   bash tests/updater/run-tests.sh rollback    the scenarios whose name contains "rollback"
set -uo pipefail
shopt -s nullglob
HERE=$(cd "$(dirname "$0")" && pwd)
UPDATER=$(cd "$HERE/../.." && pwd)/updater/rae-update
FILTER=${1:-}
for tool in python3 wget unzip flock setsid; do
	command -v "$tool" >/dev/null || {
		echo "missing: $tool" >&2
		exit 2
	}
done
chmod +x "$HERE/fake-systemctl" "$HERE/fake-dotnet"
WORK=$(mktemp -d /tmp/rae-update-tests.XXXXXX)
PASSED=0
FAILED=()
PROBLEMS=()

cleanup() {
	local f
	for f in "$WORK"/*/svc/pid; do kill -TERM -- "-$(cat "$f")" 2>/dev/null; done
	for f in "$WORK"/*/feed.pid; do kill "$(cat "$f")" 2>/dev/null; done
	pkill -f "$WORK" 2>/dev/null
	rm -rf "$WORK"
}
trap cleanup EXIT

# ---- helpers

wait_until() {
	local _
	for _ in $(seq 50); do
		"$@" && return 0
		sleep 0.1
	done
	return 1
}
check() { # check <what should be true> <command...>
	local what=$1
	shift
	"$@" || PROBLEMS+=("$what")
}
not() { ! "$@"; }
gone() { ! kill -0 "$1" 2>/dev/null || [[ $(ps -o stat= -p "$1") == Z* ]]; }
installed() { cat "$ROOT/state/installed" 2>/dev/null; }
version() { cat "$DATA/version.txt" 2>/dev/null; }
version_is() { [ "$(version)" = "$1" ]; }
state_is() { [ "$(cat "$SVC/ActiveState")" = "$1" ]; }
starts() { grep -c '^start' "$SVC/calls"; }
zip_requests() { grep -c '/connect\.zip ' "$K/feed.log"; }
logged() { grep -q "$1" "$K/update.log"; }
names() { (cd "$1" && printf '%s\n' * | sort | tr '\n' ' '); }
run_updater() { bash "$UPDATER" >>"$K/update.log" 2>&1; }

# ---- a pretend kit

# new_kit <name>: the old install running from RAEConnect/, and an empty feed for each channel.
# FEED_DROP_AFTER=<bytes> makes the feed cut every response after that many bytes.
new_kit() {
	K=$WORK/$1
	ROOT=$K/RAEConnect DATA=$K/data SVC=$K/svc FEED=$K/feed
	mkdir -p "$ROOT" "$DATA" "$SVC" "$K/units" "$FEED/production" "$FEED/stage" "$FEED/dev"
	touch "$K/update.log" "$K/feed.log"
	echo "MZ good legacy" >"$ROOT/RAEConnectServer.dll"
	echo inactive >"$SVC/ActiveState"
	echo 0 >"$SVC/NRestarts"
	echo "$DATA" >"$SVC/WorkingDirectory"
	echo "$HERE/fake-dotnet $ROOT/RAEConnectServer.dll" >"$SVC/ExecStart"
	export RAE_TEST_SVC=$SVC RAE_TEST_DATA=$DATA RAE_TEST_DROPIN=$K/units/RAEConnect.service.d/rae-update.conf
	export RAE_UPDATE_ROOT=$ROOT RAE_UPDATE_SYSTEMCTL=$HERE/fake-systemctl RAE_UPDATE_DOTNET=$HERE/fake-dotnet \
		RAE_UPDATE_UNIT_DIR=$K/units RAE_UPDATE_HEALTH_START_SEC=5 RAE_UPDATE_HEALTH_STABLE_SEC=2 \
		RAE_UPDATE_WGET_WAITRETRY=1 RAE_UPDATE_MIN_FREE_MB=1
	"$HERE/fake-systemctl" start RAEConnect
	wait_until version_is legacy
	start_feed
	: >"$SVC/calls"
}

start_feed() {
	rm -f "$K/feed.port"
	python3 "$HERE/feed.py" --root "$FEED" --port-file "$K/feed.port" --log "$K/feed.log" \
		--drop-after "${FEED_DROP_AFTER:-0}" &
	echo $! >"$K/feed.pid"
	wait_until test -s "$K/feed.port"
	local base
	base=http://127.0.0.1:$(cat "$K/feed.port")
	export RAE_UPDATE_FEED_PRODUCTION=$base/production RAE_UPDATE_FEED_STAGE=$base/stage RAE_UPDATE_FEED_DEV=$base/dev
}

stop_feed() {
	kill "$(cat "$K/feed.pid")" 2>/dev/null
	wait "$(cat "$K/feed.pid")" 2>/dev/null
}

end_kit() {
	"$HERE/fake-systemctl" stop RAEConnect
	stop_feed
}

# publish <channel> <kind> <version>: puts a release on the feed and prints its sha256. The zip is shaped
# like the real ones: made on Windows with backslash separators, a language folder, a runtimes tree and
# one large DLL. The checksum file is in certutil's format.
publish() {
	local dir=$FEED/$1 hash
	python3 - "$dir/connect.zip" "MZ $2 $3" <<'PY'
import os, sys, zipfile
path, dll = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(path, "w") as z:
    def add(name, data):
        info = zipfile.ZipInfo(name, date_time=(2026, 5, 13, 18, 32, 0))
        info.create_system = 0  # FAT: unzip then reads the backslashes as separators, with a warning
        info.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(info, data)
    add("RAEConnectServer.dll", dll + "\n")
    add("RAEConnectServer.runtimeconfig.json", '{"runtimeOptions":{"tfm":"net6.0"}}')
    add("de\\Microsoft.CodeAnalysis.resources.dll", os.urandom(3000))
    add("runtimes\\win\\lib\\net6.0\\System.Text.Encoding.CodePages.dll", os.urandom(5000))
    add("Microsoft.CodeAnalysis.dll", os.urandom(400000))
PY
	hash=$(sha256sum "$dir/connect.zip" | cut -d' ' -f1)
	printf 'SHA256 hash of F:\\IIS\\Connect2.0\\connect.zip:\r\n%s\r\nCertUtil: -hashfile command completed successfully.\r\n' \
		"$hash" >"$dir/connect.zip.sha256"
	echo "$hash"
}

# ---- scenarios

t_first_install() {
	new_kit first-install
	local h before
	h=$(publish production good v1)
	run_updater
	check "v1 is installed" [ "$(installed)" = "$h" ]
	check "current points at its release" [ "$(readlink "$ROOT/current")" = "releases/$h" ]
	check "the drop-in runs current" grep -qx "ExecStart=$HERE/fake-dotnet $ROOT/current/RAEConnectServer.dll" "$RAE_TEST_DROPIN"
	check "v1 runs" version_is v1
	check "the service is active" state_is active
	check "backslash paths became folders" test -f "$ROOT/releases/$h/runtimes/win/lib/net6.0/System.Text.Encoding.CodePages.dll"
	check "the old install is left alone" grep -q legacy "$ROOT/RAEConnectServer.dll"
	before=$(starts)
	run_updater
	check "a second run restarts nothing" [ "$(starts)" = "$before" ]
	check "and says it is up to date" logged "up to date"
}

t_feed_down() {
	new_kit feed-down
	publish production good v1 >/dev/null
	stop_feed
	run_updater
	check "nothing is installed" [ -z "$(installed)" ]
	check "nothing is restarted" [ "$(starts)" = 0 ]
	check "the old install still runs" version_is legacy
	check "no drop-in" not test -e "$RAE_TEST_DROPIN"
	check "it says no change" logged "no change"
}

t_html_checksum() {
	new_kit html-checksum
	publish production good v1 >/dev/null
	printf '<html><body>Please sign in to continue.</body></html>\n' >"$FEED/production/connect.zip.sha256"
	run_updater
	check "the zip is never requested" [ "$(zip_requests)" = 0 ]
	check "nothing is installed" [ -z "$(installed)" ]
	check "nothing is restarted" [ "$(starts)" = 0 ]
}

t_link_drops() {
	FEED_DROP_AFTER=30000 new_kit link-drops
	local h
	h=$(publish production good v1)
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		run_updater
		[ -n "$(installed)" ] && break
	done
	check "installed in the end" [ "$(installed)" = "$h" ]
	check "the link dropped more than 10 times" [ "$(grep -c '/connect\.zip bytes=' "$K/feed.log")" -gt 10 ]
	check "only the first request starts at byte 0" [ "$(grep -c '/connect\.zip -$' "$K/feed.log")" = 1 ]
	check "later runs resume" logged "the next run resumes it"
	check "one restart" [ "$(starts)" = 1 ]
}

# Found on the bench kit (2026-11-30): a run that found the feed down pruned the half-done download, and
# the next run started over from byte 0.
t_feed_down_mid_download() {
	new_kit feed-down-mid-download
	local h1 h2 kept
	h1=$(publish production good v1)
	run_updater
	check "v1 is installed first" [ "$(installed)" = "$h1" ]
	stop_feed
	FEED_DROP_AFTER=30000 start_feed
	h2=$(publish production good v2)
	run_updater
	kept=$(stat -c %s "$ROOT/partial/$h2/connect.zip" 2>/dev/null || echo 0)
	check "v2's first run stops partway" [ "$kept" -gt 0 ]
	check "with v1 still installed" [ "$(installed)" = "$h1" ]
	stop_feed
	run_updater
	check "a run with the feed down says no change" logged "no change"
	check "and keeps v2's download" [ "$(stat -c %s "$ROOT/partial/$h2/connect.zip" 2>/dev/null || echo 0)" = "$kept" ]
	start_feed
	run_updater
	check "v2 is installed once the feed is back" [ "$(installed)" = "$h2" ]
	check "its download resumed from byte $kept" logged "downloading from .*, from byte $kept"
	check "only v1's and v2's first requests start at byte 0" [ "$(grep -c '/connect\.zip -$' "$K/feed.log")" = 2 ]
}

t_two_runs() {
	new_kit two-runs
	publish production good v1 >/dev/null
	mkdir -p "$ROOT/state"
	flock "$ROOT/state/lock" sleep 3 &
	local holder=$!
	sleep 0.5
	run_updater
	check "the second run exits at once" logged "another run is still busy"
	check "it fetches nothing" not test -s "$K/feed.log"
	wait "$holder"
}

t_corrupt_download() {
	new_kit corrupt-download
	publish production good v1 >/dev/null
	python3 -c 'import sys; p = sys.argv[1]; b = bytearray(open(p, "rb").read()); b[len(b) // 2] ^= 0xFF; open(p, "wb").write(b)' \
		"$FEED/production/connect.zip"
	run_updater
	check "nothing is installed" [ -z "$(installed)" ]
	check "the download is discarded" [ -z "$(ls -A "$ROOT/partial")" ]
	check "nothing is restarted" [ "$(starts)" = 0 ]
	check "the old install still runs" version_is legacy
	check "it says why" logged "does not match its checksum"
}

t_rollback_crash() {
	new_kit rollback-crash
	local h1 h2 before
	h1=$(publish production good v1)
	run_updater
	h2=$(publish production crash v2)
	run_updater
	check "v1 is still installed" [ "$(installed)" = "$h1" ]
	check "current is back on v1" [ "$(readlink "$ROOT/current")" = "releases/$h1" ]
	check "v1 runs" version_is v1
	check "the service is active" state_is active
	check "v2 is marked bad" grep -qx "$h2" "$ROOT/state/bad"
	before=$(starts)
	run_updater
	check "v2 is not tried again" [ "$(starts)" = "$before" ]
	check "it says why" logged "failed its health check before"
}

t_rollback_late_crash() {
	new_kit rollback-late-crash
	local h1 h2
	h1=$(publish production good v1)
	run_updater
	h2=$(publish production late-crash v2)
	run_updater
	check "v1 is still installed" [ "$(installed)" = "$h1" ]
	check "current is back on v1" [ "$(readlink "$ROOT/current")" = "releases/$h1" ]
	check "v1 runs" version_is v1
	check "v2 is marked bad" grep -qx "$h2" "$ROOT/state/bad"
	check "it says why" logged "the program crashed"
}

t_rollback_silent() {
	new_kit rollback-silent
	local h1 h2
	h1=$(publish production good v1)
	run_updater
	h2=$(publish production silent v2)
	run_updater
	check "v1 is still installed" [ "$(installed)" = "$h1" ]
	check "current is back on v1" [ "$(readlink "$ROOT/current")" = "releases/$h1" ]
	check "v2 is marked bad" grep -qx "$h2" "$ROOT/state/bad"
	check "it says why" logged "wrote no version.txt"
}

t_rollback_to_old_install() {
	new_kit rollback-to-old-install
	local h1
	h1=$(publish production crash v1)
	run_updater
	check "nothing is installed" [ -z "$(installed)" ]
	check "the drop-in is gone" not test -e "$RAE_TEST_DROPIN"
	check "the old install runs again" version_is legacy
	check "the service is active" state_is active
	check "v1 is marked bad" grep -qx "$h1" "$ROOT/state/bad"
}

t_bricked_kit() {
	new_kit bricked-kit
	"$HERE/fake-systemctl" stop RAEConnect
	: >"$ROOT/RAEConnectServer.dll"
	: >"$ROOT/RAEConnectServer.zip"
	: >"$ROOT/RAEConnectServer.zip.sha256"
	rm -f "$DATA/version.txt"
	"$HERE/fake-systemctl" start RAEConnect
	wait_until state_is failed
	local h
	h=$(publish production good v1)
	run_updater
	check "v1 is installed" [ "$(installed)" = "$h" ]
	check "the service is active" state_is active
	check "v1 runs" version_is v1
}

t_old_update_script() {
	new_kit old-update-script
	publish production good v1 >/dev/null
	cat >"$ROOT/update" <<EOF
#!/bin/bash
cd "$ROOT"
(exec -a "wget http://feed.invalid/connect.zip -O RAEConnectServer.zip.new" sleep 300)
echo "the old script went on to its unzip" >"$K/old-script-went-on"
EOF
	/bin/bash "$ROOT/update" &
	local shell=$! worker
	sleep 0.5
	worker=$(pgrep -P "$shell")
	run_updater
	sleep 0.5
	check "its shell is stopped" gone "$shell"
	check "its download is stopped" gone "$worker"
	check "it never reached its unzip" not test -e "$K/old-script-went-on"
	check "v1 is installed" [ -n "$(installed)" ]
	wait "$shell" 2>/dev/null
}

t_self_repair() {
	new_kit self-repair
	local h before
	h=$(publish production good v1)
	run_updater
	: >"$ROOT/releases/$h/RAEConnectServer.runtimeconfig.json"
	before=$(starts)
	run_updater
	check "the emptied file is restored" test -s "$ROOT/releases/$h/RAEConnectServer.runtimeconfig.json"
	check "the program restarts on the repaired files" [ "$(starts)" -gt "$before" ]
	check "v1 is still installed" [ "$(installed)" = "$h" ]
	check "the service is active" state_is active
	check "nothing is downloaded again" [ "$(zip_requests)" = 1 ]
}

t_service_down() {
	new_kit service-down
	publish production good v1 >/dev/null
	run_updater
	"$HERE/fake-systemctl" stop RAEConnect
	run_updater
	check "the service is started again" state_is active
	check "it says so" logged "the service is inactive"
}

t_disk_full() {
	new_kit disk-full
	publish production good v1 >/dev/null
	RAE_UPDATE_MIN_FREE_MB=999999999 run_updater
	check "nothing is downloaded" [ "$(zip_requests)" = 0 ]
	check "nothing is installed" [ -z "$(installed)" ]
	check "nothing is restarted" [ "$(starts)" = 0 ]
	check "it says why" logged "MB free"
}

t_old_zip_reused() {
	new_kit old-zip-reused
	local h
	h=$(publish production good v1)
	cp "$FEED/production/connect.zip" "$ROOT/RAEConnectServer.zip"
	run_updater
	check "v1 is installed" [ "$(installed)" = "$h" ]
	check "the zip is not downloaded" [ "$(zip_requests)" = 0 ]
}

t_channels() {
	new_kit channels
	local hp hs hd
	hp=$(publish production good v1)
	hs=$(publish stage good s1)
	hd=$(publish dev good d1)
	touch "$DATA/stageBranchEnabled.txt"
	run_updater
	check "the stage flag installs stage" [ "$(installed)" = "$hs" ]
	check "s1 runs" version_is s1
	rm "$DATA/stageBranchEnabled.txt"
	run_updater
	check "without it, production" [ "$(installed)" = "$hp" ]
	touch "$DATA/devBranchEnabled.txt" "$DATA/stageBranchEnabled.txt"
	run_updater
	check "dev wins over stage" [ "$(installed)" = "$hd" ]
}

t_cut_during_switch() {
	new_kit cut-during-switch
	local h1 h2 bg pid
	h1=$(publish production good v1)
	run_updater
	h2=$(publish production good v2)
	{ RAE_UPDATE_HEALTH_STABLE_SEC=30 run_updater; } 2>/dev/null &
	bg=$!
	wait_until version_is v2
	pid=$(pgrep -f -x "bash $UPDATER")
	pkill -KILL -P "$pid"
	kill -KILL "$pid"
	wait "$bg" 2>/dev/null
	check "cut mid-check: v2 runs, v1 is still the installed one" [ "$(installed)" = "$h1" ]
	run_updater
	check "the next run finishes the job" [ "$(installed)" = "$h2" ]
	check "v1 is kept as the previous release" [ "$(cat "$ROOT/state/previous")" = "$h1" ]
	check "the service is active" state_is active
}

t_releases_pruned() {
	new_kit releases-pruned
	local h1 h2 h3
	h1=$(publish production good v1)
	run_updater
	h2=$(publish production good v2)
	run_updater
	h3=$(publish production good v3)
	run_updater
	check "v3 is installed" [ "$(installed)" = "$h3" ]
	check "v2 is the previous release" [ "$(cat "$ROOT/state/previous")" = "$h2" ]
	check "only v2 and v3 are kept" [ "$(names "$ROOT/releases")" = "$(printf '%s\n' "$h2" "$h3" | sort | tr '\n' ' ')" ]
	check "and only their zips" [ "$(names "$ROOT/cache")" = "$(printf '%s.zip\n' "$h2" "$h3" | sort | tr '\n' ' ')" ]
	check "v1 is gone" not test -e "$ROOT/releases/$h1"
}

# ---- run

scenario() {
	local name=$1 fn=t_${1//-/_}
	[ -z "$FILTER" ] || [[ $name == *"$FILTER"* ]] || return 0
	PROBLEMS=()
	printf '%-28s ' "$name"
	"$fn"
	end_kit
	if [ "${#PROBLEMS[@]}" -eq 0 ]; then
		echo ok
		PASSED=$((PASSED + 1))
	else
		echo FAILED
		printf '    - %s\n' "${PROBLEMS[@]}"
		echo "    update.log:"
		tail -n 25 "$K/update.log" | sed 's/^/      /'
		FAILED+=("$name")
	fi
}

for name in first-install feed-down html-checksum link-drops feed-down-mid-download two-runs corrupt-download rollback-crash \
	rollback-late-crash rollback-silent rollback-to-old-install bricked-kit old-update-script self-repair service-down \
	disk-full old-zip-reused channels cut-during-switch releases-pruned; do
	scenario "$name"
done

echo
if [ "${#FAILED[@]}" -eq 0 ]; then
	echo "$PASSED passed"
else
	echo "$PASSED passed, ${#FAILED[@]} failed: ${FAILED[*]}"
	exit 1
fi
