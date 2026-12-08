#!/usr/bin/env bash
# Local end-to-end test in a real sandbox (agent shell). The signing key lives in a temporary GNUPGHOME on the host,
# and the default example's real initialize runs host/start-relay.sh, which serves the gpg-agent extra socket over
# TLS on 127.0.0.1:19877. ~/.gnupg is not touched.
set -uo pipefail
command -v sbx >/dev/null || { echo "SKIP sbx not installed"; exit 0; }
cd "$(dirname "$0")/.." || exit
KIT=$(pwd -P)
PORT=19877
NAME=kittest-gpg-$$
temp_dir=$(cd "$(mktemp -d /tmp/kt.XXXX)" && pwd -P)
export GNUPGHOME=$temp_dir/g
ENV=$temp_dir/ws/sbxenv.yaml
cleanup() {
  sbx env rm --force --name "$NAME" "$ENV" >/dev/null 2>&1
  pkill -f "OPENSSL-LISTEN:$PORT,"
  gpgconf --kill gpg-agent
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

! nc -z 127.0.0.1 $PORT 2>/dev/null || { echo "FAIL port $PORT is in use"; exit 1; }
install -d -m 700 "$GNUPGHOME"
gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
  --quick-gen-key 'Kit Test <sign@example.invalid>' ed25519 sign never || exit 1
key=$(gpg --with-colons -k sign@ 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')

git init -q "$temp_dir/ws" && git -C "$temp_dir/ws" config user.signingkey "$key"
git -C "$temp_dir/ws" config user.name "Kit Test" && git -C "$temp_dir/ws" config user.email sign@example.invalid
# GNUPGHOME is set in the command because sbx may not pass its environment to initialize.
KIT=$KIT PORT=$PORT yq '.agent = "shell" | .kits[0].source = strenv(KIT) | .args.gpg_port.default = strenv(PORT)
  | .lifecycle.initialize[0].command |= "GNUPGHOME=" + strenv(GNUPGHOME) + " " + sub("\.\./sbx-kit-gpg-agent"; strenv(KIT))' \
  examples/default/sbxenv.yaml >"$ENV"

check 'sbx env run with the default example' sbx env run --detach --force --name $NAME "$ENV"
check 'host script wrote the sandbox files and started the TLS relay' sh -c "
  ls '$temp_dir/ws/.sbx/gpg-agent' && nc -z 127.0.0.1 $PORT && pgrep -fl 'OPENSSL-LISTEN:$PORT,'"
check 'every startup step ok, public key found' sbx exec $NAME sh -c 'log=/var/log/sbx-kit-startup.log; cat $log
  [ "$(grep -c "^ok " $log)" = "$(grep -c "^> " $log)" ] && ! grep -q "is missing" $log'
check 'commit in the sandbox is signed (G)' sbx exec -w "$temp_dir/ws" $NAME sh -euc '
  git commit -q --allow-empty -m "signed in sandbox"
  git log -1 --show-signature
  [ "$(git log -1 --format=%G?)" = G ]'
check 'plain TCP from the sandbox gets no agent greeting' sbx exec $NAME python3 -c "
import socket, sys
connection = socket.create_connection(('host.docker.internal', $PORT), 5)
connection.settimeout(5)
try:
    connection.sendall(b'GETINFO version\n')
    data = connection.recv(100)
except OSError as error:
    sys.exit(print(f'refused: {error}'))
print(data); sys.exit(1 if data.startswith(b'OK') else 0)"
exit $failed
