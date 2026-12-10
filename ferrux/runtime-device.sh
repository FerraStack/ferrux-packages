#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Runs inside the Ferrux terminal on an x86_64 emulator. The host side
# (ferrux/emulator-runtime.sh) copies this file to ~/ferrux-runtime.sh, types
#   bash ~/ferrux-runtime.sh > ~/ferrux-runtime.log 2>&1
# and waits for ~/ferrux-runtime.done, which holds this script's exit status.
#
# Points apt at the throwaway-signed candidate repository on 127.0.0.1:8080
# (adb reverse), installs the packages (Python, Git, pip, Ollama, then Node.js and
# npm), runs one CPU generation through Ollama with a pinned GGUF model, and
# runs npm install of a pinned pure-JS package whose installed module Node executes.
# The first failing step ends the run; the exit status goes to ~/ferrux-runtime.done.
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

step "pkg install -y nodejs npm (candidate repository)"
pkg install -y nodejs npm < /dev/null

step "Node.js and npm: package provenance (index, installed version, files)"
apt-cache policy nodejs npm
dpkg-query -W -f='${Package} ${Version} ${Architecture} ${db:Status-Status}\n' nodejs npm
command -v node npm
ls -l "$PREFIX/bin/node" "$PREFIX/bin/npm"

step "node startup probes (diagnostic only: each variant, its exit status, its first output line)"
ulimit -a | grep -E 'virtual|address|max memory' || true
probe() { # probe LABEL ARGS...: runs node with ARGS and records the status; never fatal
	local label=$1 out rc
	shift
	out=$(timeout 60 node "$@" 2>&1) && rc=0 || rc=$?
	echo "probe $label: rc=$rc first=$(printf '%s' "$out" | head -n 1 | cut -c1-160)"
}
probe baseline --version
probe jitless --jitless --version
probe no-opt --no-opt --version
probe single-threaded --single-threaded --version
probe no-node-snapshot --no-node-snapshot --version
for i in 1 2 3 4 5; do probe version-repeat-$i --version; done
probe eval-exit -e 'process.exit(0)'
probe print-one -p 1
probe jitless-eval --jitless -e 'process.exit(0)'
probe no-opt-eval --no-opt -e 'process.exit(0)'
probe single-threaded-eval --single-threaded -e 'process.exit(0)'
probe no-node-snapshot-eval --no-node-snapshot -e 'process.exit(0)'
probe jitless-print --jitless -p 1
probe no-wasm-trap-print --disable-wasm-trap-handler -p 1
probe no-wasm-trap-eval --disable-wasm-trap-handler -e 'process.exit(0)'

# Diagnostic only (remove before merge): the native stack at the abort, through the
# LD_PRELOAD handler that the reuse workflow pushes as ferrux-abort-backtrace.so.
step "abort backtrace (diagnostic only)"
if [[ -f "$HOME_DIR/ferrux-abort-backtrace.so" ]]; then
	rc=0
	echo "abort backtrace: LD_PRELOAD before=${LD_PRELOAD:-<unset>}"
	LD_PRELOAD="$HOME_DIR/ferrux-abort-backtrace.so${LD_PRELOAD:+:$LD_PRELOAD}" timeout 60 node -p 1 > "$HOME_DIR/abort-backtrace.txt" 2>&1 || rc=$?
	echo "abort backtrace: node -p 1 rc=$rc"
	cat "$HOME_DIR/abort-backtrace.txt"
else
	echo "abort backtrace: preload not present"
fi

step "node --version and npm --version (pinned: recipes nodejs 26.4.0-1, npm 11.21.1)"
node_version=$(node --version | tail -n 1)
npm_version=$(npm --version | tail -n 1)
echo "node $node_version"
echo "npm $npm_version"
[[ "$node_version" == v26.4.0 ]] || { echo "::error::node is '$node_version', expected v26.4.0"; exit 1; }
[[ "$npm_version" == 11.21.1 ]] || { echo "::error::npm is '$npm_version', expected 11.21.1"; exit 1; }

