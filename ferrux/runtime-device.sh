#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs inside the Ferrux terminal on an x86_64 emulator. The host side
# (ferrux/emulator-runtime.sh) copies this file to ~/ferrux-runtime.sh, types
#   bash ~/ferrux-runtime.sh > ~/ferrux-runtime.log 2>&1
# and waits for ~/ferrux-runtime.done, which holds this script's exit status.
#
# Points apt at the throwaway-signed candidate repository on 127.0.0.1:8080
# (adb reverse), installs the packages, and runs one CPU generation through
# Ollama with a pinned GGUF model. The first failing step ends the run.
set -euo pipefail

PREFIX=${PREFIX:-/data/data/dev.ferrux/files/usr}
HOME_DIR=${HOME:?HOME is not set}
done_file="$HOME_DIR/ferrux-runtime.done"
ollama_pid=

rm -f "$done_file"
finish() {
	local rc=$?
	# Stop what this script started, by its recorded pid.
	if [[ -n "$ollama_pid" ]]; then kill "$ollama_pid" 2> /dev/null || true; fi
	echo "== done rc=$rc"
	echo "$rc" > "$done_file"
}
trap finish EXIT

step() { echo; echo "== $*"; }

step "environment"
uname -m
echo "PREFIX=$PREFIX"
echo "HOME=$HOME_DIR"

step "apt: only the candidate repository, signed by the throwaway key"
keyring="$PREFIX/etc/apt/trusted.gpg.d/ferrux-runtime.gpg"
mkdir -p "$PREFIX/etc/apt/trusted.gpg.d" "$PREFIX/etc/apt/sources.list.d"
base64 -d < "$HOME_DIR/ferrux-runtime-key.b64" > "$keyring"
shopt -s nullglob
for f in "$PREFIX"/etc/apt/sources.list.d/*.list "$PREFIX"/etc/apt/sources.list.d/*.sources; do
	mv "$f" "$f.ferrux-orig"
done
if [[ -f "$PREFIX/etc/apt/sources.list" ]]; then
	mv "$PREFIX/etc/apt/sources.list" "$PREFIX/etc/apt/sources.list.ferrux-orig"
fi
printf 'deb [signed-by=%s] http://127.0.0.1:8080/ ./\n' "$keyring" > "$PREFIX/etc/apt/sources.list"
cat "$PREFIX/etc/apt/sources.list"

step "pkg update"
pkg update < /dev/null

step "pkg install -y ollama python python-pip git"
pkg install -y ollama python python-pip git < /dev/null

step "git --version"
git --version

step "python -m pip --version"
python -m pip --version

step "model file: pinned checksum"
(cd "$HOME_DIR" && sha256sum -c ferrux-model.sha256)
printf 'FROM %s\n' "$HOME_DIR/ferrux-model.gguf" > "$HOME_DIR/Modelfile"

step "ollama serve on loopback"
ollama --version || true
OLLAMA_HOST=127.0.0.1:11434 ollama serve > "$HOME_DIR/ollama-serve.log" 2>&1 &
ollama_pid=$!
echo "ollama serve started, pid $ollama_pid"
ready=
for _ in $(seq 1 120); do
	if python -I -c 'import urllib.request, sys; sys.stdout.write(urllib.request.urlopen("http://127.0.0.1:11434/api/version", timeout=2).read().decode())' 2> /dev/null; then
		echo
		ready=1
		break
	fi
	if ! kill -0 "$ollama_pid" 2> /dev/null; then
		echo "ollama serve exited before it answered"
		exit 1
	fi
	sleep 1
done
[[ -n "$ready" ]] || { echo "ollama serve did not answer on 127.0.0.1:11434"; exit 1; }

step "ollama create (pinned SmolLM2-135M-Instruct Q8_0 GGUF)"
ollama create ferrux-smoke -f "$HOME_DIR/Modelfile"
ollama list

step "CPU generation (non-streaming, temperature 0)"
python -I - << 'PY'
import json
import sys
import urllib.request

body = json.dumps({
    "model": "ferrux-smoke",
    "prompt": "Say hello in one short sentence.",
    "stream": False,
    "options": {"temperature": 0, "num_predict": 24},
}).encode()
request = urllib.request.Request(
    "http://127.0.0.1:11434/api/generate",
    data=body,
    headers={"Content-Type": "application/json"},
)
with urllib.request.urlopen(request, timeout=900) as reply:
    result = json.load(reply)
text = result.get("response", "")
print("response:", repr(text))
print("eval_count:", result.get("eval_count"), "eval_duration_ns:", result.get("eval_duration"))
if not text.strip():
    sys.exit("empty response")
print("generation returned non-empty text")
PY

step "ollama serve log (backend and runner lines)"
grep -iE 'cpu|gpu|runner|offload|error|fail' "$HOME_DIR/ollama-serve.log" | tail -n 40 || true

step "result"
echo "runtime checks passed"
