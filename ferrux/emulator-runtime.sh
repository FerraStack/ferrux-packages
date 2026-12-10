#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Host side of the x86_64 runtime check. android-emulator-runner runs it once the
# emulator has booted:
#
#   ferrux/emulator-runtime.sh <app-debug.apk> <runtime-dir>
#
# <runtime-dir> comes from ferrux/runtime-repo.sh: repo/ (the throwaway-signed
# candidate repository) and runtime-key.b64 (its public key). The script installs
# the Ferrux build, runs the first-run bootstrap through the app's own setup
# screen, serves the repository on 127.0.0.1:8080 (adb reverse), types
# ferrux/runtime-device.sh into the Ferrux terminal and collects the log. The npm
# fixture (a pinned is-number tarball, host-verified) is pushed beside the script.
# It starts and stops only the processes it started, by pid. No secret, no write
# token and no publication are involved.
set -euo pipefail

APK=${1:?usage: emulator-runtime.sh <app-debug.apk> <runtime-dir>}
RT=${2:?usage: emulator-runtime.sh <app-debug.apk> <runtime-dir>}
here=$(cd "$(dirname "$0")" && pwd)

PKG=dev.ferrux
ACTIVITY="$PKG/dev.ferrux.app.MainActivity"
RECEIVER="$PKG/dev.ferrux.app.debug.DebugReceiver"
PORT=8080
# One small GGUF, pinned to a Hugging Face revision and its LFS SHA-256.
MODEL_URL="https://huggingface.co/bartowski/SmolLM2-135M-Instruct-GGUF/resolve/09816acd5d99df7be770d85ea30822623dab342c/SmolLM2-135M-Instruct-Q8_0.gguf"
MODEL_SHA256=5a1395716f7913741cc51d98581b9b1228d80987a9f7d3664106742eb06bba83

EV="$RT/evidence"
mkdir -p "$EV"
log() { echo "== $*" | tee -a "$EV/host.log"; }
srv=

cleanup() {
	if [[ -n "$srv" ]]; then kill "$srv" 2> /dev/null || true; fi
	adb reverse --remove "tcp:$PORT" > /dev/null 2>&1 || true
}
trap cleanup EXIT

# --- device facts ------------------------------------------------------------

log "emulator: abi=$(adb shell getprop ro.product.cpu.abi | tr -d '\r') sdk=$(adb shell getprop ro.build.version.sdk | tr -d '\r')"

# --- model (host side, outside the repository tree) ---------------------------

model_dir="$RT/model"
mkdir -p "$model_dir"
curl -fsSL --proto '=https' --retry 3 -o "$model_dir/ferrux-model.gguf" "$MODEL_URL"
printf '%s  ferrux-model.gguf\n' "$MODEL_SHA256" > "$model_dir/ferrux-model.sha256"
(cd "$model_dir" && sha256sum -c ferrux-model.sha256) | tee -a "$EV/host.log"

# --- npm fixture (host side): the same pinned tarball the registry serves -----
# runtime-device.sh installs is-number from the registry first. If the device
# cannot reach the registry, it installs this tarball instead, after checking its
# sha512 against the pinned integrity. The host fetches and checks it here too.
npm_dir="$RT/npm"
NPM_TARBALL_URL="https://registry.npmjs.org/is-number/-/is-number-7.0.0.tgz"
NPM_INTEGRITY='sha512-41Cifkg6e8TylSpdtTpeLVMqvSBEVzTttHvERD741+pnZ8ANv0004MRL43QKPDlK9cGvNp6NZWZUBlbGXYxxng=='
mkdir -p "$npm_dir"
have_npm_fixture=
if curl -fsSL --proto '=https' --retry 3 -o "$npm_dir/is-number-7.0.0.tgz" "$NPM_TARBALL_URL" \
	&& [[ "sha512-$(openssl dgst -sha512 -binary "$npm_dir/is-number-7.0.0.tgz" | base64 -w0)" == "$NPM_INTEGRITY" ]]; then
	have_npm_fixture=1
	log "npm fixture: is-number 7.0.0 fetched on the host, sha512 matches the pinned integrity"
