#!/usr/bin/env bash
# Install-path canary, in 2 steps through the public delivery path (CDN
# included):
#   1. The download check: point a sandboxed apt (no root, no system state) at
#      APT_PUBLIC_URL, run apt-get update, and download each package with
#      apt-get download, so apt itself checks the signature, the indexes and
#      the package hashes.
#   2. The install check, only after every download passed: install-canary.sh
#      groups co-installable amd64 and arch:all packages with apt simulation,
#      then installs each batch in a fresh debian:CODENAME container. Other
#      architectures get the download check only (the runner is amd64). See
#      install-canary.sh for
#      its tunables and its own budget.
# A failure in either step fails this script.
#
#   apt-canary.sh CODENAME[/COMPONENT] ARCH NAME=VERSION...   (component: main)
#   apt-canary.sh --report FILE      rows of "codename name version arch component"
#
# arch:all packages are fetched with an amd64 apt configuration.
#
# The download check owns its whole retry policy (apt's own Acquire::Retries is
# 0, so every try is counted and logged). Its tunables, read from the
# environment (TRIES and DELAY also set the image pulls of install-canary.sh):
#   APT_CANARY_TIMEOUT  apt http/https timeout, seconds, at least 1, connect and data (120)
#   APT_CANARY_TRIES    tries per apt-get command, at least 1 (4)
#   APT_CANARY_DELAY    seconds; the sleep before try n+1 is DELAY*n (30)
#   APT_CANARY_BUDGET   seconds for apt-get and the pauses, at least 1 (600).
#                       A hard limit: apt-get runs under it, and the canary
#                       fails rather than start a pause it cannot finish, so
#                       it fails with its own log inside the job's time limit.
#   APT_CANARY_WARMUP   seconds for all warm-ups together, 0 turns them off
#                       (120); at most 60 for one. Warm-up time does not count
#                       against the budget, so a slow warm-up cannot fail the
#                       canary. The whole run takes at most BUDGET + WARMUP
#                       (plus apt-get's 10 s kill grace).
# Retried: apt-get update on any failure (a stale index right after the CDN
# purge is the known cause), and apt-get download only on a transient network
# error (see transient). Never retried: a 404, a hash or size mismatch, a bad
# signature on download, an unknown version; they fail at once with the log.
# Before the first download try of each package, a curl warm-up fetches the
# URL once and logs HTTP code, time, size and cf-cache-status. It is only a
# diagnostic: it never decides pass or fail.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

require apt-get curl timeout

install_canary=$(dirname "$0")/install-canary.sh
timeout=$(tunable APT_CANARY_TIMEOUT 120 1)
tries=$(tunable APT_CANARY_TRIES 4 1)
delay=$(tunable APT_CANARY_DELAY 30 0)
budget=$(tunable APT_CANARY_BUDGET 600 1)
warmup=$(tunable APT_CANARY_WARMUP 120 0)
warm_spent=0

# left prints the seconds left in the budget. SECONDS counts from the start;
# the warm-ups' time is not part of the budget.
left() { echo $((budget - SECONDS + warm_spent)); }

# bounded LOG CMD... runs CMD with its output in LOG and the rest of the
# budget as a hard limit, and returns CMD's status. It dies when the budget
# is spent, before or during CMD.
bounded() {
	local out=$1 rest rc=0
	shift
	rest=$(left)
	((rest > 0)) || die "the canary budget of ${budget}s is spent"
	timeout -k 10 "$rest" "$@" >"$out" 2>&1 || rc=$?
	((rc != 124 && rc != 137)) || die "the canary budget of ${budget}s is spent; stopped $*: $(cat "$out")"
	return "$rc"
}

# fits_or_die SECONDS MESSAGE dies with MESSAGE when a pause of SECONDS
# before the next try would outlast the budget.
fits_or_die() {
	(($1 < $(left))) || die "$2 (the canary budget of ${budget}s is spent)"
}

# transient LOG succeeds when the apt log shows a network error that can pass
# on its own: a timeout, a connect, resolve or reset failure, or an HTTP 5xx
# (Cloudflare 520-530 included). A 404, a hash or size mismatch and the like
# are not transient.
transient() {
	grep -Eq 'Connection timed out|Could not connect|Connection failed|Temporary failure resolving|Could not resolve|Connection reset|Undetermined Error' "$1" && return 0
	# The reason follows the URL in "E: Failed to fetch URL  REASON" and stands
	# alone on the indented line after "Err:". Only a reason that starts with
	# the status is read, never the Err: header with its version, nor a URL.
	grep -Eq '^5[0-9]{2}([[:space:]]|$)' < <(sed -nE 's/^E: Failed to fetch [^ ]+ +//p; s/^ +//p' "$1")
}

