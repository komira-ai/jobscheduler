# Jobs on whole hosts, and a core that places work by load

Early development. Open source, Apache 2.0.

jobscheduler is a generic scheduler for jobs and compute. A client submits a job to a server, which admits it when a host, or a
machine provider of the pool, could ever serve it, and records it as queued. An agent on each host tells the server what the host
offers, keeps telling it that the host is alive, and runs the container or native jobs the server places on it.

Sources: [`README.md`](https://github.com/komira-ai/jobscheduler/blob/main/README.md), the module documentation of
`crates/js-lease-server/src/lib.rs` and of `crates/js-agent/src/lib.rs`.

**Install.** Works today on Linux x86_64 and arm64, and Apple silicon, from a release:

```sh ignore (needs a published release, the network and a signed-in GitHub CLI)
gh release download vX.Y.Z -R komira-ai/jobscheduler -p 'js-lease-server-*-x86_64-unknown-linux-musl.tar.gz' -p SHA256SUMS
```

Every push to `main` that changes code that ships is released, with a checksum file and a build attestation. The [install
page](install.md) has the steps, from verifying the download and making the certificates to a first job's result, which a test
runs as the page has them, and where [the flag references](install.md#the-flag-references) of the server and the agent are.

Pages: [Install](install.md), [Concepts](concepts.md), [kbf on jobscheduler](kbf.md).

## Submit a job to a server on one machine

This is a recording of one run on one machine: the server started with its job service on and a pool file, and the `js` client
submitting a GPU job and listing the jobs. No agent joins the pool, so no host could ever serve the job: the server refuses it as
`no-capable-host` and records nothing, and the list is empty. A new recording is the same, word for word. This is the recording
that `cargo xtask site-demo` writes:

```text
# pool.toml: the pool agents would join; no agent has
name = "gpu"
class = "gpu-host"
max_machines = 1

[shape]
cpu_millis = 64000
memory_bytes = 549755813888
gpus = 8
gpu_class = "nvidia-a100"
$ printf 'a-local-token-of-at-least-32-bytes\n' > client-token && chmod 600 client-token
$ js-lease-server --state-file state --boot initialise --token-file client-token --agent-pool-config pool.toml --job-listen 127.0.0.1:7301 &
$ js --server http://127.0.0.1:7301 --token-file client-token job submit --id demo-1 --spec.image registry.example/train@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 --spec.needs.gpus 1 --spec.needs.gpu-class nvidia-a100 --spec.wall-limit-seconds 1h
js: refused: no-capable-host: no host and no catalog could ever serve the job
$ js --server http://127.0.0.1:7301 --token-file client-token job list
```

`cargo xtask site-demo` in the repository builds both programs and runs these commands again, and writes the recording under
`target/`; the tests of `crates/xtask` hold the block above to the commands it runs. The [install page](install.md) has the steps
for a pool of agents.

## A job, an agent, a placement core

- **A job is recorded, then placed.** A client runs `js job submit` with an image pinned by digest and a wall limit above 0, and
  the server records the job before it answers. The answer is the job, queued; the server's placement poller, which the submit
  pokes, places it on a host with room, and the host's waiting heartbeat carries its start. The same id with the same job answers
  from the job the first submit made. `js job cancel` cancels a job.
- **An agent on every host.** `js-agent` offers the host's CPU, memory and GPUs, heartbeats, and runs container jobs on Linux
  (through Docker, Podman or crun) and native jobs on a Mac.
- **A whole node, quiet, when asked.** A job that needs the whole host is placed with the whole host booked, and starts when its
  host's agent reports the host quiet. A host that holds such a job's mark takes no other job, except as backfill.
- **Placement by measured and predicted load.** The `js-sched` crate admits an action to a worker when measured load plus
  predicted cost stays within the worker's CPU and memory. The server places every job with it, as the only placement; it keeps
  one scheduler for the life of the server and tells it of every hello and every accepted heartbeat with its load reading.

[The concepts page](concepts.md) says how each of these works and where it stops.

## What is built, and what is not

| Thing | State |
| --- | --- |
| Job API: submit, get, list, cancel; the `js` client; a bearer token; TLS | Works today |
| Agents that register with a host certificate and run container jobs on Linux or native jobs on a Mac | Works today |
| Pools of class `whole-node` or `gpu-host` | Works today |
| The reservation and drain of a whole node for a queued job | Built: for a job that needs the whole host |
| An elastic pool on Lambda Labs | Built: launches nothing until the pool file says `live` |
| `js-sched` placing the jobs | Built: the only placement; `--placement` is deprecated and does nothing |
| Placement by load, in the `js-sched` crate | Built: used by the lease server for every job on a registered host |
| A pool that books part of a host | Not built: refused when the pool file loads |
| A token for each client of the job service | Built: a client of the role `client` reads and cancels only its own jobs |
| A token for each tenant of the host and pool routes | Not built: one shared token |
| An idempotent submit | Built: the id of the job: the same id with the same job answers from the job the first submit made |
| A lease server for macOS | None: Linux x86_64 and arm64 only |
| A published package of the agent | Built: the Debian package, x86_64 and arm64, in the apt repository once the release's apt settings are set; the signed macOS package under `pkg/jobscheduler` of the same bucket, for hostkeeper to install |
| kbf running its actions on the agent | Design only |

Sources for each row are on the [concepts](concepts.md), [install](install.md) and [kbf](kbf.md) pages.
