# Held scripts

A held script is a step only the owner runs: one that spends money on a real account, or changes a
real system. Each script here is a dry run by default, never forces, and does the real thing only when
given an explicit flag. Each one names the runbook that says when to run it and what it needs first.

| Script | What it does | Runbook |
|---|---|---|
| `provider-live/provider_live.sh` | Runs the live conformance suite of one machine provider (EC2, Compute Engine or Lambda): a dry run prints the plan and its hash, `--spend --plan-hash H` launches. | `docs/runbooks/live-conformance.md` |
| `live-update-drill/live_update_drill.sh` | Updates the js-server Swarm service (two replicas, start-first, one task at a time) with `docker service update --force` while a build runs, and checks that no job ended lost, failed or failed to start, every host takes jobs again, both tasks were replaced and the update `completed`: a dry run reads the hosts, running jobs, service spec and tasks, `--update` updates. | `docs/runbooks/live-update-drill.md` |
| `submit-rollout/submit_rollout.sh` | Checks that the newest release contains a commit and that the js-server Swarm service runs it: a dry run reads the release, the running container's version and the release runs; `--apply` re-runs the failed jobs of an ended release run that stopped the rollout (the commit's own run that failed before publishing, or the newest release's run whose deploy failed). Its read-only companion `submit-rollout/submit_rpc.sh` measures the SubmitJob round trip (the frontends' `rpc` step, p50 and p90) over a window. | `docs/runbooks/submit-rollout.md` |
| `merge-queue/merge_queue.sh` | Turns on GitHub's merge queue for `main`: the ruleset `main` of `docs/ci.md` (the required check `all-passed`, squash, up to five built and merged at once) and the squash message settings `PR_TITLE` and `BLANK`. A dry run prints the settings and the ruleset now and after and the exact API calls; `--apply` writes them, reads them back and prints the calls that back the change out. | `docs/ci.md`, "The merge queue" |
| `vm-probe/vm_probe.sh` | Boots one Firecracker microVM through the jailer on one Linux node, in a cgroup of its own, and checks what VM leases on Linux rest on: the boot on this CPU and kernel, a systemd guest, a root unit's vsock round trip, crun, FUSE and cgroup v2 in the guest, guest RAM charged to the cgroup, the jailer's placement, uid and seccomp; it measures the boot time, the VMM's memory overhead and the disk numbers. A dry run reads the host and changes nothing; `--run`, as root, boots the VM, writes only below `--out-dir` and removes the cgroup it made. | `docs/design/vm-leases-linux.md`, section 4 |

A new held script goes in a directory of its own here, with a row in this table, and is `bash -n` and
shellcheck clean.
