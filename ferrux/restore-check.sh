#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Checks that the debs ferrux/fetch-repo.sh restored into output/ are exactly the
# published set of one architecture: the same (Package, Version, Architecture,
# SHA256) entries as the live Packages index, no more and no fewer. Read-only: it
# downloads the public Packages file of release repo-<arch> (no token) and writes
# nothing to any release.
#
# Usage: ferrux/restore-check.sh ARCH [OUT_DIR]
#   OUT_DIR, if given, receives live.txt and restored.txt (the two sorted sets).
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/.."
. ferrux/lib.sh

arch=$1
out=${2:-}
repo=${GITHUB_REPOSITORY:-FerraStack/ferrux-packages}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

curl -fsSL --proto '=https' --retry 3 -o "$work/Packages" \
	"https://github.com/$repo/releases/download/repo-$arch/Packages"

# Live index: "Package Version Architecture SHA256" for each stanza.
awk 'BEGIN { RS = ""; FS = "\n" }
	{
		p = ""; v = ""; a = ""; s = ""
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^Package: /) p = substr($i, 10)
			else if ($i ~ /^Version: /) v = substr($i, 10)
			else if ($i ~ /^Architecture: /) a = substr($i, 15)
			else if ($i ~ /^SHA256: /) s = substr($i, 9)
		}
		if (p != "") print p, v, a, s
	}' "$work/Packages" | sort > "$work/live.txt"

# Restored: the same fields from the debs in output/, hashed as they are now.
shopt -s nullglob
for deb in output/*.deb; do
	read -r p v a < <(deb_fields "$deb")
	echo "$p $v $a $(sha256sum "$deb" | cut -d' ' -f1)"
done | sort > "$work/restored.txt"

echo "[restore-check] $arch: live index $(wc -l < "$work/live.txt") entries, restored $(wc -l < "$work/restored.txt") debs"
if [[ -n "$out" ]]; then
	mkdir -p "$out"
	cp "$work/live.txt" "$work/restored.txt" "$out/"
fi
if cmp -s "$work/live.txt" "$work/restored.txt"; then
	echo "[restore-check] $arch: restored set is identical to the live index"
else
	echo "::error::restored set differs from the live index for $arch"
	diff "$work/live.txt" "$work/restored.txt" | head -n 40 || true
	exit 1
fi
