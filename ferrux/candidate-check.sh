#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Checks a candidate package set without publishing it. It inspects the debs
# built in this run (control, paths, ELF RUNPATH, leaked Termux paths) and
# builds a candidate flat repository signed with a disposable key. apt then
# runs against that repository on loopback: the valid index installs and
# downloads; a tampered index, a tampered InRelease body, a tampered deb and an
# index signed by another key are each rejected.
#
# Nothing here reads a signing key, a write token or a release. The script
# never calls publish-repo.sh and never uploads.
#
# Usage: ferrux/candidate-check.sh ARCH NEW_LIST OUT_DIR
#   NEW_LIST  file with the names (relative to output/) of debs built in this run
#   OUT_DIR   receives report.txt, the new debs, indexes and SHA256SUMS
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/.."
. ferrux/lib.sh

arch=$1
new_list=$2
out=$3
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/candidate-$arch.XXXXXX")
srv_pid=
cleanup() {
	if [[ -n "$srv_pid" ]]; then kill "$srv_pid" 2> /dev/null || true; fi
	rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$out"
report="$out/report.txt"
: > "$report"
fails=0
say() { printf '%s\n' "$*" | tee -a "$report"; }
pass() { say "PASS $*"; }
failed() { say "FAIL $*"; fails=$((fails + 1)); }

sanitize() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

say "[candidate] arch=$arch image=${ImageOS:-unknown} sha=${GITHUB_SHA:-unknown}"

# 1. Inspect the debs built in this run.
mapfile -t new < "$new_list"
say "[candidate] new debs: ${#new[@]}"
for name in "${new[@]}"; do
	deb="output/$name"
	if [[ ! -f "$deb" ]]; then failed "deb present: $name"; continue; fi
	read -r pkg ver darch < <(deb_fields "$deb")
	say "--- $pkg $ver arch=$darch bytes=$(stat -c %s "$deb") sha256=$(sha256sum "$deb" | cut -d' ' -f1)"
	if deb_check_control "$deb"; then pass "control is deb822: $pkg"; else failed "control is deb822: $pkg"; fi
	if [[ "$darch" == "$arch" || "$darch" == all ]]; then
		pass "architecture $darch matches $arch: $pkg"
	else
		failed "architecture $darch for $arch: $pkg"
	fi
	deb_control "$deb" | grep -E '^(Pre-Depends|Depends):' | sed "s/^/  $pkg /" | tee -a "$report" || true

	# Control archive: maintainer scripts and control text must not name com.termux.
	ctl="$work/ctl-$pkg"
	mkdir -p "$ctl"
	cmember=$(ar t "$deb" | grep -m1 '^control\.tar' || true)
	if [[ -n "$cmember" ]]; then
		ar p "$deb" "$cmember" > "$work/ctl-$pkg.tar"
		tar -xf "$work/ctl-$pkg.tar" -C "$ctl"
	fi
	ctl_leaks=$(grep -rla 'com\.termux' "$ctl" || true)
	if [[ -z "$ctl_leaks" ]]; then pass "control archive has no com.termux: $pkg"; else failed "control archive mentions com.termux: $pkg $ctl_leaks"; fi
	find "$ctl" -mindepth 1 -printf '  %P (control member of %s)\n' >> "$report" || true

	# Data archive: every path under the Ferrux prefix, no com.termux anywhere.
	dmember=$(ar t "$deb" | grep -m1 '^data\.tar' || true)
	dir="$work/unpacked/$pkg"
	mkdir -p "$dir"
	ar p "$deb" "$dmember" > "$work/data-$pkg.tar"
	tar -tf "$work/data-$pkg.tar" | grep -v '/$' | sed 's|^\./||' | sort > "$out/$pkg-paths.txt"
	outside=$(grep -vc '^data/data/dev\.ferrux/files/usr/' "$out/$pkg-paths.txt" || true)
	if [[ "$outside" == 0 ]]; then
		pass "all $(wc -l < "$out/$pkg-paths.txt") paths under the Ferrux prefix: $pkg"
	else
		failed "$outside paths outside the Ferrux prefix: $pkg"
	fi
	tar -xf "$work/data-$pkg.tar" -C "$dir"
	leaks=$(grep -rla 'com\.termux' "$dir" || true)
	if [[ -z "$leaks" ]]; then pass "no com.termux in any file: $pkg"; else failed "com.termux in: $pkg $leaks"; fi

	# ELF: RUNPATH/RPATH must point at the Ferrux prefix, not another app's.
	: > "$out/$pkg-elf.txt"
	while IFS= read -r f; do
		[[ "$(head -c4 "$f" 2> /dev/null | od -An -tx1 | tr -d ' \n')" == 7f454c46 ]] || continue
		{
			echo "== ${f#"$dir"/}"
			readelf -d "$f" 2> /dev/null | grep -E 'RUNPATH|RPATH' || echo "  (no RUNPATH/RPATH)"
			readelf -l "$f" 2> /dev/null | grep -i 'interpreter' || true
		} >> "$out/$pkg-elf.txt"
	done < <(find "$dir" -type f)
	bad_rp=$(grep -E 'RUNPATH|RPATH' "$out/$pkg-elf.txt" | grep '/data/data/' | grep -v 'dev\.ferrux' || true)
	if [[ -z "$bad_rp" ]]; then pass "ELF RUNPATH stays in dev.ferrux or absent: $pkg"; else failed "ELF RUNPATH names another app: $pkg $bad_rp"; fi
done

# 2. Candidate repository: newest version of each package, as publish-repo.sh
#    would select, but written only under the candidate directory.
pool="$work/pool"
meta="$work/meta"
mkdir -p "$pool" "$meta"
declare -A best_ver=() best_file=()
shopt -s nullglob
for deb in output/*_"$arch".deb output/*_all.deb; do
	if ! deb_check_control "$deb"; then failed "control in $(basename "$deb")"; continue; fi
	read -r name ver _ < <(deb_fields "$deb")
	if [[ -z "${best_ver[$name]:-}" ]] || dpkg --compare-versions "$ver" gt "${best_ver[$name]}"; then
		best_ver[$name]=$ver
		best_file[$name]=$deb
	fi
done
for name in "${!best_file[@]}"; do
	f=${best_file[$name]}
	dst="$pool/$(sanitize "$(basename "$f")")"
	ln "$f" "$dst" 2> /dev/null || cp "$f" "$dst"
done
say "[candidate] repository packages: ${#best_file[@]}"
(cd "$pool" && apt-ftparchive packages .) | sed 's|^Filename: \./|Filename: |' > "$meta/Packages"
xz -9 -k "$meta/Packages"
apt-ftparchive \
	-o APT::FTPArchive::Release::Origin="Ferrux candidate" \
	-o APT::FTPArchive::Release::Label="Ferrux candidate (not published)" \
	-o APT::FTPArchive::Release::Architectures="$arch all" \
	-o APT::FTPArchive::Release::Description="Candidate for $arch, not published" \
	release "$meta" > "$work/Release"
mv "$work/Release" "$meta/Release"

# Disposable keys, generated here and never given to the build job.
gh1="$work/gnupg-1"
gh2="$work/gnupg-2"
mkdir -m 700 "$gh1" "$gh2"
GNUPGHOME=$gh1 gpg --batch --pinentry-mode loopback --passphrase '' \
	--quick-gen-key "Ferrux candidate check one (disposable)" default default never > /dev/null 2>&1
GNUPGHOME=$gh2 gpg --batch --pinentry-mode loopback --passphrase '' \
	--quick-gen-key "Ferrux candidate check two (disposable)" default default never > /dev/null 2>&1
fpr1=$(GNUPGHOME=$gh1 gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
fpr2=$(GNUPGHOME=$gh2 gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
GNUPGHOME=$gh1 gpg --batch --export > "$work/trusted.gpg"
GNUPGHOME=$gh1 gpg --batch --yes --local-user "$fpr1" --clearsign -o "$meta/InRelease" "$meta/Release"
GNUPGHOME=$gh2 gpg --batch --yes --local-user "$fpr2" --clearsign -o "$work/InRelease-other-key" "$meta/Release"
if GNUPGHOME=$gh1 gpg --batch --verify "$meta/InRelease" 2> /dev/null; then
	pass "InRelease verifies with the disposable key"
else
	failed "InRelease verifies with the disposable key"
fi

# Served trees: symlinks to the pool, so the tampered copies are the only new bytes.
served="$work/served"
make_root() { # make_root NAME
	mkdir -p "$served/$1"
	for f in "$pool"/*.deb; do ln -s "$f" "$served/$1/"; done
}
make_root valid
cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$meta/InRelease" "$served/valid/"

make_root tindex
sed 's/^Version: \(.*\)$/Version: \1.tampered/' "$meta/Packages" > "$served/tindex/Packages"
xz -9 -c "$served/tindex/Packages" > "$served/tindex/Packages.xz"
cp "$meta/Release" "$meta/InRelease" "$served/tindex/"

make_root tsig
cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$served/tsig/"
sed 's/^Origin: Ferrux candidate$/Origin: Ferrux tampered/' "$meta/InRelease" > "$served/tsig/InRelease"

make_root tdeb
cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$meta/InRelease" "$served/tdeb/"
victims=("$pool"/nodejs_*.deb)
[[ -f "${victims[0]:-}" ]] || { failed "nodejs deb in the candidate pool (tampered-deb victim)"; exit 1; }
victim=$(basename "${victims[0]}")
rm -f "$served/tdeb/$victim"
cp "$pool/$victim" "$served/tdeb/$victim"
printf 'x' >> "$served/tdeb/$victim"

make_root badkey
cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$served/badkey/"
cp "$work/InRelease-other-key" "$served/badkey/InRelease"

# Loopback server on an assigned port (bind 0, read the port back).
python3 -I -u -m http.server 0 --bind 127.0.0.1 --directory "$served" > "$work/http.log" 2>&1 &
srv_pid=$!
port=
for _ in $(seq 50); do
	port=$(sed -n 's/.*port \([0-9][0-9]*\).*/\1/p' "$work/http.log" | head -n1)
	[[ -n "$port" ]] && break
	sleep 0.2
done
if [[ -z "$port" ]]; then
	failed "loopback server did not report a port"
	exit 1
fi
say "[candidate] loopback server on 127.0.0.1:$port (pid $srv_pid)"

# aptc STATE SUBDIR KEYRING apt-args...: an isolated apt state per test.
aptc() {
	local st=$1 sub=$2 keyring=$3
	shift 3
	local bin=apt-get
	if [[ "${1:-}" == policy ]]; then bin=apt-cache; fi
	mkdir -p "$st/sources" "$st/lists/partial" "$st/archives/partial" "$st/dl" "$st/apt.conf.d"
	: > "$st/status"
	printf 'Types: deb\nURIs: http://127.0.0.1:%s/%s/\nSuites: /\nSigned-By: %s\n' "$port" "$sub" "$keyring" > "$st/sources/ferrux.sources"
	(
		cd "$st/dl"
		# Host apt configuration is not part of the test: the runner image's own
		# settings (for example APT::Architecture-Variants) would add W: lines.
		"$bin" -o Dir::Etc::Main=/dev/null -o Dir::Etc::Parts="$st/apt.conf.d" \
			-o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$st/sources" \
			-o Dir::State::Lists="$st/lists" -o Dir::State::status="$st/status" \
			-o Dir::State="$st" -o Dir::Cache="$st" -o Dir::Cache::Archives="$st/archives" \
			-o APT::Architecture="$arch" -o APT::Architectures::="$arch" \
			-o Debug::NoLocking=1 "$@"
	)
}

# show_log LOG: the first lines of a failing apt log go to the report.
show_log() { head -n 25 "$1" | sed 's/^/    | /' | tee -a "$report"; }

# expect_ok DESC LOG CMD...: must exit 0 and print no W:/E:/Err: lines, except
# the runner image's own architecture-variant warning (apt's configuration, not
# the repository; it appears on ubuntu-latest and nowhere in the index).
expect_ok() {
	local desc=$1 log=$2 rc=0 filtered
	shift 2
	"$@" > "$log" 2>&1 || rc=$?
	filtered=$(grep -vxF -- 'W: Invalid value for APT::Architecture-Variants: amd64v3' "$log" || true)
	if ((rc == 0)) && ! grep -Eq '^(W|E|Err):' <<< "$filtered"; then
		pass "$desc"
	else
		failed "$desc (rc=$rc)"
		show_log "$log"
	fi
}

# expect_reject DESC LOG CMD...: must exit non-zero and report an E:/Err: line.
expect_reject() {
	local desc=$1 log=$2 rc=0
	shift 2
	"$@" > "$log" 2>&1 || rc=$?
	if ((rc != 0)) && grep -Eq '^(E|Err):' "$log"; then
		pass "$desc (rejected, rc=$rc)"
	else
		failed "$desc (rc=$rc)"
		show_log "$log"
	fi
}

# index_field NAME FIELD: FIELD of NAME's entry in the candidate Packages (what the
# signed index lists for that package).
index_field() {
	awk -v p="$1" -v f="$2" '
		BEGIN { RS = ""; FS = "\n" }
		{
			name = ""; val = ""
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^Package: /) name = substr($i, 10)
				else if (index($i, f ": ") == 1) val = substr($i, length(f) + 3)
			}
			if (name == p) { print val; exit }
		}' "$meta/Packages"
}

