#!/bin/sh
#
# mirror-rank - keep the pacman mirrorlists ordered by measured speed.
#
# What it does:
#   1. reads /etc/pacman.conf and collects every mirrorlist pulled in by an
#      "Include =" line (that is where pacman gets its servers from)
#   2. measures the mirrors of each mirrorlist with rankmirrors(1)
#   3. rewrites the mirrorlist as
#        - reachable mirrors, fastest first
#        - unreachable mirrors, kept as a fallback
#
# The repo name matters. rankmirrors probes "<mirror>/<repo>.db" and, without
# -r, it guesses "core" - a repo Artix does not have (Artix ships system,
# world, galaxy). Probing a database that does not exist reports every mirror
# as unreachable, so the "ranking" ends up being a random shuffle. That is
# why the repo is taken from the pacman.conf section that includes the file.
#
# A mirrorlist is only replaced when all of these hold:
#   - at least MIN_WORKING mirrors answered within TIMEOUT seconds
#   - the new file contains exactly the same set of mirrors as the old one
# The previous version is kept as <mirrorlist>.rankbak.
#
# Usage:
#   mirror-rank                  # uses /etc/pacman.conf
#   PACCONF=/tmp/pacman.conf mirror-rank
#
# Environment:
#   PACCONF     pacman config to read          (default /etc/pacman.conf)
#   TIMEOUT     per-mirror probe timeout, sec  (default 8)
#   MIN_WORKING mirrors needed to accept a list (default 1)

set -u

PATH=/usr/local/bin:/usr/bin:/usr/sbin:/bin:/usr/local/sbin:/sbin
export PATH

PACCONF="${PACCONF:-/etc/pacman.conf}"
TIMEOUT="${TIMEOUT:-8}"
MIN_WORKING="${MIN_WORKING:-1}"

log() {
	printf 'mirror-rank: %s\n' "$*"
}

# Pull the URL out of a "Server = <url>" line, dropping any trailing comment.
# Applied to both the old file and rankmirrors output so the two sets can be
# compared.
server_urls() {
	sed -e 's/^[[:space:]]*[Ss]erver[[:space:]]*=[[:space:]]*//' \
	    -e 's/[[:space:]]*#.*$//' \
	    -e 's/[[:space:]]*$//' |
	grep -E '^[a-zA-Z][a-zA-Z0-9+.-]*://'
}

# Rank one mirrorlist. $1 = path, $2 = space separated repo names.
rank_file() {
	file="$1"
	repos="$2"

	server_urls < "$file" | awk '!seen[$0]++' > "$tmpdir/orig"
	if [ ! -s "$tmpdir/orig" ]; then
		log "$file: no mirror entries, skipped"
		return 0
	fi

	# Try each repo that includes this mirrorlist until one answers. A
	# mirrorlist can be shared by several repos (Artix shares one file
	# between system, world and galaxy) and a mirror may carry some of
	# them but not others.
	: > "$tmpdir/working"
	used_repo=""
	for repo in $repos; do
		if ! rankmirrors -w -m "$TIMEOUT" -r "$repo" "$file" > "$tmpdir/ranked" 2>/dev/null; then
			log "$file: rankmirrors failed for repo $repo"
			continue
		fi
		server_urls < "$tmpdir/ranked" | awk '!seen[$0]++' > "$tmpdir/working"
		n=$(tr -d ' ' < "$tmpdir/working" | grep -c . || true)
		if [ "${n:-0}" -ge "$MIN_WORKING" ]; then
			used_repo="$repo"
			break
		fi
		log "$file: no reachable mirror for repo $repo"
		: > "$tmpdir/working"
	done

	if [ -z "$used_repo" ]; then
		log "$file: left untouched, no reachable mirror found"
		return 0
	fi

	# unreachable = the old mirrors that did not answer
	grep -Fxv -f "$tmpdir/working" "$tmpdir/orig" > "$tmpdir/failed" || true
	n_work=$(tr -d ' ' < "$tmpdir/working" | grep -c . || true)
	n_failed=$(tr -d ' ' < "$tmpdir/failed" | grep -c . || true)

	# Safety net: the rewritten file must hold exactly the same mirrors as
	# the old one. Both lists are sorted and unique, so equal counts mean
	# equal sets.
	cat "$tmpdir/working" "$tmpdir/failed" | sort -u > "$tmpdir/union"
	sort -u "$tmpdir/orig" > "$tmpdir/orig_sorted"
	union_n=$(tr -d ' ' < "$tmpdir/union" | grep -c . || true)
	orig_n=$(tr -d ' ' < "$tmpdir/orig_sorted" | grep -c . || true)
	if [ "${union_n:-0}" -ne "${orig_n:-0}" ]; then
		log "$file: mirror set would change ($union_n vs $orig_n), skipped"
		return 0
	fi

	{
		printf '# Mirrorlist ranked by mirror-rank on %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
		printf '# repo probed: %s - %s reachable, %s unreachable\n' "$used_repo" "$n_work" "$n_failed"
		printf '#\n# --- reachable mirrors, fastest first ---\n'
		sed 's|^|Server = |' "$tmpdir/working"
		printf '#\n# --- unreachable mirrors, kept as fallback ---\n'
		sed 's|^|Server = |' "$tmpdir/failed"
	} > "$tmpdir/new"

	# Replace atomically. The temp file sits next to the target so the
	# rename is atomic, and the old file is kept as a fallback.
	if ! cp -p "$file" "$file.rankbak" 2>/dev/null; then
		log "$file: cannot write backup, skipped"
		return 1
	fi
	tmpfile="$file.mirrank.$$"
	if ! cat "$tmpdir/new" > "$tmpfile" || ! mv -f "$tmpfile" "$file"; then
		rm -f "$tmpfile"
		log "$file: write failed"
		return 1
	fi
	chmod 644 "$file" 2>/dev/null || true

	log "$file: ranked $n_work reachable, $n_failed unreachable (repo $used_repo)"
	return 0
}