# warm_up DIR OPTS... SPEC logs how the CDN serves the package URL. It never fails.
warm_up() {
	local d=$1 spec=${!#} uri out code time size cache max
	max=$((warmup - warm_spent))
	((max <= 60)) || max=60
	if ((max < 1)); then
		log "canary warm-up $spec: skipped, the warm-up allowance is spent"
		return 0
	fi
	uri=$(cd "$d/download" && apt-get "${@:2:$#-2}" -q --print-uris download "$spec" 2>/dev/null |
		sed -n "s/^'\([^']*\)'.*/\1/p" | head -n 1) || uri=''
	if [[ -z $uri ]]; then
		log "canary warm-up $spec: no URL"
		return 0
	fi
	: >"$d/warm.hdr"
	out=$(curl -sS -o /dev/null --max-time "$max" -D "$d/warm.hdr" \
		-w '%{http_code} %{time_total} %{size_download}' "$uri" 2>"$d/warm.err") || log "canary warm-up curl failed: $(cat "$d/warm.err")"
	read -r code time size <<<"$out" || true
	cache=$(awk -F': *' 'tolower($1) == "cf-cache-status" { gsub(/\r/, "", $2); v = $2 } END { print v }' "$d/warm.hdr") || cache=''
	log "canary warm-up $uri: HTTP ${code:-000}, ${time:-0}s, ${size:-0} bytes, cf-cache-status ${cache:--}"
}

# canary CODENAME[/COMPONENT] ARCH NAME=VERSION...
canary() {
	local arch=$2 codename component=main target
	codename=${1%%/*}
	[[ $1 != */* ]] || component=${1#*/}
	[[ $component =~ ^[a-z0-9]+$ ]] || die "invalid component $component"
	# main is the default and stays out of the messages.
	target=$codename
	[[ $component == main ]] || target+=/$component
	shift 2
	local d opts spec
	d=$(mktemp -d)
	mkdir -p "$d/etc/sources.list.d" "$d/etc/apt.conf.d" "$d/etc/preferences.d" \
		"$d/state/lists/partial" "$d/cache/archives/partial" "$d/download"
	: >"$d/state/status"
	printf 'Types: deb\nURIs: %s/\nSuites: %s\nComponents: %s\nSigned-By: %s\n' \
		"$APT_PUBLIC_URL" "$codename" "$component" "$APT_KEYRING" >"$d/etc/sources.list.d/canary.sources"
	opts=(-o "Dir::Etc=$d/etc" -o Dir::Etc::sourcelist=/dev/null
		-o "Dir::Etc::sourceparts=$d/etc/sources.list.d" -o "Dir::State=$d/state"
		-o "Dir::State::status=$d/state/status" -o "Dir::Cache=$d/cache"
		-o Debug::NoLocking=1 -o "APT::Architecture=$arch" -o "APT::Architectures::=$arch"
		-o "APT::Sandbox::User=$(id -un)"
		-o Acquire::Retries=0 -o "Acquire::http::Timeout=$timeout" -o "Acquire::https::Timeout=$timeout")
	local try=1 first pause t0
	while :; do
		if bounded "$d/update.log" apt-get "${opts[@]}" -q update && ! grep -q '^[WE]:' "$d/update.log"; then
			break
		fi
		((try < tries)) || die "apt-get update of $target/$arch failed (try $try of $tries): $(cat "$d/update.log")"
		first=$(grep -m1 '^[WE]:' "$d/update.log" || tail -n 1 "$d/update.log")
		pause=$((delay * try))
		fits_or_die "$pause" "apt-get update of $target/$arch failed (try $try of $tries): $(cat "$d/update.log")"
		log "canary: apt-get update of $target/$arch failed (try $try of $tries): $first; retrying in ${pause}s"
		sleep "$pause"
		try=$((try + 1))
	done
	for spec in "$@"; do
		t0=$SECONDS
		warm_up "$d" "${opts[@]}" "$spec" || true
		warm_spent=$((warm_spent + SECONDS - t0))
		try=1
		while :; do
			if bounded "$d/download.log" env -C "$d/download" apt-get "${opts[@]}" -q download "$spec"; then
				break
			fi
			if ! transient "$d/download.log" || ((try >= tries)); then
				die "apt-get download $spec from $target/$arch failed (try $try of $tries): $(cat "$d/download.log")"
			fi
			first=$(grep -m1 '^E:' "$d/download.log" || tail -n 1 "$d/download.log")
			pause=$((delay * try))
			fits_or_die "$pause" "apt-get download $spec from $target/$arch failed (try $try of $tries): $(cat "$d/download.log")"
			log "canary: apt-get download $spec from $target/$arch failed (try $try of $tries): $first; retrying in ${pause}s"
			sleep "$pause"
			try=$((try + 1))
		done
	done
	rm -rf -- "$d"
	log "canary $target/$arch: $*"
}

if [[ ${1:-} == --report ]]; then
	[[ -f ${2:-} ]] || die "usage: apt-canary.sh --report FILE"
	# One apt configuration per codename, component and architecture. Rows
	# without a fifth column are main.
	while read -r codename component arch; do
		mapfile -t specs < <(awk -F'\t' -v c="$codename" -v k="$component" -v a="$arch" \
			'$1 == c && ($5 == "" ? "main" : $5) == k && ($4 == a || ($4 == "all" && a == "amd64")) { print $2 "=" $3 }' "$2" | sort -u)
		canary "$codename/$component" "$arch" "${specs[@]}"
	done < <(awk -F'\t' '{ print $1, ($5 == "" ? "main" : $5), ($4 == "all" ? "amd64" : $4) }' "$2" | sort -u)
	# Every download passed: install what the runner can install.
	exec "$install_canary" --report "$2"
fi

(($# >= 3)) || die "usage: apt-canary.sh CODENAME[/COMPONENT] ARCH NAME=VERSION... | --report FILE"
canary "$@"
if [[ $2 == amd64 ]]; then
	exec "$install_canary" "$1" "${@:3}"
fi
target=${1%%/*}
[[ $1 != */* || ${1#*/} == main ]] || target+=/${1#*/}
log "install canary $target/$2: not installed, the runner is amd64 (download check only)"
