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
| `js-agent-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-agent-X.Y.Z-aarch64-unknown-linux-musl.tar.gz`, `js-agent-X.Y.Z-aarch64-apple-darwin.tar.gz` | the agent |
| `js-bundle-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-bundle-X.Y.Z-aarch64-unknown-linux-musl.tar.gz`, `js-bundle-X.Y.Z-aarch64-apple-darwin.tar.gz` | the tool that packs, prints, verifies and pushes darwin bundles |
| `js-mdm-X.Y.Z-x86_64-unknown-linux-musl.tar.gz`, `js-mdm-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the MDM that enrolls Macs as compute hosts, set up on one Linux host |
| `js-agent_X.Y.Z_amd64.deb`, `js-agent_X.Y.Z_arm64.deb` | the agent as a Debian package, the amd64 one with the VM files (`js-vmm`, Firecracker and the guest image), each with the bundle of its attestation (`.deb.sigstore.json`) |
| `js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar`, `js-lease-server-X.Y.Z-aarch64-unknown-linux-musl.oci.tar` | the lease server as a container image, named by its digest only, each with the bundle of its attestation (`.oci.tar.sigstore.json`) |
| `SHA256SUMS` | the SHA-256 of the thirteen archives, the two Debian packages and the two images |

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

## Start the server

State: works today.

The server needs a token for clients (a regular file owned by the server's user, mode 0600 or 0400, one token of printable ASCII,
at least 32 bytes), a state file, and a pool file for the agents that will join. The paths below are examples. The first start
says `--boot initialise`; every later start says `--boot resume`, for which the records of a live elastic pool must exist.

```toml
# agent-pool.toml: the pool the agents join
name = "hosts"
class = "whole-node"
max_machines = 4
[shape]
cpu_millis = 8000
memory_bytes = 17179869184
[capabilities]
arch = "x86_64"
```

```sh ignore (needs a host with root-owned token and pool files at the paths shown, and starts a long-running server)
js-lease-server --listen 127.0.0.1:7300 --state-file /var/lib/jobscheduler/state --boot initialise \
    --token-file /etc/jobscheduler/client-token \
    --job-listen 127.0.0.1:7301 \
    --agent-pool-config /etc/jobscheduler/agent-pool.toml
```

An agent is admitted by its host certificate alone, and a request without a verified one is refused. For that the server needs
`--agent-client-ca`, a PEM file of the CA certificates that sign the hosts' certificates, with `--tls-cert` and `--tls-key`. The
default listen address is `127.0.0.1:7300`; off the loopback the server needs both `--tls-cert` and `--tls-key` and refuses to
start without them. A start the server refuses prints the flag at fault and exits with status 2.

The job service is off unless `--job-listen` is given, and its routes are not served on `--listen`. The token file is the token of
the client `default`, an operator. `--client-token NAME=PATH` adds a client of the role `client`, which reads and cancels only its
own jobs. There is one client token and so one trust domain for the host and pool routes: share it only with parties that trust
each other with every host of the pool.

Sources: the module documentation of `crates/js-lease-server/src/lib.rs` (the flags table, "The job service" and "Who may do
what") and `crates/js-lease-server/src/agent_pool.rs` (the keys of the pool file). The server's flag reference is that
documentation; the repository has no page that renders it.

## Install the agent on a Linux host

State: works today.

The agent runs as root, with a rootful Docker or Podman beside it, and refuses to start under `ProtectSystem=`, `PrivateMounts=`
or `PrivatePIDs=`. The unit runs `/usr/bin/js-agent` and reads `/usr/share/js-agent/tmpfiles.conf`. `apt-get install js-agent`
from the repository puts the binary, the unit and the tmpfiles file there; without the package, put the binary at the first path,
`js-agent.service` in `/usr/lib/systemd/system` and `tmpfiles.conf` from `packaging/js-agent` at the second, where the Debian
package puts them. Then, as root:

1. make the directories: `systemd-tmpfiles --create /usr/share/js-agent/tmpfiles.conf`;
2. mount a disk of its own at `/var/lib/js-agent/scratch` (the agent refuses a state root on the same disk as the scratch root);
3. `systemctl edit js-agent`: clear `ExecStart=` and set the whole line again with this host's `--server`, `--pool`, `--host-cert`
   and `--host-key` (the shipped `--server` is a placeholder the agent refuses, and an agent started without both certificate
   flags refuses to start);
4. `systemctl enable --now js-agent`.

> **A missing mount fails silently.** With the mount of step 2 absent, step 4 exits 0 and starts nothing;
> `systemctl status js-agent` shows the unmet `ConditionPathIsMountPoint`.

The agent reads no environment variable and no configuration file: its flags are the `ExecStart` line. It exits 2 for a wrong flag
or file, a job engine it cannot use, or a server that refuses the host for good, and the unit restarts it every 30 seconds, so a
refusal is read from the journal. `--server` is `https://host:port`; `http://` is accepted only for `localhost`, `127.0.0.0/8` and
`::1`. The unit runs jobs through the engine at `--container-bin`, which it opts in to with `--allow-container-engine`. `crun` is
the runtime of the agent's Linux build: an agent not given `--allow-container-engine` runs jobs with `crun`, and exits 2 on a host
that fails the crun check, naming each missing piece. A second unit, `js-agent-crun.service`, runs jobs with `crun` on a farm
node; `packaging/js-agent/crun_host_setup.sh` sets a host up for it and installs it, and the unit is not enabled or started.

Sources: `packaging/js-agent/js-agent.service` (its header), [`docs/release.md`](release.md) ("The Debian package of js-agent" and
"The apt repository"), `crates/xtask/src/release/deb.rs`, `packaging/js-agent/crun_host_setup.sh` (its header) and the flags table
of `crates/js-agent/src/lib.rs`.

## Submit a job

State: works today.

With the agent heard by the server, a client submits a job to the job service:

```sh ignore (needs a running lease server with an agent in its pool and a client token file)
js --server http://127.0.0.1:7301 --token-file ~/.js-token job submit --id build-1 --spec.image registry.example/app@sha256:<64 hex digits> --spec.wall-limit-seconds 2h
js --server http://127.0.0.1:7301 --token-file ~/.js-token job wait --job-id build-1
```

`submit` prints one `path: value` line for each field of the answer that is set, such as `job.state: queued`. The image must be
pinned by digest: a tag alone is refused. `wait` reads the job every two seconds until it has ended, and exits 0 only when the job
succeeded. The token file is a regular file owned by you, mode 0600 or 0400.

Sources: the module documentation of `crates/js-cli/src/lib.rs`.

## What is not shipped

- None: a container image of the agent or the client, and a package of the lease server or the client.
- None: a lease server for macOS.
- Not proven: that the macOS archives come out byte-identical when a partly published release is re-run, nor that the Linux arm64
  ones do when built again on a hosted arm64 runner.

Sources: [`docs/release.md`](release.md) ("What is released", "Assets" and the note on the macOS archives), the header of
`.github/workflows/js-agent-macos-pkg.yml` (how the macOS package is built and signed), `crates/js-mdm/src/lib.rs` (what `js-mdm`
is).
