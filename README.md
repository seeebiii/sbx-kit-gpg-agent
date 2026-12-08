# sbx-kit-gpg-agent

A [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (sbx) kit that signs git commits in a sandbox with the
[GnuPG](https://gnupg.org/) gpg-agent on your host. The private key and the passphrase prompt stay on the host. The
sandbox gets only the public key and a TLS relay to the agent's restricted extra socket.

## Why

sbx forwards your SSH agent but not your gpg-agent, so a sandbox can't sign with your GPG key. That matters when your
commits must carry that key, for example because your company requires it. If you can choose, SSH signing is simpler
(see [Alternatives](#alternatives)).

The relay runs on a port on your host, which any sandbox can reach when the network policy allows it. sbx does not yet
support the `host-port@1` capability that would limit the port to one sandbox
([docker/sbx-releases#968](https://github.com/docker/sbx-releases/issues/968)), so the relay uses mutual TLS instead.

## How it works

| Where | What |
|---|---|
| Host, on every `sbx env run` | `lifecycle.initialize` in your own `sbxenv.yaml` has to export the public key of `git config user.signingkey` into `.sbx/gpg-agent/`, prepare the TLS certificates, and start [`socat`](http://www.dest-unreach.org/socat/), which serves the agent's extra socket over mutual TLS on `127.0.0.1:<port>`. [Setup](#setup) shows how. |
| Sandbox start | The kit imports the public key from `/mnt/sbx/gpg-agent/`, turns on commit and tag signing, and relays the sandbox's gpg-agent socket over TLS to `host.docker.internal:<port>`. |
| Crosses into the sandbox | The public key, its ID, the server certificate, and the sandbox's client certificate and key; signing requests go back over the relay |
| Stays on the host | The private key, the passphrase prompt and the relay's server key |

The setup uses two folders next to `sbxenv.yaml`:

| Folder | Mounted | Contents |
|---|---|---|
| `.sbx/gpg-agent/` | Yes, read-only at `/mnt/sbx/gpg-agent` | What the sandbox needs: the public key, its ID, the server certificate and the sandbox's client certificate and key |
| `.sbx/host/gpg-agent/` | No, host only | The relay's TLS server key and the client certificate socat checks against |

The kit sets `user.signingkey`, `commit.gpgsign` and `tag.gpgsign` in the sandbox's global git config, so every
repository in the sandbox signs unless its own config says otherwise.

The certificates are valid for 30 days. The helper script renews them on `sbx env run` when they expire within 7 days
and restarts this setup's relay. The sandbox reads the certificates again for each connection, so a running sandbox
uses the new ones without a restart.

## Setup

1. Clone this repository next to your project, so the examples find its helper script as
   `../sbx-kit-gpg-agent/host/start-relay.sh`:

   ```sh
   git clone https://github.com/seeebiii/sbx-kit-gpg-agent.git
   ```

   We recommend the helper script only to keep your `sbxenv.yaml` small and simple. A clone is the easiest way to get
   it and to track updates. You can also copy the script's content into a script file of your own without cloning
   the repository, or put the commands into `sbxenv.yaml` (see [Without the script](#without-the-script)).
2. Set the signing key in your repository: `git config user.signingkey <key ID>`.
3. Pick the example that fits and copy its parts into your `sbxenv.yaml`.
4. Add `.sbx/` to your `.gitignore`. It holds the sandbox's client key.

| Your setup | Example |
|---|---|
| Your signing key is in `~/.gnupg` | [`examples/default`](examples/default/sbxenv.yaml) |
| One key per client: the sandbox may use only that client's key | [`examples/client-home`](examples/client-home/sbxenv.yaml) |

Each example has one `initialize` step that calls the script:

```sh
host/start-relay.sh <port> [--home <GnuPG home relative to $HOME, e.g. .gnupg-client>]
```

The script runs in the folder of `sbxenv.yaml`. It writes the files the sandbox needs to `.sbx/gpg-agent/`.
The kit reads them from `/mnt/sbx/gpg-agent`, so your `sbxenv.yaml` mounts that folder:

```yaml
additionalWorkspaces:
  - path: "${{ env.fileDir }}/.sbx/gpg-agent"
    target: /mnt/sbx/gpg-agent
    readOnly: true
```

The script keeps the files only the host needs in `.sbx/host/gpg-agent/`, which is not mounted. You can run the
script again at any time. It keeps the certificates, unless they expire within 7 days, and starts no second relay if
the port already listens.

Use "one key per client" (`--home`) when `~/.gnupg` holds more than one secret key (`gpg -K`). With the default
example, the sandbox can sign with each of them and decrypt with their encryption keys. With `--home`, the script
creates a separate GnuPG home, such as `~/.gnupg-<client>`, and links only the primary key's file from `~/.gnupg` into
it. It exports no private key and leaves `~/.gnupg` unchanged. For keys made with
[GitHub's guide](https://docs.github.com/en/authentication/managing-commit-signature-verification/generating-a-new-gpg-key)
the primary key is the signing key. If you sign with a separate subkey, link that subkey's keygrip instead
(`gpg -K --with-keygrip`). Each GnuPG home needs its own relay port.

## Without the script

The script only runs commands you can put into `initialize` yourself. This is the default example without it, with
port `9876`:

```yaml
lifecycle:
  initialize:
    - name: Relay the gpg-agent to the sandbox over TLS
      command: |
        key="$(git -C "$SBX_WORKSPACE" config user.signingkey)"
        sandbox_dir=$PWD/.sbx/gpg-agent
        host_dir=$PWD/.sbx/host/gpg-agent
        mkdir -p $sandbox_dir $host_dir
        gpg --export --armor "$key" > $sandbox_dir/pubkey.asc
        echo "$key" > $sandbox_dir/signingkey
        if ! openssl x509 -checkend 604800 -noout -in $sandbox_dir/server.crt >/dev/null 2>&1; then
          cert() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=$1" -addext basicConstraints=critical,CA:TRUE -keyout "$2" -out "$3" 2>/dev/null; }
          cert relay $host_dir/server.key $sandbox_dir/server.crt
          cert sandbox $sandbox_dir/client.key $host_dir/client.crt
          cp $host_dir/client.crt $sandbox_dir/
          if pkill -f OPENSSL-LISTEN:9876,; then sleep 1; fi
        fi
        gpgconf --launch gpg-agent
        if ! nc -z 127.0.0.1 9876; then
          nohup socat OPENSSL-LISTEN:9876,bind=127.0.0.1,fork,reuseaddr,cert=$sandbox_dir/server.crt,key=$host_dir/server.key,cafile=$host_dir/client.crt,verify=1 \
            UNIX-CONNECT:"$(gpgconf --list-dirs agent-extra-socket)" >/dev/null 2>&1 </dev/null &
        fi
```

The certificates need `basicConstraints=critical,CA:TRUE`, because the sandbox pins the self-signed server
certificate as its CA, and Python rejects a CA certificate without it. When the certificates are renewed, the running
relay has to be restarted, because socat reads them only when it starts.

## Using the kit

The examples use a local clone next to your project (`source: ../sbx-kit-gpg-agent`). You can also let sbx fetch the
kit, pinned to a release:

```yaml
kits:
  - source: git+https://github.com/seeebiii/sbx-kit-gpg-agent?ref=v1.0.0
```

The helper script still has to be on your disk. Keep a clone of the same release, or copy `host/start-relay.sh` into
your project and adjust the path in `initialize`.

## Requirements

- Host: macOS or Linux. Windows is not supported: Gpg4win's extra socket is not a Unix socket, so `socat` can't
  connect to it.
- Host tools: [sbx](https://docs.docker.com/ai/sandboxes/install/) 0.55 or later, `git`, [GnuPG](https://gnupg.org/)
  2.1 or later, [`socat`](http://www.dest-unreach.org/socat/) with OpenSSL support, `nc` and `openssl` (macOS:
  `brew install socat`, `nc` and `openssl` come with the system; Debian/Ubuntu: `apt install socat netcat-openbsd
  openssl`).
- A graphical pinentry, such as [pinentry-mac](https://github.com/GPGTools/pinentry) or `pinentry-gnome3`, set in
  `gpg-agent.conf`. A terminal pinentry can't prompt for requests that come through the relay.
- The repository sets `git config user.signingkey`.
- Sandbox image: `gpg`, `git`, `python3`, and a user with uid 1000, as in the sbx agent images.

## Kit arguments

| Argument | Default | Meaning |
|---|---|---|
| `hostPort` | `9876` | Host port the `socat` relay listens on |

## Check that it works

On the host, `nc -z 127.0.0.1 9876` succeeds. In the sandbox:

```sh
echo test | gpg --clearsign         # may ask for the passphrase on the host
git commit --allow-empty -m test && git log --show-signature -1
```

## Troubleshooting

- `no signing key`: the script found no `git config user.signingkey` in the repository. Set it there.
- The relay keeps running after the sandbox stops and ends when you log out or reboot. `sbx env run` starts it
  again, and `pkill -f "OPENSSL-LISTEN:9876,"` stops it.
- The script only checks that something listens on the port. If you change the GnuPG home of a port, or the relay
  still runs without TLS from an older version, stop the old relay first.
- Signing fails and `/var/log/sbx-kit-startup.log` in the sandbox shows a certificate error: the certificates expired,
  because `sbx env run` did not run for 30 days. Run it again; it renews them.
- New certificates before they expire: delete `.sbx/host/gpg-agent/server.key` and run `sbx env run` again. The script
  creates new ones and restarts the relay.
- `Inappropriate ioctl for device` when signing: the host's gpg-agent has no graphical pinentry. Set one in
  `gpg-agent.conf` and run `gpgconf --reload gpg-agent`.

## Security

- If the env file with this kit lies inside the project, as in the examples, the sandbox also sees
  `.sbx/host/gpg-agent/` through the workspace mount: the relay's TLS server key. That gives the sandbox nothing
  beyond its own setup. To keep these files out of the sandbox, put the kit's parts in a shared env file in the folder
  above your projects and start the project with `sbx env run ../base.sbxenv.yaml .`.
- Through the relay, only the sandbox that holds this setup's TLS client certificate from `.sbx/gpg-agent/` can reach
  the agent. The relay uses mutual TLS, and only the sandbox of this `sbxenv.yaml` mounts that folder. Other
  sandboxes may reach the port, for example with an allow-all network policy, but socat refuses their TLS handshake.
  Processes on your host can reach the port too. Those of your own user can read the client certificate, but they can
  use your gpg-agent directly anyway.
- That sandbox can ask the agent to sign data with the keys in the GnuPG home, for example commits in your name. With
  the default home it can also decrypt data encrypted to your encryption subkeys. It can't read or export a private
  key: the relay connects to gpg-agent's extra socket, which refuses exporting, importing and deleting keys and
  changing passphrases.
- The agent does this without asking only while it has the key's passphrase cached. Otherwise it asks for the
  passphrase with pinentry on your host, and you can cancel. gpg-agent keeps a separate cache for the extra socket, so
  typing the passphrase for a local `gpg` on the host does not unlock the key for the sandbox. A cache entry lasts 600
  seconds after its last use and at most 7200 seconds (`default-cache-ttl` and `max-cache-ttl` in `gpg-agent.conf`).
  A key without a passphrase signs without any prompt.
- To limit this, use "one key per client" (`--home`): its home holds only the signing key and no encryption key. Set
  shorter cache times in `gpg-agent.conf`, for example `default-cache-ttl 60`. Review the signed commits before you
  push them, and protect the branches that matter on your git server.
- The certificates are self-signed and valid for 30 days. Each `sbxenv.yaml` folder has its own.

## Git over SSH

Commits signed with GPG usually go along with git over SSH. By default the kit assumes sbx's standard SSH agent
forwarding, which forwards all keys loaded in your host's agent to every sandbox.
[`sbx-kit-scoped-ssh-agent`](https://github.com/seeebiii/sbx-kit-scoped-ssh-agent) gives each sandbox its own agent with
only the keys it needs. This kit works with either.

## Alternatives

- SSH signing (`git config gpg.format ssh`) uses the SSH key sbx already forwards and needs neither a relay nor a
  port. Docker's [`sbx/git-ssh-sign`](https://hub.docker.com/r/sbx/git-ssh-sign) kit sets it up, and GitHub
  [verifies SSH signatures](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification#ssh-commit-signature-verification)
  as well.

## Tests

`./test/run.sh` runs in CI and locally. It needs Docker with buildx and
[yq](https://github.com/mikefarah/yq). It lints `spec.yaml` with the kit frontend (`docker/sandbox-kit:3`, pinned by
digest), then runs end-to-end tests in plain Docker with the real commands from `spec.yaml` and the examples: a "host"
container runs gpg-agent and the example's `initialize`, which calls `host/start-relay.sh`, and a "sandbox" container
in its network runs the kit's startup steps and the relay. It checks the script's error without a signing key, the
files the script writes, that a second run keeps the certificates and starts no second relay, the startup settings, a
missing public key, a signed commit through the relay, that a foreign client certificate and plain TCP are refused,
that an expiring certificate is renewed and the relay restarts while the running sandbox relay keeps signing, a commit
with the relay down, and that the client-home example lets the sandbox use only the signing key.

`./test/e2e-sbx.sh` runs locally only and skips without sbx. It creates a test key in a temporary `GNUPGHOME`, then a
sandbox with agent `shell` from the default example, whose `initialize` runs the host script with a TLS relay on
`127.0.0.1:19877`. It checks the startup log, makes a signed commit in the sandbox and checks that plain TCP gets no
answer from the agent. It leaves `~/.gnupg` alone and removes the sandbox, the relay and the agent afterwards.

Set `VERBOSE=1` to see the output of passing checks.

## License

[MIT](LICENSE)
