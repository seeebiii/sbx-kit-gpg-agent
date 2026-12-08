#!/bin/sh
# Starts the TLS relay to the host's gpg-agent for one sbx environment. lifecycle.initialize runs it in the folder of
# the env file; it writes the files the sandbox needs to .sbx/gpg-agent and its own to .sbx/host/gpg-agent.
# Usage: start-relay.sh <port> [--home <GnuPG home relative to $HOME, e.g. .gnupg-client>]
set -eu
usage() { echo "usage: start-relay.sh <port> [--home <GnuPG home relative to \$HOME>]" >&2; exit 2; }
[ $# = 1 ] || [ $# = 3 ] || usage
port=$1
[ $# = 1 ] || { [ "$2" = --home ] || usage; home=$3; }

key=$(git -C "${SBX_WORKSPACE:-.}" config user.signingkey) ||
  { echo "start-relay.sh: no signing key; run git config user.signingkey <key ID> in the repository" >&2; exit 1; }

if [ -n "${home:-}" ]; then
  # Only the signing key's private key file is linked, so the agent of this home can use no other key.
  source_home=${GNUPGHOME:-$HOME/.gnupg}
  export GNUPGHOME="$HOME/$home"
  mkdir -p "$GNUPGHOME/private-keys-v1.d" && chmod 700 "$GNUPGHOME"
  [ ! -f "$source_home/gpg-agent.conf" ] || cp "$source_home/gpg-agent.conf" "$GNUPGHOME/"
  gpg --homedir "$source_home" --export "$key" | gpg --batch --quiet --import
  keygrip=$(gpg --homedir "$source_home" --with-colons --with-keygrip -K "$key" | awk -F: '/^grp/ { print $10; exit }')
  ln -sf "$source_home/private-keys-v1.d/$keygrip.key" "$GNUPGHOME/private-keys-v1.d/"
fi

sandbox_dir=$PWD/.sbx/gpg-agent
host_dir=$PWD/.sbx/host/gpg-agent
mkdir -p "$sandbox_dir" "$host_dir"
gpg --export --armor "$key" >"$sandbox_dir/pubkey.asc"
echo "$key" >"$sandbox_dir/signingkey"

# Renew the certificates when they are missing or expire within 7 days, and restart this port's relay, which keeps
# serving the old ones otherwise.
valid_for_a_week() { openssl x509 -checkend 604800 -noout -in "$1" >/dev/null 2>&1; }
if [ ! -f "$host_dir/server.key" ] || [ ! -f "$sandbox_dir/client.key" ] ||
  ! valid_for_a_week "$sandbox_dir/server.crt" || ! valid_for_a_week "$host_dir/client.crt"; then
  cert() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=$1" \
      -addext basicConstraints=critical,CA:TRUE -keyout "$2" -out "$3" 2>/dev/null
  }
  cert gpg-agent-relay "$host_dir/server.key" "$sandbox_dir/server.crt"
  cert gpg-agent-sandbox "$sandbox_dir/client.key" "$host_dir/client.crt"
  cp "$host_dir/client.crt" "$sandbox_dir/client.crt"
  chmod 600 "$host_dir/server.key" "$sandbox_dir/client.key"
  if pkill -f "OPENSSL-LISTEN:$port,"; then sleep 1; fi
fi

gpgconf --launch gpg-agent
if ! nc -z 127.0.0.1 "$port" >/dev/null 2>&1; then
  nohup socat "OPENSSL-LISTEN:$port,bind=127.0.0.1,fork,reuseaddr,cert=$sandbox_dir/server.crt,key=$host_dir/server.key,cafile=$host_dir/client.crt,verify=1" \
    UNIX-CONNECT:"$(gpgconf --list-dirs agent-extra-socket)" >/dev/null 2>&1 </dev/null &
fi
