#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests of the release reads in ferrux/fetch-repo.sh and
# ferrux/publish-repo.sh, and of the apt log filter. No network: a stub gh records
# every call and answers the release reads from the environment. Each scenario
# runs the real script in a copy of ferrux/, so output/ is never touched.
#
#   ferrux/test-release-paths.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
pass() { echo "PASS  $*"; }
failed() { echo "FAIL  $*"; fails=$((fails + 1)); }
check() { # check DESC COMMAND...
	local desc=$1
	shift
	if "$@"; then pass "$desc"; else failed "$desc"; fi
}
present() { grep -qF -- "$1" "$2"; }
absent() { ! grep -qF -- "$1" "$2"; }
uploaded() { grep -q -- "release upload .*$1" "$2"; }
deleted() { grep -qF -- "release delete-asset repo-x86_64 $1" "$2"; }
nothing_written() { ! grep -qE 'release (upload|delete-asset|create)' "$1"; }
has_files() { for f in "$@"; do [[ -f "$f" ]] || return 1; done; }
apt_clean() { [[ -z "$(apt_unexpected_lines "$1")" ]]; }
apt_dirty() { [[ -n "$(apt_unexpected_lines "$1")" ]]; }

# mkdeb FILE PACKAGE VERSION ARCH DESCRIPTION: a minimal deb with a valid control file.
mkdeb() {
	local d
	d=$(mktemp -d "$work/deb.XXXX")
	printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test\nDescription: %s\n' \
		"$2" "$3" "$4" "$5" > "$d/control"
	(cd "$d" && tar -czf control.tar.gz ./control && echo 2.0 > debian-binary \
		&& ar rc "$1" debian-binary control.tar.gz)
	rm -rf "$d"
}

# The stub gh: logs each call, answers "release view" from STUB_VIEW and copies
# debs for "release download" (STUB_DL_COUNT of them, in name order).
stubdir=$work/stub
mkdir -p "$stubdir/bin"
cat > "$stubdir/bin/gh" << 'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$STUB_LOG"
case "$1 $2" in
"release view")
	case "${STUB_VIEW:-ok}" in
	ok)
		# Like gh with --jq: the digest column only when the expression asks for it.
		if [[ "$*" == *digest* ]]; then cat "$STUB_ASSETS"; else awk '{ print $1 }' "$STUB_ASSETS"; fi
		;;
	missing) echo "release not found" >&2; exit 1 ;;
	http503) echo "HTTP 503: Service Unavailable" >&2; exit 1 ;;
	ratelimit) echo "HTTP 403: API rate limit exceeded" >&2; exit 1 ;;
	network) echo 'Get "https://api.github.com/repos/x/y/releases/tags/repo-x86_64": dial tcp: lookup api.github.com: no such host' >&2; exit 1 ;;
	esac
	;;