main() {
	if ! command -v rankmirrors >/dev/null 2>&1; then
		log "rankmirrors not found - install pacman-contrib"
		return 1
	fi

	if [ ! -r "$PACCONF" ]; then
		log "$PACCONF is not readable"
		return 1
	fi

	tmpdir=$(mktemp -d) || {
		log "cannot create temp dir"
		return 1
	}
	trap 'rm -rf "$tmpdir"' EXIT
	trap 'rm -rf "$tmpdir"; exit 143' HUP INT TERM

	# repo section -> mirrorlist path. Commented out sections and lines are
	# skipped, so the disabled lib32 section does not pull in a mirrorlist.
	awk '
		/^[[:space:]]*#/ { next }
		/^\[[^]]+\][[:space:]]*$/ {
			repo = substr($0, 2, length($0) - 2)
			next
		}
		/^[[:space:]]*[Ii]nclude[[:space:]]*=/ {
			path = $0
			sub(/^[[:space:]]*[Ii]nclude[[:space:]]*=[[:space:]]*/, "", path)
			sub(/[[:space:]]+#.*$/, "", path)
			gsub(/^[[:space:]]+/, "", path)
			gsub(/[[:space:]]+$/, "", path)
			if (path != "") print repo "|" path
		}
	' "$PACCONF" > "$tmpdir/pairs"

	if [ ! -s "$tmpdir/pairs" ]; then
		log "no Include= mirrorlist found in $PACCONF"
		return 0
	fi

	# Expand globs (pacman allows them in Include) and drop dead paths.
	: > "$tmpdir/expanded"
	while IFS='|' read -r repo path; do
		for f in $path; do
			if [ -f "$f" ]; then
				printf '%s|%s\n' "$f" "$repo" >> "$tmpdir/expanded"
			fi
		done
	done < "$tmpdir/pairs"

	# One mirrorlist can be included by several repos. Collect them.
	awk -F'|' '
		{
			if (!($1 in seen)) { order[++n] = $1; seen[$1] = 1; repos[$1] = "" }
			if (index(repos[$1], " " $2 " ") == 0) repos[$1] = repos[$1] " " $2
		}
		END {
			for (i = 1; i <= n; i++) {
				r = repos[order[i]]
				sub(/^ /, "", r)
				print order[i] "|" r
			}
		}
	' "$tmpdir/expanded" > "$tmpdir/map"

	rc=0
	while IFS='|' read -r file repos; do
		rank_file "$file" "$repos" || rc=1
	done < "$tmpdir/map"
	return $rc
}

main "$@"