else
	log "::warning::npm fixture not fetched on the host; the device must reach the npm registry"
fi

# --- install the Ferrux build and serve the repository -------------------------

log "install $APK (debug build, applicationId $PKG)"
adb uninstall "$PKG" > /dev/null 2>&1 || true
adb install -r -g "$APK" | tee -a "$EV/host.log"
adb shell dumpsys package "$PKG" | grep -E 'versionName|targetSdk' | head -n 4 | tee -a "$EV/host.log" || true

log "serve the candidate repository on 127.0.0.1:$PORT (adb reverse to the device)"
adb reverse "tcp:$PORT" "tcp:$PORT"
python3 -I -u -m http.server "$PORT" --bind 127.0.0.1 --directory "$RT/repo" > "$EV/http.log" 2>&1 &
srv=$!
echo "http.server started, pid $srv" | tee -a "$EV/host.log"
for _ in $(seq 1 30); do
	if curl -fsS -o /dev/null "http://127.0.0.1:$PORT/Release"; then break; fi
	sleep 1
done
curl -fsS -o /dev/null "http://127.0.0.1:$PORT/InRelease"

# --- screen and taps -----------------------------------------------------------

# remote_cat PATH: prints a file from the app's data dir. adb exec-out exits 0 even
# when run-as cannot read the file, and run-as writes its error to stdout, so the
# text is checked here instead of the exit status.
remote_cat() {
	local out
	out="$(adb exec-out run-as "$PKG" cat "$1" 2> /dev/null || true)"
	if [[ -z "$out" || "$out" == *"No such file"* ]]; then return 1; fi
	printf '%s\n' "$out"
}

screen() {
	adb shell run-as "$PKG" rm -f files/debug-screen.txt > /dev/null 2>&1 || true
	adb shell am broadcast -n "$RECEIVER" -a dev.ferrux.debug.DUMP_SCREEN > /dev/null || return 1
	local _
	for _ in $(seq 1 10); do
		if remote_cat files/debug-screen.txt; then return 0; fi
		sleep 1
	done
	return 1
}

wait_screen() { # wait_screen REGEX SECONDS WHAT
	local pattern=$1 limit=$2 what=$3 dump="" start=$SECONDS
	while ((SECONDS - start < limit)); do
		dump="$(screen || true)"
		if grep -Eq "$pattern" <<< "$dump"; then
			log "ok: $what"
			return 0
		fi
		sleep 3
	done
	log "::error::timed out: $what"
	printf '%s\n' "$dump" | tee -a "$EV/host.log"
	return 1
}

tap_text() { # tap_text TEXT: taps the centre of the first node with that exact text
	local node b l t r bo
	adb shell rm -f /sdcard/ui.xml > /dev/null 2>&1 || true
	adb shell uiautomator dump /sdcard/ui.xml > /dev/null 2>&1 || true
	node="$(adb exec-out cat /sdcard/ui.xml 2> /dev/null | tr '<' '\n' | grep -F -- "text=\"$1\"" | head -n1 || true)"
	[[ -n "$node" ]] || return 1
	b="$(grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' <<< "$node" | grep -oE '[0-9]+' | tr '\n' ' ')"
	read -r l t r bo <<< "$b" || true
	adb shell input tap "$(((l + r) / 2))" "$(((t + bo) / 2))"
	log "tapped '$1'"
}

# --- first run: the app's own setup screen -------------------------------------

log "start the app (first run)"
start_out="$(adb shell am start -W -n "$ACTIVITY")" || { log "::error::am start failed: $start_out"; exit 1; }
log "am start: $(tr -d '\r' <<< "$start_out" | tr '\n' ' ')"
wait_screen 'setup=idle' 180 "first-run setup waiting for the user"
tap_text 'Download and install' || log "::warning::no 'Download and install' node yet"