# 3. apt against the candidate. The slice-1 pair still has to resolve; the
# slice-2 pair (nodejs, npm) is checked for the selected version, the hash and
# the dependency closure.
check_pkgs=(ollama python-pip nodejs npm)
expect_ok "valid index updates" "$work/apt-valid.update.log" \
	aptc "$work/apt-valid" valid "$work/trusted.gpg" update
for name in "${check_pkgs[@]}"; do
	want=$(index_field "$name" Version)
	have=$(aptc "$work/apt-valid" valid "$work/trusted.gpg" policy "$name" 2> /dev/null | awk '/Candidate:/ { print $2; exit }') || true
	if [[ -n "$want" && "$have" == "$want" ]]; then
		pass "apt selects $name $want, the version the index lists"
	else
		failed "apt selects $name '${have:-none}', the index lists '${want:-none}'"
	fi
done
expect_ok "valid index: download ${check_pkgs[*]}" "$work/apt-valid.download.log" \
	aptc "$work/apt-valid" valid "$work/trusted.gpg" download "${check_pkgs[@]}"
for name in "${check_pkgs[@]}"; do
	got=("$work/apt-valid/dl/$name"_*.deb)
	src=("$pool/$name"_*.deb)
	if [[ -f "${got[0]}" && -f "${src[0]}" ]] && cmp -s "${got[0]}" "${src[0]}"; then
		pass "apt-downloaded $name matches the candidate deb byte for byte"
	else
		failed "apt-downloaded $name differs from the candidate deb"
	fi
	want_sha=$(index_field "$name" SHA256)
	got_sha=$(sha256sum "${got[0]:-/nonexistent}" 2> /dev/null | cut -d' ' -f1 || true)
	if [[ -n "$want_sha" && "$got_sha" == "$want_sha" ]]; then
		pass "apt-downloaded $name has the SHA256 the index lists"
	else
		failed "apt-downloaded $name SHA256 '${got_sha:-none}' is not the index's '${want_sha:-none}'"
	fi
