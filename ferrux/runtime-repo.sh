#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds the repository the emulator run installs from: the published debs of one
# architecture (output/, restored read-only by fetch-repo.sh) plus the candidate's
# new debs (the candidate artifact). The indexes are signed with a key made here
# and never leaves the runner. Nothing is uploaded or published by this script.
#
#   ferrux/runtime-repo.sh ARCH BASE_DEBS_DIR NEW_DEBS_DIR OUT_DIR
#
# Writes OUT_DIR/repo (the flat repository root: debs, Packages, Packages.xz,
# Release, InRelease), OUT_DIR/runtime-key.b64 (the public keyring, base64) and
# OUT_DIR/evidence/repo-report.txt.
set -euo pipefail
. "$(dirname "$0")/lib.sh"

arch=${1:?usage: runtime-repo.sh ARCH BASE_DEBS_DIR NEW_DEBS_DIR OUT_DIR}
base=${2:?usage: runtime-repo.sh ARCH BASE_DEBS_DIR NEW_DEBS_DIR OUT_DIR}
new=${3:?usage: runtime-repo.sh ARCH BASE_DEBS_DIR NEW_DEBS_DIR OUT_DIR}
out=${4:?usage: runtime-repo.sh ARCH BASE_DEBS_DIR NEW_DEBS_DIR OUT_DIR}

repo="$out/repo"
mkdir -p "$repo" "$out/evidence"
gh=$(mktemp -d)
meta=$(mktemp -d)
chmod 700 "$gh"
trap 'rm -rf "$gh" "$meta"' EXIT

shopt -s nullglob
base_debs=("$base"/*.deb)
new_debs=("$new"/*.deb)
if ((${#new_debs[@]} == 0)); then
	echo "runtime-repo: no new debs in $new" >&2
	exit 1
fi

# Same name rule as candidate-check.sh, so artifact names and served names agree.
sanitize() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }
for f in "${base_debs[@]}" "${new_debs[@]}"; do
	dst="$repo/$(sanitize "$(basename "$f")")"
	if [[ -e "$dst" ]]; then
		echo "runtime-repo: duplicate package file $(basename "$dst")" >&2
		exit 1
	fi
	cp "$f" "$dst"
done

# Indexes: Filename entries are relative to the repository root.
(cd "$repo" && apt-ftparchive packages .) | sed 's|^Filename: \./|Filename: |' > "$meta/Packages"
xz -9 -k -c "$meta/Packages" > "$meta/Packages.xz"
apt-ftparchive \
	-o APT::FTPArchive::Release::Origin="Ferrux runtime test" \
	-o APT::FTPArchive::Release::Label="Ferrux runtime test (throwaway key, not published)" \
	-o APT::FTPArchive::Release::Architectures="$arch all" \
	-o APT::FTPArchive::Release::Description="Emulator run for $arch, not published" \
	release "$meta" > "$meta/Release"

# One disposable key, generated here. The private key stays in $gh and is removed on exit.
export GNUPGHOME="$gh"
gpg --batch --pinentry-mode loopback --passphrase '' \
	--quick-gen-key "Ferrux runtime test (throwaway)" default default never > /dev/null 2>&1
fpr=$(gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
gpg --batch --yes --local-user "$fpr" --clearsign -o "$meta/InRelease" "$meta/Release"
gpg --batch --export > "$meta/runtime-key.gpg"
unset GNUPGHOME

# Check the signature against the exported public key alone, before the device does.
gpg --batch --no-default-keyring --keyring "$meta/runtime-key.gpg" --verify "$meta/InRelease" 2>&1 \
	| tee "$out/evidence/repo-signature.txt"

cp "$meta/Packages" "$meta/Packages.xz" "$meta/Release" "$meta/InRelease" "$repo/"
base64 -w0 "$meta/runtime-key.gpg" > "$out/runtime-key.b64"
(cd "$repo" && sha256sum ./*.deb Packages Packages.xz Release InRelease) > "$out/evidence/repo-sha256.txt"

{
	echo "architecture: $arch"
	echo "base debs (published, restored): ${#base_debs[@]}"
	echo "new debs (candidate): ${#new_debs[@]}"
	echo "packages in index: $(grep -c '^Package:' "$repo/Packages")"
	for f in "${new_debs[@]}"; do echo "new: $(basename "$f")"; done
	# Summary of the packages this run added (names from their own control files).
	new_names=$(for f in "${new_debs[@]}"; do deb_fields "$f" | cut -d' ' -f1; done | sort -u | paste -sd'|' -)
	grep -E '^(Package|Version|Architecture|Depends|Pre-Depends):' "$repo/Packages" | grep -A4 -E "^Package: ($new_names)\$" || true
} | tee "$out/evidence/repo-report.txt"
