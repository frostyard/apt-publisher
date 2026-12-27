#!/usr/bin/env bash
# Exercise the real install guest against a signed APT repo on loopback.
# Requires a working Linux Docker daemon; CI must not skip this test.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "not ok - $*" >&2; exit 1; }
for tool in aptly docker dpkg-deb gpg gpgconf jq python3; do
	command -v "$tool" >/dev/null || fail "$tool is required"
done

tmp=$(mktemp -d)
http_pid=''
export GNUPGHOME=$tmp/gnupg
cleanup() {
	if [[ -n $http_pid ]]; then
		kill "$http_pid" 2>/dev/null || true
		wait "$http_pid" 2>/dev/null || true
	fi
	gpgconf --kill gpg-agent 2>/dev/null || true
	rm -rf -- "$tmp"
}
trap cleanup EXIT
mkdir -m 700 "$GNUPGHOME"
key='Install canary test <test@invalid>'
gpg -q --batch --passphrase '' --quick-gen-key "$key" ed25519 sign never
gpg --export "$key" >"$tmp/key.gpg"

# Publish multiple versions so the requested version is not the APT candidate.
package=frostyard-canary-fixture
good=$package=1.0-1
other=$package=1.5-1
bad=$package=2.0-1
mkdeb() {
	local version=$1 body=$2 src=$tmp/deb-$1
	mkdir -p "$src/DEBIAN"
	printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: test <test@invalid>\nDescription: install canary fixture\n' \
		"$package" "$version" >"$src/DEBIAN/control"
	printf '#!/bin/sh\n%s\n' "$body" >"$src/DEBIAN/postinst"
	chmod 0755 "$src/DEBIAN/postinst"
	dpkg-deb --root-owner-group -b "$src" "$tmp/${package}_${version}_all.deb" >/dev/null
}
mkdeb "${good#*=}" 'echo "fixture: good postinst ran"'
mkdeb "${other#*=}" 'exit 0'
mkdeb "${bad#*=}" 'exit 42'

jq -n --arg root "$tmp/aptly" '{rootDir: $root}' >"$tmp/aptly.conf"
aptly_local() { aptly -config="$tmp/aptly.conf" "$@"; }
aptly_local repo create fixture
aptly_local repo add fixture "$tmp"/*.deb
aptly_local publish repo -batch -distribution=trixie -component=main -architectures=amd64 -skip-contents fixture

python3 -u - "$tmp/aptly/public" >"$tmp/port" <<'PY' &
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import sys

handler = partial(SimpleHTTPRequestHandler, directory=sys.argv[1])
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    print(server.server_port)
    server.serve_forever()
PY
http_pid=$!
for _ in {1..50}; do
	[[ ! -s $tmp/port ]] || break
	sleep 0.1
done
[[ -s $tmp/port ]] || fail 'test APT repo did not start'

# Only the test runtime shares the host network so the guest can reach the
# loopback repo. Forward the packaged bash -c payload unchanged. Record
# output even on success (the canary normally only shows the log on error).
cat >"$tmp/docker-loopback" <<'EOF_RUNTIME'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == run ]]; then
	shift
	docker run --network=host "$@" 2>&1 | tee "$GUEST_LOG"
else
	exec docker "$@"
fi
EOF_RUNTIME
chmod +x "$tmp/docker-loopback"
export GUEST_LOG=$tmp/guest.log
export APT_CANARY_RUNTIME=$tmp/docker-loopback APT_CANARY_IMAGE=docker.io/library/debian
export APT_CANARY_TRIES=2 APT_CANARY_DELAY=2 APT_CANARY_INSTALL_BUDGET=120
read -r port <"$tmp/port"
export APT_PUBLIC_URL="http://127.0.0.1:$port" APT_KEYRING=$tmp/key.gpg

canary() {
	: >"$GUEST_LOG"
	"$ROOT/scripts/install-canary.sh" trixie "$@"
}

canary "$good" || fail "canary did not install $good"
if ! grep -Fq 'fixture: good postinst ran' "$GUEST_LOG"; then
	cat "$GUEST_LOG" >&2
	fail "$good did not run its postinst"
fi

# For two pins of the same package, APT installs the last one successfully.
# The guest must still reject the batch because the first pin was not met.
if canary "$good" "$other" >"$tmp/wrong.log" 2>&1; then
	fail "canary accepted $other instead of $good"
fi
if ! grep -Fxq "error: $package is not installed at ${good#*=} (dpkg-query: ii  ${other#*=})" "$GUEST_LOG"; then
	cat "$tmp/wrong.log" >&2
	fail 'canary failed without detecting the wrong installed version'
fi

if canary "$bad" >"$tmp/bad.log" 2>&1; then
	fail "canary accepted $bad despite its broken postinst"
fi
if ! grep -Fq 'post-installation script subprocess returned error exit status 42' "$GUEST_LOG"; then
	cat "$tmp/bad.log" >&2
	fail 'canary failed without reaching the broken postinst'
fi
echo 'ok - canary installs the exact version and rejects a broken postinst'
