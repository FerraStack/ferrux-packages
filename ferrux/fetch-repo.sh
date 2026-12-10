#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Downloads the published debs of one architecture's repository into output/
# under their build-package.sh names (<name>_<version>_<arch>.deb), so
# ferrux/build.sh can reuse them instead of rebuilding.
#
# Fails closed. Only a confirmed "release not found" starts from scratch. Any
# other failure to read the release exits 1, and so does a download that does
# not hold every .deb the release lists. The publisher then never runs on a
# partial restore, because it would delete the assets missing from its pool.
#
# Usage: ferrux/fetch-repo.sh ARCH        (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/.."
. ferrux/lib.sh

arch=$1
tag="repo-$arch"
repo=${GITHUB_REPOSITORY:-FerraStack/ferrux-packages}
mkdir -p output

rc=0
listing=$(gh_release_assets "$tag" "$repo") || rc=$?
case "$rc" in
	0) ;;
	1)
		echo "[ferrux] no release $tag yet; starting from scratch"
		exit 0
		;;
	*)
		echo "::error::could not read release $tag; not restoring, not publishing" >&2
		exit 1
		;;
esac

expected=()
while read -r name _; do
	if [[ "$name" == *.deb ]]; then expected+=("$name"); fi
done <<< "$listing"

dl=$(mktemp -d)
if ((${#expected[@]} > 0)); then
	gh release download "$tag" -R "$repo" -p '*.deb' -D "$dl" --skip-existing
fi
for name in "${expected[@]}"; do
	if [[ ! -f "$dl/$name" ]]; then
		echo "::error::release $tag lists $name but the download did not provide it; stopping" >&2
		exit 1
	fi
done
n=0
for name in "${expected[@]}"; do
	read -r pkg version deb_arch < <(deb_fields "$dl/$name")
	mv "$dl/$name" "output/${pkg}_${version}_${deb_arch}.deb"
	n=$((n + 1))
done
rm -rf "$dl"
echo "[ferrux] restored $n debs from $tag (release lists ${#expected[@]})"
