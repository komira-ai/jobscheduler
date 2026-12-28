# Install

The lease server, the `js` client and the agent are Rust binaries built by the repository's release workflow. The agent is also a
Debian package, for x86_64 and arm64, which the release publishes to the apt repository at `https://packages.komira.ai/apt`. The
lease server is also a container image for x86_64 and arm64 Linux. The agent is also a signed macOS installer package, which the
release publishes under `https://packages.komira.ai/pkg/jobscheduler` for hostkeeper to install on a Mac. There is no container
image of the agent or the client. The Linux binaries are static (musl, x86_64 and arm64); the macOS ones are for Apple silicon and
are not codesigned or notarized. There is no lease server for macOS.

> **The agent's Debian package goes to the suite `testing` first.** The release attests each package, puts it in `testing`,
> installs it from there in a clean container on both architectures, and only then lists the same bytes in `stable`. A release
> whose apt settings are not set publishes no package and passes. The macOS installer package of the agent, in
> `packaging/js-agent-macos`, is built and signed by its own workflow, and the release uploads it once it is built and signed,
> without waiting for the macOS tests. A host gets the agent from the package or from the release archive and the unit in
> `packaging/js-agent`, as the steps below say.

## Take the archives

State: works today.

Every push to `main` that changes code that ships is released as the next version once it has built and its unit tests have
passed. A [release](https://github.com/komira-ai/jobscheduler/releases) for version `X.Y.Z` carries:

| Archive | Holds |
| --- | --- |
| `js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-lease-server-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the lease server |
| `js-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-X.Y.Z-aarch64-unknown-linux-musl.tar.gz`, `js-X.Y.Z-aarch64-apple-darwin.tar.gz` | the client |
| `js-X.Y.Z-linux-x86_64.tar.gz` | the client built from Mojo, to try beside the Rust one above: the launcher `bin/js`, the program and the libraries it needs under `lib/`; it needs glibc 2.34 or newer and an x86-64-v3 CPU ([release.md](release.md)) |
| `js-agent-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-agent-X.Y.Z-aarch64-unknown-linux-musl.tar.gz`, `js-agent-X.Y.Z-aarch64-apple-darwin.tar.gz` | the agent |
| `js-bundle-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-bundle-X.Y.Z-aarch64-unknown-linux-musl.tar.gz`, `js-bundle-X.Y.Z-aarch64-apple-darwin.tar.gz` | the tool that packs, prints, verifies and pushes darwin bundles |
| `js-mdm-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-mdm-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the MDM that enrolls Macs as compute hosts, set up on one Linux host |
| `js-agent_X.Y.Z_amd64.deb`, `js-agent_X.Y.Z_arm64.deb` | the agent as a Debian package, the amd64 one with the VM files (`js-vmm`, Firecracker and the guest image), each with the bundle of its attestation (`.deb.sigstore.json`) |
| `js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar`, `js-lease-server-X.Y.Z-aarch64-unknown-linux-musl.oci.tar` | the lease server as a container image, named by its digest only, each with the bundle of its attestation (`.oci.tar.sigstore.json`) |
| `SHA256SUMS` | the SHA-256 of every archive, Debian package and image above |

Each archive unpacks to a directory named like the archive without `.tar.gz`, and holds the binary and `LICENSE`. The Linux
lease-server archives also hold `updater.d/js-lease-server.toml`.

## Verify them

State: works today.

This needs the GitHub CLI (`gh`), signed in. The checksum proves the download is intact; the attestation proves the file was built
from this repository by the `artifacts` workflow (which the `release` workflow calls), from `main`, at the commit the tag names.

```sh ignore (needs the network, a signed-in GitHub CLI and a clone of the repository with its tags)
gh release download vX.Y.Z -R komira-ai/jobscheduler -p 'js-lease-server-*-x86_64-unknown-linux-musl.tar.gz' -p SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.tar.gz -R komira-ai/jobscheduler \
    --signer-workflow komira-ai/jobscheduler/.github/workflows/artifacts.yml \
    --source-ref refs/heads/main \
    --source-digest "$(git rev-parse vX.Y.Z^{commit})"
```

For the client use `-p 'js-[0-9]*-x86_64-unknown-linux-musl.tar.gz'`, for the agent
`-p 'js-agent-*-x86_64-unknown-linux-musl.tar.gz'`, and for the bundle tool `-p 'js-bundle-*-x86_64-unknown-linux-musl.tar.gz'`.
On an arm64 Linux host, write `aarch64-unknown-linux-musl` in their place, as in
`-p 'js-agent-*-aarch64-unknown-linux-musl.tar.gz'`.

Sources: [`docs/release.md`](release.md), "Downloading and verifying". `git rev-parse` needs a clone with the tags.

## Make the certificates

State: works today.

The server admits an agent by its host certificate alone, and agents and clients check the server's certificate. One certificate
authority (CA) of your own signs the server's certificate and one host certificate for each agent. These commands make them with
OpenSSL 3, in an empty directory on a machine you trust, and also the server's client token:

```sh ignore (needs OpenSSL, which the docs runner lacks; the install page test runs this block as it is)
umask 077
# The CA: ca.key signs every certificate below.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key
openssl req -new -key ca.key -subj /CN=jobscheduler-ca -out ca.csr
printf '%s\n' basicConstraints=critical,CA:TRUE keyUsage=critical,keyCertSign,cRLSign > ca.ext
openssl x509 -req -in ca.csr -signkey ca.key -sha256 -days 365 -extfile ca.ext -out ca.pem
# The server's certificate, for the names agents and clients reach it by.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out server.key
openssl req -new -key server.key -subj /CN=localhost -out server.csr
printf '%s\n' basicConstraints=CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=serverAuth \
    subjectAltName=DNS:localhost,IP:127.0.0.1 > server.ext
openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -sha256 -days 365 -extfile server.ext -out server.pem
# A host certificate: its one DNS name is the host's id.
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out host-1.key
openssl req -new -key host-1.key -subj /CN=host-1 -out host-1.csr
printf '%s\n' basicConstraints=CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=clientAuth \
    subjectAltName=DNS:host-1 > host-1.ext
openssl x509 -req -in host-1.csr -CA ca.pem -CAkey ca.key -CAcreateserial -sha256 -days 365 -extfile host-1.ext -out host-1.pem
# The token of the server's client `default`.
openssl rand -hex 32 > client-token
```

What each file is, and who takes it:

| File | Private | Taken by |
| --- | --- | --- |
| `ca.key` | yes: it can sign a host into the pool, so keep it on this machine alone | nothing below |
| `ca.pem` | no | the server's `--agent-client-ca`, the agent's `--ca-cert`, the client's `--ca-cert` |
| `server.pem` | no | the server's `--tls-cert` |
| `server.key` | yes: the server's alone | the server's `--tls-key` |
| `host-1.pem` | no | the agent's `--host-cert` |
| `host-1.key` | yes: that host's alone | the agent's `--host-key` |
| `client-token` | yes: whoever holds it is the operator | the server's `--token-file`, the client's `--token-file` |

Put `ca.pem`, `server.pem`, `server.key` and `client-token` in `/etc/jobscheduler` on the server, and `ca.pem`, `host-1.pem` and
`host-1.key` in `/etc/js-agent` on the host, each directory mode 0700 and each file 0600, owned by the user that runs the program.
The server refuses a key or a token file that another user owns or that group or others may read; the agent refuses a key that
others may read. The `.csr`, `.ext` and `ca.srl` files are not needed after this. For another host, run the three host lines again
with its name in place of `host-1` (1 to 63 of `a-z`, `0-9`, `.`, `_` and `-`), and give that agent `--host-id` with the same name.
For agents on other machines, put the server's name as they reach it in `subjectAltName` of the server's certificate as well.

Sources: `crates/js-lease-server/src/host_cert.rs` (what a host certificate must hold), `crates/js-lease-server/src/tls.rs` and
`crates/js-client/src/identity.rs` (the key files).

## Start the server

State: works today.

The server needs the client token, a state file, and a pool file for the agents that will join. The paths below are examples. The
first start says `--boot initialise`; every later start says `--boot resume`, for which the records of a live elastic pool must
exist.

```toml
# agent-pool.toml: the pool the agents join
name = "hosts"
class = "whole-node"
[shape]
cpu_millis = 8000
memory_bytes = 17179869184
[capabilities]
arch = "x86_64"
```

```sh ignore (needs the certificate, token and pool files at the paths shown, and starts a long-running server)
js-lease-server --listen 127.0.0.1:7300 --state-file /var/lib/jobscheduler/state --boot initialise \
    --token-file /etc/jobscheduler/client-token \
    --job-listen 127.0.0.1:7301 \
    --agent-pool-config /etc/jobscheduler/agent-pool.toml \
    --tls-cert /etc/jobscheduler/server.pem --tls-key /etc/jobscheduler/server.key \
    --agent-client-ca /etc/jobscheduler/ca.pem
```

`--agent-client-ca` is the CA that signs the hosts' certificates: an agent is admitted by its host certificate alone, and a request
without a verified one is refused. It needs `--tls-cert` and `--tls-key`, and with them both listeners speak TLS. The server above
listens on the loopback, so the agent below runs on the same machine; for agents on other machines, listen on an address they reach,
such as `0.0.0.0:7300`. Off the loopback the server refuses to start without `--tls-cert` and `--tls-key`. A start the server refuses
prints the flag at fault and exits with status 2.

The job service is off unless `--job-listen` is given, and its routes are not served on `--listen`. The token file is the token of
the client `default`, an operator. `--client-token NAME=PATH` adds a client of the role `client`, which reads and cancels only its
own jobs. There is one client token and so one trust domain for the host and pool routes: share it only with parties that trust
each other with every host of the pool.

Sources: the module documentation of `crates/js-lease-server/src/lib.rs` ("The job service" and "Who may do what"),
`crates/js-lease-server/src/agent_pool.rs` (the keys of the pool file) and [the flag references](#the-flag-references).

## Install the agent on a Linux host

State: works today.

The agent runs as root, with a rootful Docker or Podman beside it, and refuses to start under `ProtectSystem=`, `PrivateMounts=`
or `PrivatePIDs=`. The unit runs `/usr/bin/js-agent` and reads `/usr/share/js-agent/tmpfiles.conf`. `apt-get install js-agent`
from the repository puts the binary, the unit and the tmpfiles file there, and makes the user `jsjob` with a range of 65536
subordinate ids in `/etc/subuid` and `/etc/subgid`; without the package, put the binary at the first path, `js-agent.service` in
`/usr/lib/systemd/system` and `tmpfiles.conf` from `packaging/js-agent` at the second, where the Debian package puts them, and give
a user such a range. Then, as root:

1. make the directories: `systemd-tmpfiles --create /usr/share/js-agent/tmpfiles.conf`;
2. mount a disk of its own at `/var/lib/js-agent/scratch` (the agent refuses a state root on the same disk as the scratch root);
3. `systemctl edit js-agent`: clear `ExecStart=` and set the whole line again with this host's flags (the shipped `--server` is a
   placeholder the agent refuses, and an agent started without both certificate flags refuses to start). For the server above and
   the host `host-1`, with Podman:

   ```sh ignore (needs root, Podman, the host's certificate files and the scratch disk; the install page test runs it)
   /usr/bin/js-agent --server https://localhost:7300 --pool hosts --host-id host-1 \
       --ca-cert /etc/js-agent/ca.pem --host-cert /etc/js-agent/host-1.pem --host-key /etc/js-agent/host-1.key \
       --allow-container-engine --container-bin /usr/bin/podman --container-subuid jsjob \
       --state-root /var/lib/js-agent/state --scratch-root /var/lib/js-agent/scratch
   ```

4. `systemctl enable --now js-agent`.

> **A missing mount fails silently.** With the mount of step 2 absent, step 4 exits 0 and starts nothing;
> `systemctl status js-agent` shows the unmet `ConditionPathIsMountPoint`.

`--host-id` must be the DNS name of the host's certificate: without it the agent registers under an id of its own, which the
server refuses. Every job runs in a user namespace mapped onto the range of `--container-subuid`; Podman is given the maps for
each container, and a Docker daemon (`--container-bin /usr/bin/docker`) must run with `userns-remap` set to that user. The agent
reads no environment variable and no configuration file: its flags are the `ExecStart` line. It exits 2 for a wrong flag or file,
a job engine it cannot use, or a server that refuses the host for good, and the unit restarts it every 30 seconds, so a refusal is
read from the journal. `--server` is `https://host:port`; `http://` is accepted only for `localhost`, `127.0.0.0/8` and `::1`.
Without `--allow-container-engine` the agent runs jobs with `crun`, the runtime of its Linux build, which takes the flags of the
crun runtime in place of the engine's.

Sources: `packaging/js-agent/js-agent.service` (its header), [`docs/release.md`](release.md) ("The Debian package of js-agent" and
"The apt repository"), `crates/xtask/src/release/deb.rs`, `packaging/js-agent/deb/postinst` (the user `jsjob` and its range) and
[the flag references](#the-flag-references).

## Submit a job

State: works today.

With the agent heard by the server, a client submits a job to the job service. The agent pulls no image (`--container-pull` is
`never` by default), so the host first pulls the job's image, as root:

```sh ignore (needs root, Podman and the network)
podman pull docker.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
```

Then, with the CA and the token from the certificates' step:

```sh ignore (needs the running server and agent above; the install page test runs these commands)
js --server https://localhost:7301 --ca-cert /etc/jobscheduler/ca.pem --token-file /etc/jobscheduler/client-token host list
js --server https://localhost:7301 --ca-cert /etc/jobscheduler/ca.pem --token-file /etc/jobscheduler/client-token job submit --id hello-1 --spec.image docker.io/library/busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec --spec.args echo --spec.args hello-from-jobscheduler --spec.wall-limit-seconds 5m
js --server https://localhost:7301 --ca-cert /etc/jobscheduler/ca.pem --token-file /etc/jobscheduler/client-token job wait --job-id hello-1
js --server https://localhost:7301 --ca-cert /etc/jobscheduler/ca.pem --token-file /etc/jobscheduler/client-token job result --job-id hello-1
```

`host list` prints the host once the agent is in a session, as `hosts[0].id: host-1` and `hosts[0].state: live`. `submit`
prints one `path: value` line for each field of the answer that is set, such as `job.state: queued`. The image must be pinned by
digest: a tag alone is refused. `wait` reads the job every two seconds until it has ended, prints `job hello-1 succeeded` and exits
0 only when the job succeeded. `result` prints the job's result with the tail of its standard output, here the line
`hello-from-jobscheduler`. The token file is a regular file owned by you, mode 0600 or 0400.

Sources: the module documentation of `crates/js-cli/src/lib.rs`.

## The flag references

State: works today for the server; the agent's is its `--help` alone.

Every flag of the server and of the agent is in its own `--help`: `js-lease-server --help` and `js-agent --help`. The build renders
the server's as a page, from the program's own `--help`, with the tool that renders the command reference of `js` (`/reference/cli/`
on this site): `buck2 build //:js_lease_server_flags --show-output` names the page, and every build of the documentation renders it
again, so a flag's help that cannot be rendered fails the build. The site does not serve it yet: it serves the command reference of
one program. The agent's is not rendered: the build farm cannot build the agent.

The page is the server's help as the program prints it, under a title. Built, the page sits beside the server the documentation's
build runs, and this block reads it there: its title, then its help against the server's own:

```sh
fence=$(printf '\140\140\140')
help_of() {
    inside=
    while IFS= read -r line; do
        if [ "$line" = "${fence}text" ]; then inside=yes
        elif [ "$line" = "$fence" ]; then inside=
        elif [ -n "$inside" ]; then printf '%s\n' "$line"
        fi
    done
}
server=$(command -v js-lease-server)
page="${server%/*}/js-lease-server-flags.md"
IFS= read -r title < "$page"
echo "$title"
[ "$(help_of < "$page")" = "$(js-lease-server --help)" ] && echo "the page holds the server's help"
```

```output
# js-lease-server command reference
the page holds the server's help
```

## What is not shipped

- None: a container image of the agent or the client, and a package of the lease server or the client.
- None: a lease server for macOS.
- Not proven: that the macOS archives come out byte-identical when a partly published release is re-run, nor that the Linux arm64
  ones do when built again on a hosted arm64 runner.

Sources: [`docs/release.md`](release.md) ("What is released", "Assets" and the note on the macOS archives), the header of
`.github/workflows/js-agent-macos-pkg.yml` (how the macOS package is built and signed), `crates/js-mdm/src/lib.rs` (what `js-mdm`
is).
