#!/usr/bin/env bash
# Lint and end-to-end tests in plain Docker. A "host" container runs gpg-agent and the example's initialize, which
# calls host/start-relay.sh; a "sandbox" container shares its network, so host.docker.internal is the host
# container's loopback.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
FRONTEND=docker/sandbox-kit:3@sha256:fcd2684c83ae7b17dd4b757d8ff1ab207908453cd457e013c21cc574fd6e20cd
IMG=kittest-gpg-agent
temp_dir=$(mktemp -d /tmp/kt.XXXX) && chmod 755 "$temp_dir"
cleanup() {
  docker rm -fv kt-gpg-host kt-gpg-sbx kt-gpg-host2 kt-gpg-sbx2 >/dev/null 2>&1
  docker rmi -f "$IMG" >/dev/null 2>&1
  rm -rf "$temp_dir"
}
trap cleanup EXIT
failed=0
check() {
  if "${@:2}" >"$temp_dir/log" 2>&1; then
    echo "PASS $1"
    [ -z "${VERBOSE:-}" ] || sed 's/^/  /' "$temp_dir/log"
  else
    echo "FAIL $1"
    sed 's/^/  /' "$temp_dir/log"
    failed=1
  fi
}

# Extract the real commands; ${{ ... }} become shell variables or the container paths.
sub() {
  sed -e 's/\${{ kit.args.hostPort }}/$PORT/g; s/\${{ env.args.gpg_port }}/$PORT/g' \
    -e 's#\${{ env.fileDir }}#/env#g; s/\${{ env.args.gpg_home }}/.gnupg-client/g'
}
lc='.capabilities[] | select(.type == "com.docker.sandbox/lifecycle@1") | .config'
startup() { yq "$lc.startup[] | select(.description | test(\"$1\")) | .command | (select(tag == \"!!seq\") | .[-1]) // ." spec.yaml | sub; }
initialize() { yq ".lifecycle.initialize[] | select(.name | test(\"$2\")) | .command" "examples/$1/sbxenv.yaml" | sub; }
yq "$lc.files[] | select(.path == \"/usr/local/share/sbx-gpg-agent/relay.py\") | .content" spec.yaml >"$temp_dir/relay.py"
startup '^Create the GnuPG runtime' >"$temp_dir/rundir.sh"
startup '^Stop local agents' >"$temp_dir/import.sh"
startup '^Relay the gpg-agent' >"$temp_dir/relay.sh"
initialize default '^Relay the gpg-agent' >"$temp_dir/init-default.sh"
initialize client-home "^Relay the client's gpg-agent" >"$temp_dir/init-client.sh"
for file in "$temp_dir"/*; do
  if [ ! -s "$file" ] || grep -q '\${{' "$file"; then echo "FAIL extract $(basename "$file")"; exit 1; fi
done
# Connects to the relay like the kit does and exits 0 only when the gpg-agent greets.
cat >"$temp_dir/probe.py" <<'EOF'
import socket, ssl, sys

try:
    connection = socket.create_connection(('host.docker.internal', int(sys.argv[1])), 5)
    connection.settimeout(5)
    if len(sys.argv) > 2:
        context = ssl.create_default_context(cafile='/mnt/sbx/gpg-agent/server.crt')
        context.check_hostname = False
        context.load_cert_chain(sys.argv[2], sys.argv[3])
        connection = context.wrap_socket(connection)
    connection.sendall(b'GETINFO version\n')
    data = connection.recv(100)
except OSError as error:
    sys.exit(f'refused: {error}')
print(data)
sys.exit(0 if data.startswith(b'OK') else 1)
EOF

check lint docker buildx build -q --build-arg BUILDKIT_SYNTAX=$FRONTEND -f spec.yaml --output type=cacheonly .
docker build -q --load -t $IMG test >/dev/null || exit 1

# The kit is mounted where the examples expect it, next to the env file's folder /env. --init reaps the relays the
# script stops, so pgrep sees no zombies.
run_host() { # name port
  docker run -d --init --name "$1" -e PORT="$2" -e SBX_WORKSPACE=/ws -v /env -v /ws -v "$temp_dir:/t:ro" \
    -v "$PWD:/sbx-kit-gpg-agent:ro" -w /env "$IMG" sleep infinity >/dev/null
}
# A host container with two secret keys; the repository signs with the first one. Runs the example's initialize.
host() { # name port initialize-script
  run_host "$1" "$2"
  docker exec "$1" sh -euc '
    for name in sign other; do
      gpg --batch --quiet --passphrase "" --quick-gen-key "Kit Test $name <$name@example.invalid>" ed25519 sign never
    done
    fpr() { gpg --with-colons -K "$1" | awk -F: "/^fpr/ { print \$10; exit }"; }
    git init -q /ws && git -C /ws config user.signingkey "$(fpr sign@)"
    git -C /ws config user.name "Kit Test" && git -C /ws config user.email sign@example.invalid
    gpg --export --armor other@ >/env/other.asc'
  docker exec "$1" sh "/t/$3" || return 1
  docker exec "$1" sh -c 'for _ in $(seq 50); do nc -z 127.0.0.1 $PORT && exit; sleep 0.1; done; exit 1'
}
# A sandbox container in the host container's network namespace, set up by the kit's startup steps.
sandbox() { # name host port
  docker run -d --name "$1" --network "container:$2" --volumes-from "$2" -e PORT="$3" $IMG sleep infinity >/dev/null
  docker exec -u 0 "$1" sh -euc 'echo "127.0.0.1 host.docker.internal" >>/etc/hosts; mkdir -p /mnt/sbx && ln -s /env/.sbx/gpg-agent /mnt/sbx/gpg-agent
    install -D -m 755 /t/relay.py /usr/local/share/sbx-gpg-agent/relay.py' &&
    docker exec -u 0 "$1" sh /t/rundir.sh && docker exec "$1" sh /t/import.sh
}
relay() {
  docker exec -d "$1" sh /t/relay.sh
  docker exec "$1" sh -c 'for _ in $(seq 50); do [ -S "$(gpgconf --list-dirs agent-socket)" ] && exit; sleep 0.1; done; exit 1'
}

check 'startup: missing pubkey warns, does not fail' docker run --rm -v "$temp_dir:/t:ro" $IMG sh -c '
  sh /t/import.sh 2>err || exit 1
  cat err; grep -q "pubkey.asc is missing" err && [ -z "$(git config --global commit.gpgsign)" ]'

no_signingkey() {
  run_host kt-gpg-host 19870 && docker exec kt-gpg-host sh -c 'git init -q /ws
    sh /t/init-default.sh 2>err; rc=$?; cat err
    [ $rc = 1 ] && [ "$(wc -l <err)" = 1 ] && grep -q "git config user.signingkey" err && ! pgrep socat'
  local rc=$?
  docker rm -fv kt-gpg-host >/dev/null
  return "$rc"
}
check 'script: one-line error without user.signingkey' no_signingkey

check 'default: script exports the key, creates certificates, starts the TLS relay' host kt-gpg-host 19877 init-default.sh
check 'default: host-only files are outside the mounted folder' docker exec kt-gpg-host sh -euc '
  ls /env/.sbx/gpg-agent /env/.sbx/host/gpg-agent
  [ "$(ls /env/.sbx/gpg-agent | xargs)" = "client.crt client.key pubkey.asc server.crt signingkey" ]
  [ "$(ls /env/.sbx/host/gpg-agent | xargs)" = "client.crt server.key" ]'
check 'default: second run with valid certificates keeps them and starts no second socat' docker exec kt-gpg-host sh -euc '
  sums() { cat /env/.sbx/*/gpg-agent/*.crt /env/.sbx/*/gpg-agent/*.key | sha256sum; }
  before=$(sums); sh /t/init-default.sh; sleep 1
  [ "$(sums)" = "$before" ] && echo certificates kept
  pgrep -a socat; [ "$(pgrep -c socat)" = 1 ]'
startup_ok() {
  sandbox kt-gpg-sbx kt-gpg-host 19877 && docker exec kt-gpg-sbx sh -euc '
    key=$(cat /mnt/sbx/gpg-agent/signingkey)
    grep -qx no-autostart ~/.gnupg/gpg.conf
    gpg --with-colons -k "$key" | grep -q "^pub:u:"
    [ "$(git config --global user.signingkey)" = "$key" ]
    [ "$(git config --global commit.gpgsign)" = true ] && [ "$(git config --global tag.gpgsign)" = true ]'
}
check 'startup: key imported with ultimate trust, no-autostart, signing on' startup_ok
relay kt-gpg-sbx
check 'default: commit signed through the relay (G), no private key in sandbox' docker exec -w /ws kt-gpg-sbx sh -euc '
  git commit -q --allow-empty -m signed
  [ "$(git log -1 --format=%G?)" = G ]
  [ -z "$(ls -A ~/.gnupg/private-keys-v1.d 2>/dev/null)" ]'
check 'default: other secret key in ~/.gnupg is usable too' docker exec kt-gpg-sbx sh -c '
  gpg --batch --quiet --import /env/other.asc && echo x | gpg --batch -u other@ --sign >/dev/null'
check 'tls: the sandbox client certificate gets the agent greeting' docker exec kt-gpg-sbx \
  python3 /t/probe.py 19877 /mnt/sbx/gpg-agent/client.crt /mnt/sbx/gpg-agent/client.key
check 'tls: a foreign client certificate is refused (unknown CA)' docker exec kt-gpg-sbx sh -c '
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=foreign \
    -addext basicConstraints=critical,CA:TRUE -keyout /tmp/foreign.key -out /tmp/foreign.crt 2>/dev/null
  python3 /t/probe.py 19877 /tmp/foreign.crt /tmp/foreign.key >/tmp/out 2>&1; rc=$?; cat /tmp/out
  [ $rc != 0 ] && grep -qi "unknown.ca" /tmp/out'
check 'tls: plain TCP is refused' docker exec kt-gpg-sbx sh -c '! python3 /t/probe.py 19877'
# A client certificate that expires in a day makes the rerun renew both certificates and restart the relay.
renew() {
  docker exec kt-gpg-host sh -euc '
  before=$(pgrep socat)
  openssl req -x509 -new -key /env/.sbx/gpg-agent/client.key -days 1 -subj /CN=expiring \
    -addext basicConstraints=critical,CA:TRUE -out /env/.sbx/host/gpg-agent/client.crt 2>/dev/null
  sh /t/init-default.sh
  for _ in $(seq 50); do nc -z 127.0.0.1 $PORT && break; sleep 0.1; done
  after=$(pgrep socat); echo "socat $before -> $after"
  [ "$after" != "$before" ] && [ "$(pgrep -c socat)" = 1 ]
  openssl x509 -checkend 2505600 -noout -in /env/.sbx/gpg-agent/server.crt
  ! openssl x509 -checkend 2678400 -noout -in /env/.sbx/gpg-agent/server.crt
  cmp /env/.sbx/host/gpg-agent/client.crt /env/.sbx/gpg-agent/client.crt' &&
    docker exec -w /ws kt-gpg-sbx sh -euc 'git commit -q --allow-empty -m renewed; [ "$(git log -1 --format=%G?)" = G ]'
}
check 'renewal: expiring certificate is renewed, relay restarted, running sandbox relay signs' renew
docker exec kt-gpg-host pkill socat
check 'relay down: commit fails, no local gpg-agent starts' docker exec -w /ws kt-gpg-sbx sh -c '
  ! git commit -q --allow-empty -m unsigned && ! pgrep gpg-agent'

client_home_ok() {
  host kt-gpg-host2 19878 init-client.sh &&
    docker exec kt-gpg-host2 sh -c '[ "$(ls ~/.gnupg-client/private-keys-v1.d | wc -l)" = 1 ]'
}
check 'client-home: script links only the signing key and starts the TLS relay' client_home_ok
sandbox kt-gpg-sbx2 kt-gpg-host2 19878 >/dev/null 2>&1 && relay kt-gpg-sbx2
check 'client-home: commit signed with the linked key' docker exec -w /ws kt-gpg-sbx2 sh -euc '
  git commit -q --allow-empty -m signed
  [ "$(git log -1 --format=%G?)" = G ] && [ "$(git log -1 --format=%GF)" = "$(cat /mnt/sbx/gpg-agent/signingkey)" ]'
check 'client-home: other secret key is not usable' docker exec kt-gpg-sbx2 sh -c '
  gpg --batch --quiet --import /env/other.asc && ! echo x | gpg --batch -u other@ --sign >/dev/null'

exit $failed