"release download")
	dir=""
	while (($#)); do
		if [[ "$1" == -D ]]; then dir=$2; fi
		shift
	done
	ls "$STUB_POOL" | head -n "${STUB_DL_COUNT:-1000}" | while read -r f; do
		cp "$STUB_POOL/$f" "$dir/"
	done
	;;
esac
exit 0
STUB
chmod +x "$stubdir/bin/gh"

# --- 1. fetch-repo.sh ----------------------------------------------------------

fetch_case() { # fetch_case NAME VIEW DOWNLOAD_COUNT -> FETCH_RC, FETCH_DIR
	local t=$work/fetch-$1
	mkdir -p "$t/ferrux" "$t/pool" "$t/gh"
	cp "$root/ferrux/lib.sh" "$root/ferrux/fetch-repo.sh" "$t/ferrux/"
	mkdeb "$t/pool/a_1.0_x86_64.deb" a 1.0 x86_64 "first"
	mkdeb "$t/pool/b_2.0_x86_64.deb" b 2.0 x86_64 "second"
	printf 'a_1.0_x86_64.deb sha256:%s\nb_2.0_x86_64.deb sha256:%s\nPackages -\n' \
		"$(printf 0%.0s {1..64})" "$(printf 0%.0s {1..64})" > "$t/assets.txt"
	: > "$t/gh/calls.log"
	FETCH_RC=0
	env PATH="$stubdir/bin:$PATH" GH_TOKEN=test GITHUB_REPOSITORY=test/repo \
		STUB_LOG="$t/gh/calls.log" STUB_ASSETS="$t/assets.txt" STUB_POOL="$t/pool" \
		STUB_VIEW="$2" STUB_DL_COUNT="$3" \
		bash "$t/ferrux/fetch-repo.sh" x86_64 > "$t/out.log" 2>&1 || FETCH_RC=$?
	FETCH_DIR=$t
}

fetch_case missing missing 1000
check "fetch: 'release not found' starts from scratch (exit 0)" test "$FETCH_RC" = 0
check "fetch: 'release not found' says so" present "starting from scratch" "$FETCH_DIR/out.log"
check "fetch: no download after 'release not found'" absent "release download" "$FETCH_DIR/gh/calls.log"

for view in http503 network ratelimit; do
	fetch_case "$view" "$view" 1000
	check "fetch: $view on the release read exits non-zero" test "$FETCH_RC" != 0
	check "fetch: $view is not treated as 'no release'" absent "starting from scratch" "$FETCH_DIR/out.log"
	check "fetch: $view downloads nothing" absent "release download" "$FETCH_DIR/gh/calls.log"
done

fetch_case partial ok 1
check "fetch: a download missing a listed deb exits non-zero" test "$FETCH_RC" != 0
check "fetch: the missing deb is named" present "did not provide it" "$FETCH_DIR/out.log"

fetch_case ok ok 1000
check "fetch: a complete restore exits 0" test "$FETCH_RC" = 0
check "fetch: both listed debs restored under build names" \
	has_files "$FETCH_DIR/output/a_1.0_x86_64.deb" "$FETCH_DIR/output/b_2.0_x86_64.deb"

# --- 2. publish-repo.sh --------------------------------------------------------

publish_case() { # publish_case NAME VIEW -> PUBLISH_RC, PUBLISH_DIR
	local t=$work/publish-$1 k=$work/publish-$1/gnupg
	mkdir -p "$t/ferrux" "$t/output" "$t/gh" "$k"
	chmod 700 "$k"
	cp "$root/ferrux/lib.sh" "$root/ferrux/publish-repo.sh" "$t/ferrux/"
	GNUPGHOME=$k gpg --batch --pinentry-mode loopback --passphrase '' \
		--quick-gen-key 'Ferrux test (throwaway)' default default never > /dev/null 2>&1
	mkdeb "$t/output/a_1.0_x86_64.deb" a 1.0 x86_64 "unchanged"
	mkdeb "$t/old-b.deb" b 2.0 x86_64 "before the rebuild"
	mkdeb "$t/output/b_2.0_x86_64.deb" b 2.0 x86_64 "after the rebuild"
	mkdeb "$t/output/c_1.0_x86_64.deb" c 1.0 x86_64 "new package"
	mkdeb "$t/old-d.deb" d 0.9 x86_64 "superseded, no longer in the pool"
	digest() { echo "sha256:$(sha256sum "$1" | cut -d' ' -f1)"; }
	printf 'a_1.0_x86_64.deb %s\nb_2.0_x86_64.deb %s\nd_0.9_x86_64.deb %s\nPackages -\nRelease -\nInRelease -\nRelease.gpg -\nPackages.xz -\n' \
		"$(digest "$t/output/a_1.0_x86_64.deb")" "$(digest "$t/old-b.deb")" "$(digest "$t/old-d.deb")" \
		> "$t/assets.txt"
	: > "$t/gh/calls.log"
	PUBLISH_RC=0
	env PATH="$stubdir/bin:$PATH" GH_TOKEN=test GITHUB_REPOSITORY=test/repo \
		GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
		FERRUX_APT_SIGNING_KEY_ID='Ferrux test (throwaway)' GNUPGHOME="$k" \
		STUB_LOG="$t/gh/calls.log" STUB_ASSETS="$t/assets.txt" STUB_VIEW="$2" \
		bash "$t/ferrux/publish-repo.sh" x86_64 > "$t/out.log" 2>&1 || PUBLISH_RC=$?
	PUBLISH_DIR=$t
}

publish_case ok ok
check "publish: exit 0 when the release is listed" test "$PUBLISH_RC" = 0
check "publish: a rebuilt deb with an existing name is uploaded" uploaded b_2.0_x86_64.deb "$PUBLISH_DIR/gh/calls.log"
check "publish: a new deb is uploaded" uploaded c_1.0_x86_64.deb "$PUBLISH_DIR/gh/calls.log"
check "publish: an unchanged deb (same digest) is not uploaded" absent "a_1.0_x86_64.deb" <(grep 'release upload' "$PUBLISH_DIR/gh/calls.log")
check "publish: only the superseded asset is deleted" deleted d_0.9_x86_64.deb "$PUBLISH_DIR/gh/calls.log"
check "publish: no live deb is deleted" absent "delete-asset repo-x86_64 b_" "$PUBLISH_DIR/gh/calls.log"
check "publish: no release is created when it exists" absent "release create" "$PUBLISH_DIR/gh/calls.log"

publish_case http503 http503
check "publish: a failed release read exits non-zero" test "$PUBLISH_RC" != 0
check "publish: a failed release read uploads, deletes and creates nothing" \
	nothing_written "$PUBLISH_DIR/gh/calls.log"
check "publish: the failure is reported" present "nothing uploaded or deleted" "$PUBLISH_DIR/out.log"

publish_case missing missing
check "publish: 'release not found' creates the release (exit 0)" test "$PUBLISH_RC" = 0
all_uploaded() { uploaded a_1.0_x86_64.deb "$1" && uploaded b_2.0_x86_64.deb "$1" && uploaded c_1.0_x86_64.deb "$1"; }
check "publish: the new release gets every deb" all_uploaded "$PUBLISH_DIR/gh/calls.log"
check "publish: nothing is deleted from a new release" absent "delete-asset" "$PUBLISH_DIR/gh/calls.log"

# --- 3. apt log filter ---------------------------------------------------------

# shellcheck source=/dev/null
. "$root/ferrux/lib.sh"
logs=$work/apt
mkdir -p "$logs"
printf 'Hit:1 https://example.invalid ./ InRelease\nW: Invalid value for APT::Architecture-Variants: amd64v3\nReading package lists...\n' > "$logs/runner.log"
printf 'W: Invalid value for APT::Architecture-Variants: amd64v3\nW: Failed to fetch https://example.invalid/x\n' > "$logs/other-warning.log"
printf 'W: Invalid value for APT::Architecture-Variants: amd64v4\n' > "$logs/other-variant.log"
printf 'E: Unable to locate package bash\n' > "$logs/error.log"
check "apt: only the runner's architecture-variant warning passes" apt_clean "$logs/runner.log"
check "apt: another warning fails the check" apt_dirty "$logs/other-warning.log"
check "apt: the same warning with another variant fails the check" apt_dirty "$logs/other-variant.log"
check "apt: an error fails the check" apt_dirty "$logs/error.log"

if ((fails)); then
	echo "$fails release-path check(s) failed"
	exit 1
fi
echo "all release-path checks passed"