step "npm install is-number@7.0.0 in a clean project (pinned version and integrity, no account, no token)"
PINNED_IS_NUMBER_VERSION=7.0.0
PINNED_IS_NUMBER_INTEGRITY='sha512-41Cifkg6e8TylSpdtTpeLVMqvSBEVzTttHvERD741+pnZ8ANv0004MRL43QKPDlK9cGvNp6NZWZUBlbGXYxxng=='
npm_root=$(mktemp -d "$HOME_DIR/npm-check.XXXXXX")
# No user or global npmrc (empty files), a private cache, and no token in the environment.
export NPM_CONFIG_USERCONFIG="$npm_root/npmrc"
export NPM_CONFIG_GLOBALCONFIG="$npm_root/npmglobalrc"
export NPM_CONFIG_CACHE="$npm_root/cache"
export NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_FUND=false NPM_CONFIG_AUDIT=false
unset NPM_TOKEN NODE_AUTH_TOKEN
: > "$NPM_CONFIG_USERCONFIG"
: > "$NPM_CONFIG_GLOBALCONFIG"
echo "registry: $(npm config get registry)"

# is_number_install DIR SPEC: a fresh project in DIR with SPEC installed by npm.
# Returns npm's status only; the checks below run on whichever path succeeded.
is_number_install() {
	mkdir "$1" || return 1
	printf '{"name":"ferrux-npm-check","version":"0.0.0","private":true}\n' > "$1/package.json" || return 1
	(cd "$1" && timeout 600 npm install --save-exact --no-audit --no-fund --fetch-retries=1 --fetch-timeout=60000 "$2" < /dev/null)
}

npm_path=
if is_number_install "$npm_root/registry" "is-number@$PINNED_IS_NUMBER_VERSION"; then
	npm_path=registry
	npm_dir="$npm_root/registry"
else
	echo "::warning::npm install from the registry failed; trying the tarball the host fetched and verified"
	fixture="$HOME_DIR/ferrux-is-number-7.0.0.tgz"
	[[ -f "$fixture" ]] || { echo "::error::no host-verified tarball on the device either"; exit 1; }
	got="sha512-$(openssl dgst -sha512 -binary "$fixture" | base64 -w0)"
	[[ "$got" == "$PINNED_IS_NUMBER_INTEGRITY" ]] || { echo "::error::tarball integrity $got is not the pinned one"; exit 1; }
	is_number_install "$npm_root/tarball" "$fixture" || { echo "::error::npm install of the tarball failed"; exit 1; }
	npm_path=host-tarball
	npm_dir="$npm_root/tarball"
fi
echo "npm install path exercised: $npm_path"

# The lock must name is-number at the pinned version and integrity.
node -e '
	const fs = require("fs");
	const lock = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
	const entry = lock.packages && lock.packages["node_modules/is-number"];
	if (!entry) throw new Error("no node_modules/is-number entry in the lock");
	if (entry.version !== process.argv[2]) throw new Error("lock version is " + entry.version);
	if (entry.integrity !== process.argv[3]) throw new Error("lock integrity is " + entry.integrity);
	console.log("lock ok: is-number " + entry.version + " " + entry.integrity + " (" + (entry.resolved || entry.link || "no resolved") + ")");
' "$npm_dir/package-lock.json" "$PINNED_IS_NUMBER_VERSION" "$PINNED_IS_NUMBER_INTEGRITY"

# Node loads the installed module and runs it. Any failed assertion exits non-zero.
cat > "$npm_dir/check.js" <<'JS'
'use strict';
const assert = require('node:assert/strict');
const pkg = require('is-number/package.json');
assert.equal(pkg.version, '7.0.0');
const isNumber = require('is-number');
assert.equal(typeof isNumber, 'function');
assert.equal(isNumber(7), true);
assert.equal(isNumber(0.5), true);
assert.equal(isNumber('7'), true);
assert.equal(isNumber('  12 '), true);
assert.equal(isNumber('abc'), false);
assert.equal(isNumber(''), false);
assert.equal(isNumber(null), false);
assert.equal(isNumber(NaN), false);
console.log('js ok: is-number ' + pkg.version + ' loaded and ran under node ' + process.version);
JS
(cd "$npm_dir" && node check.js) || { echo "::error::the installed is-number failed its JS assertions"; exit 1; }
echo "npm check: installed is-number $PINNED_IS_NUMBER_VERSION via $npm_path, module ran"

step "result"
echo "runtime checks passed"