done
expect_ok "nodejs and npm: dependencies (Depends, Pre-Depends) resolve in the candidate index" \
	"$work/apt-valid.closure.log" \
	aptc "$work/apt-valid" valid "$work/trusted.gpg" -s install nodejs npm
grep '^Inst ' "$work/apt-valid.closure.log" | tee -a "$report" || true
expect_reject "tampered Packages index is rejected" "$work/apt-tindex.update.log" \
	aptc "$work/apt-tindex" tindex "$work/trusted.gpg" update
expect_reject "tampered InRelease body (bad signature) is rejected" "$work/apt-tsig.update.log" \
	aptc "$work/apt-tsig" tsig "$work/trusted.gpg" update
expect_ok "tdeb: index is valid before the deb is tampered" "$work/apt-tdeb.update.log" \
	aptc "$work/apt-tdeb" tdeb "$work/trusted.gpg" update
expect_reject "tampered deb is rejected on download" "$work/apt-tdeb.download.log" \
	aptc "$work/apt-tdeb" tdeb "$work/trusted.gpg" download "${victim%%_*}"
expect_reject "index signed by an unexpected key is rejected" "$work/apt-badkey.update.log" \
	aptc "$work/apt-badkey" badkey "$work/trusted.gpg" update

# 4. Keep the candidate for the artifact: new debs, indexes, sums. Not published.
mkdir -p "$out/debs"
for name in "${new[@]}"; do
	[[ -f "output/$name" ]] && cp "output/$name" "$out/debs/$(sanitize "$name")"
done
cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$out/"
cp "$meta/InRelease" "$out/InRelease.disposable-key"
(cd "$out" && sha256sum debs/*.deb Packages Packages.xz Release > SHA256SUMS)
say "[candidate] checks failed: $fails"
((fails == 0))