installed='sessions=1 .*bootstrap=installed setup=installed'
start=$SECONDS
taps=0
last_tap=$SECONDS
while true; do
	dump="$(screen || true)"
	if grep -Eq "$installed" <<< "$dump"; then break; fi
	if grep -q 'setup=failed' <<< "$dump" && ((taps < 2)); then
		taps=$((taps + 1))
		log "::warning::setup failed; tapping 'Try again' ($taps/2)"
		tap_text 'Try again' || true
	elif grep -q 'setup=idle' <<< "$dump" && ((SECONDS - last_tap > 60)) && ((taps < 3)); then
		taps=$((taps + 1))
		last_tap=$SECONDS
		log "::warning::setup still idle; tapping 'Download and install' again ($taps/3)"
		tap_text 'Download and install' || true
	fi
	if ((SECONDS - start > 900)); then
		log "::error::bootstrap did not finish in 15 minutes"
		printf '%s\n' "$dump" | tee -a "$EV/host.log"
		exit 1
	fi
	sleep 5
done
log "ok: bootstrap installed, session started"
printf '%s\n' "$dump" | tee "$EV/screen-after-bootstrap.txt" > /dev/null

# --- put the files into the app's home (run-as: debug build) -----------------

push_home() { # push_home LOCAL NAME
	adb shell "run-as $PKG sh -c 'cat > files/home/$2'" < "$1"
}
push_home "$here/runtime-device.sh" ferrux-runtime.sh
push_home "$RT/runtime-key.b64" ferrux-runtime-key.b64
push_home "$model_dir/ferrux-model.gguf" ferrux-model.gguf
push_home "$model_dir/ferrux-model.sha256" ferrux-model.sha256
if [[ -n "$have_npm_fixture" ]]; then push_home "$npm_dir/is-number-7.0.0.tgz" ferrux-is-number-7.0.0.tgz; fi
# Diagnostic only (remove before merge): the abort-backtrace preload, built by the reuse workflow.
if [[ -n "${FERRUX_DIAG_ABORT_SO:-}" ]]; then push_home "$FERRUX_DIAG_ABORT_SO" ferrux-abort-backtrace.so; fi
adb shell "run-as $PKG ls -l files/home" | tee "$EV/home-listing.txt"

# --- type the runtime into the terminal -----------------------------------------

send_text() { # send_text TEXT: types through the app's debug TYPE broadcast
	adb shell am broadcast -n "$RECEIVER" -a dev.ferrux.debug.TYPE \
		--es b64 "$(printf '%s' "$1" | base64 | tr -d '\n')" > /dev/null
}

wait_screen '^~ \$' 120 "terminal prompt" || true
log "type: bash ~/ferrux-runtime.sh (the terminal runs the checks)"
adb shell am broadcast -n "$RECEIVER" -a dev.ferrux.debug.SHOW_IME > /dev/null || true
sleep 3
send_text 'bash ~/ferrux-runtime.sh > ~/ferrux-runtime.log 2>&1'
send_text $'\n'
sleep 5
screen > "$EV/screen-after-type.txt" || true

# --- wait for the done marker (a number: the device script's exit status) -----

log "wait for ~/ferrux-runtime.done (up to 60 minutes; the device log tail is shown every minute)"
start=$SECONDS
last_show=$SECONDS
done_rc=
while ((SECONDS - start < 3600)); do
	if done_rc="$(remote_cat files/home/ferrux-runtime.done)" && [[ "$done_rc" =~ ^[0-9]+$ ]]; then
		break
	fi
	done_rc=
	if ((SECONDS - last_show >= 60)); then
		last_show=$SECONDS
		echo "-- device log, last lines:"
		remote_cat files/home/ferrux-runtime.log | tail -n 5 || true
	fi
	sleep 15
done
printf '%s\n' "$done_rc" > "$EV/done.txt"

# --- collect evidence -----------------------------------------------------------

remote_cat files/home/ferrux-runtime.log > "$EV/ferrux-runtime.log" || echo "no ferrux-runtime.log on the device" > "$EV/ferrux-runtime.log"
remote_cat files/home/ollama-serve.log > "$EV/ollama-serve.log" || true
screen > "$EV/screen-final.txt" || true
adb logcat -d -t 4000 > "$EV/logcat.txt" 2>&1 || true

log "runtime log (ferrux-runtime.log):"
cat "$EV/ferrux-runtime.log"
log "device exit status: ${done_rc:-missing}"
[[ "$done_rc" == 0 ]]
