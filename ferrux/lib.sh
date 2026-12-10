# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash
# Helpers shared by the ferrux/*.sh scripts (sourced).

# deb_control DEB: prints the deb's control file. Uses ar + tar rather than
# the host's dpkg-deb, which rejects Termux architecture names (x86_64).
deb_control() {
	local member tmp
	member=$(ar t "$1" | grep -m1 '^control\.tar')
	tmp=$(mktemp)
	ar p "$1" "$member" > "$tmp"
	tar -xOf "$tmp" ./control 2> /dev/null || tar -xOf "$tmp" control
	rm -f "$tmp"
}

# deb_fields DEB: prints "<Package> <Version> <Architecture>". The value is
# everything after the first colon of the field: an epoch version such as
# "1:2026.10.20" must stay whole, or restored debs get the wrong name and are
# rebuilt although they are published.
deb_fields() {
	deb_control "$1" | awk '
		/^Package:/ { sub(/^Package: */, ""); p = $0 }
		/^Version:/ { sub(/^Version: */, ""); v = $0 }
		/^Architecture:/ { sub(/^Architecture: */, ""); a = $0 }
		END { print p, v, a }'
}

# gh_release_assets TAG REPO: prints "NAME DIGEST" for each asset of the release
# (DIGEST is "-" when gh reports none). Exit status: 0 listed; 1 the release does
# not exist (gh prints "release not found"); 2 any other failure. Callers must
# stop on 2. A failed read is never an empty release: that would restore nothing
# and then delete every live asset.
gh_release_assets() {
	local tag=$1 repo=$2 out err rc=0
	out=$(mktemp)
	err=$(mktemp)
	gh release view "$tag" -R "$repo" --json assets \
		--jq '.assets[] | .name + " " + (.digest // "-")' > "$out" 2> "$err" || rc=$?
	if ((rc == 0)); then
		cat "$out"
	elif grep -q 'release not found' "$err"; then
		rc=1
	else
		cat "$err" >&2
		rc=2
	fi
	rm -f "$out" "$err"
	return "$rc"
}

# apt_unexpected_lines LOG: prints the W:, E: and Err: lines of an apt log, except
# the one warning the hosted runner image prints (APT::Architecture-Variants).
# Nothing printed means the log is clean. Any other warning or error counts.
apt_unexpected_lines() {
	grep -E '^(W|E|Err):' "$1" | grep -vxF 'W: Invalid value for APT::Architecture-Variants: amd64v3' || true
}

# deb_check_control DEB: fails if the control file is not valid deb822
# (e.g. a multi-line description without leading spaces), which would
# corrupt the Packages index for every client.
deb_check_control() {
	local bad
	bad=$(deb_control "$1" | grep -nvE '^([A-Za-z0-9][A-Za-z0-9-]*:|[ \t]|$)' || true)
	if [[ -n "$bad" ]]; then
		echo "::error::invalid control file in $(basename "$1"): $bad" >&2
		return 1
	fi
}
