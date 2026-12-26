# Capabilities as data (5.13)

Companion to [docs/design.md](../design.md), sections 3, 5.2 and 6.2. Section numbers refer to design.md; 5.13 is defined here.

A **capability** is a typed fact an agent advertises about its host (or about a base image the host holds). A consumer states what a
request needs as **constraints** over those facts. The scheduler stores the facts, matches the constraints exactly as written below, and
knows no consumer's vocabulary: a consumer such as kbf translates its own platform needs into constraints (below), and that table lives in
the consumer's configuration, as the class map of 6.2 does. Capabilities say what a host *can* do; resources say what is *free now*
(section 3): `vms >= 1` asks whether the host can run a VM at all, and a booking of the `vms` dimension decides whether it has a slot left.

## Model

Five kinds. A key has one kind, fixed by the schema (below).

| Kind | Value | Example |
|---|---|---|
| `text` | a token of the key grammar the merged wire checks (letters, digits, `.`, `_`, `-`; at most 128 bytes) | `os = macos` |
| `version` | a version (grammar below) | `os_version = 15.1` |
| `set_text` | a set of tokens | `xcode = {16B40, 16C5032a}` |
| `set_version` | a set of versions | `sim.ios = {17.5, 18.0, 18.2}` |
| `count` | a non-negative integer, at most 2^32 | `vms = 2` |

**Version grammar.** One to four components separated by `.`; each is `0` or a decimal number without a leading zero and with at most nine
digits. Nothing else is a version: no `v` prefix, no `x` wildcard, no suffix. A pre-release build is not representable; an operator who
wants to offer one advertises it under another key (`sim.ios_beta`), so a plain `sim.ios` constraint never matches it.
**Order.** Pad the shorter version with zeros, then compare component by component as numbers. So `16`, `16.0` and `16.0.0` are equal,
`16.0.1 < 16.1 < 16.10 < 17`, and the order is total on canonical values. A set of versions holds each value once under this order; a
sender that lists `16` and `16.0` is read as listing it once.

**Core keys.** The schema ships these; a consumer or operator adds namespaced keys (`vendor.name`) in configuration, one kind each.

| Key | Kind | Reported as |
|---|---|---|
| `arch` | `text` | the CPU architecture in one spelling, `x86_64` or `arm64` (the merged `Platform`). An older agent reports `aarch64`; the scheduler reads `aarch64` as `arm64` in a request, an offer and a hello, so either spelling of a constraint matches either report |
| `os` | `text` | `macos`, `linux` (the merged `Platform`) |
| `os_version` | `version` | the product version where it parses to the grammar (macOS: the product version); absent otherwise |
| `xcode` | `set_text` | the build ids of the Xcode applications installed (`16C5032a`) that can run a job: the `ProductBuildVersion` of each `/Applications/Xcode*.app/Contents/version.plist`, whatever the app's directory is called, kept when that Xcode answers the agent's survey. A build, not a version, because a build names one Xcode exactly. See **Xcode**, below |
| `sim.ios`, `sim.tvos`, `sim.watchos`, `sim.visionos` | `set_version` | the versions of the available simulator runtimes the ready Xcodes list, one key per platform. See **Xcode**, below |
| `unix-sockets` | `text` | `true` on a Mac whose agent can run a native job with Unix sockets below its run directory: its `--native-network` ceiling is loopback or above. An operator cannot set it. See **Native options**, below |
| `local-mounts` | `text` | `true` on a Mac whose agent runs native jobs and can allow one to mount a file system below its own run directory. An operator cannot set it. See **Native options**, below |
| `memory-cap-bytes` | `text` | the cap the kernel holds a Linux agent and all its jobs to together, in bytes: the lowest `memory.max` of the agent's cgroup and the cgroups above it (the js-agent package sets none, so a packaged host sends none and the agent reports the host's memory as its memory, and a host where someone set one by hand sends it); absent with no such limit and on a Mac. The placer judges a Linux host's memory by curve only where it is at or below the host's memory, and a Mac's once it reports `compressor` ([memory-over-time.md](memory-over-time.md), section 1); `js host list` lists it. An operator cannot set it and a request cannot name it |
| `swap-bytes` | `text` | the host's swap size in whole bytes (`SwapTotal` of `/proc/meminfo`, 0 with no swap), as its agent's hello reported it in `swap_bytes`, or a heartbeat of the session since (the agent reads it again once a minute); absent when neither has one (an older agent, one that could not read it, a Mac). The server builds it from the hello's or the heartbeat's field, so an agent cannot claim it through the `capabilities` map; `js host list` lists it. An operator cannot set it and a request cannot name it |
| `zswap` | `text` | `true` when the agent's hello, or a heartbeat of the session since, reported zswap on (`zswap` is true: `/sys/module/zswap/parameters/enabled` reads `Y`); absent otherwise. Built by the server from the hello's or the heartbeat's field as `swap-bytes` is; `js host list` lists it. An operator cannot set it and a request cannot name it |
| `compressor` | `text` | `true` or `false` when the agent's hello reported macOS's memory compressor and swap (`compressor` is true: `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active` both read `1`; false: both were read and either was `0`); absent when it reported nothing (a Linux agent, an older agent, one that could not read them). Built by the server from the hello's field as `zswap` is, except that `false` is kept, so a Mac that reported its compressor off is told from one that reported nothing; `js host list` lists it. An operator cannot set it and a request cannot name it |
| `base_images` | `set_text` | the names of the primed VM base images the host holds (5.14) |
| `vms` | `count` | the most VMs the host runs at once: the agent's flag, lowered to what its probe allows (hosts.md, section 4) |
| `virt` | `text` | `none`, `nested` or `bare-metal`: how a VM would run on the host; the provider declares it per launch option and the agent's probe bounds it. Absent is unmet |
| `lifecycle` | `text` | `on-demand`, `spot` or `registered`: the terms the host was obtained on; a consumer that cannot accept a reclaim constrains it (hosts.md, section 6) |
| `gpu_class` | `text` | the GPU the host's shape declares (`apple-m` on the Mac Studio machines of the GPU pool); absent on a host with no GPU (GPUs, below) |

An agent reports a key only when it can: a probe that fails reports the key absent and a warning (as the merged GPU probe does). An
operator may add or pin a fact the agent cannot probe with a repeatable flag `--cap key=value` (R4; the value is parsed by the key's
kind; a set is given by repeating the flag), which overrides the probe for that key.

**Xcode.** Built in `js-agent` (`crates/js-agent/src/xcode.rs`); the typed `facts` below are not built, so the set rides the legacy
`capabilities` map as `xcode`: the builds ascending, joined with `,` (a build never holds one), as many as fit the 128-byte value
(decisions.md, D27 (a)); the scheduler reads each as one member (`js-caps`). A job names one build (the job API's `Constraints.xcode`):
it is placed only on a host whose set has that build, waits while none has it, and is started with that build
(`JobStartSpec.xcode`). The agent runs it with `DEVELOPER_DIR` set to that app's `Contents/Developer` (the app's real path), never through `xcode-select`,
whose global selection a job must not depend on; a start naming a build the host no longer holds is refused `xcode-not-held`. The
agent reads its Xcodes when it starts and not again: on a Mac the builds are part of the host facts that `js-agent update-hook resume`
compares with the ones the drain noted, so an Xcode installed or removed during a maintenance run is advertised once `resume` has
restarted the agent, before it lifts the cordon, and never while the host is drained (hostkeeper's maintenance-updates design, 6).
A pinned `--cap xcode=...` is not offered: the operator's `--capability` flag cannot set `xcode`.

A found Xcode is advertised and held only when it can run a job: the agent puts each one to the Xcode catalog of `js-mac-pool`
(`Catalog::survey`), which checks that the app and every directory above it are root's and writable by no one else but the
`wheel` and `admin` groups, then asks that
Xcode, under its own `DEVELOPER_DIR`, `xcodebuild -version` (the build must be the plist's), `xcodebuild -license check`,
`xcodebuild -checkFirstLaunchStatus` and `xcrun --find clang`, each with a 60-second deadline. An Xcode that fails a question is left
out of `xcode` with a warning naming its app, its build and why (its licence is not accepted, its first launch has not run, or it did
not answer). Each ready Xcode whose `xcrun` finds `simctl` is asked `xcrun simctl list runtimes -j`; the `sim.<platform>` keys are the
union of the available runtimes, by the platform of the runtime's identifier (`xrOS` is `sim.visionos`), each set's versions ascending
and joined with `,` within the 128-byte value. The scheduler does not match `sim.*` yet: no job constraint names it, and `js-caps` passes the
keys over when it reads a report. A Mac with no Xcode runs none of these programs and reports neither key, and the operator's
`--capability` flag cannot set a `sim.` key either. The survey runs when the agent starts; the
host facts `resume` compares list the found builds, not which are ready, so an Xcode whose licence
is accepted or whose simulator runtimes change while the agent runs is advertised at its next start.

**Native options.** Built in `js-agent` and `js-lease-server`; the two keys ride the legacy `capabilities` map as `unix-sockets=true` and
`local-mounts=true`, and the scheduler compares each exactly (`js-caps`). A native job (one that runs a bundle under `sandbox-exec`) asks for
them in the job API's `JobSpec.native` (`unix_sockets`, `local_mounts`), and the submit records each as the same key among the job's
capabilities, so the job is placed and started only on a host whose hello reports it, waits while none does, and a same-id resubmit that
differs in either is another job. A host is placed by the two keys its last hello reported in every pool, a joined pool (which otherwise
places a host on the pool's own shape) included, whatever the pool's shape names of them, as it is by its `memory-cap-bytes`; `js host list` lists the value the host is placed by. A job that does not run natively and sets either is refused `field: spec.native`. The start of a job with
`unix_sockets` and no network carries the run's network level `loopback_unix` (the loopback interface and Unix sockets below the run's own
directory); one with a network keeps its level. The start of a job with `local_mounts` carries `local_mounts: true`: the profile allows
`mount` of a file system at a directory strictly below the run's directory, as the run's user, and the agent unmounts everything mounted
there when the run ends, before its outputs are collected. Neither key can be set with `--capability`.

**Image profiles.** A VM job runs inside a base image, so what it needs (the Xcode, the runtime) is a property of the *image*, not of the
host. Each primed image carries a profile in its manifest: the same typed map, over the same schema (`os`, `os_version`, `arch`, `xcode`,
`sim.*`). The agent reads the manifests and advertises `image_profiles: name -> map`. The names are exactly `base_images`. An image with no
manifest facts has an empty profile and can be matched by name only.

## Schema

The schema is configuration of the scheduler (5.7): key, kind, and an optional note. The keys above are built in. Rules (D10 holds):
a **request** key that the schema does not know is refused; a **reported** key it does not know, or whose reported kind differs from the
schema's, is skipped and logged, and the hello is accepted (R3). The pool's `[capabilities]` stay what a hello must satisfy to be
admitted (5.8); with this change the same constraint language may be used there.

## Wire: additive over the merged `js-agent-wire`

Today `Hello.capabilities` is `map<string,string>` (at most 64 entries, key 64 bytes, value 128), and `Heartbeat` carries none. Protocol
major 1 stays (the rules of `protocol.rs`: fields are only added; a receiver ignores what it does not know). Nothing existing changes.

- `Hello.facts` (optional): `{ rev, host, images }`. `rev` is a number the agent increments on every change, starting at 1 in a session.
  `host` is `map<key, Value>` and `images` is `map<image name, map<key, Value>>`. `Value` is a tagged object: `{"kind":"text","value":".."}`,
  `{"kind":"version","value":".."}`, `{"kind":"set_text","items":[..]}`, `{"kind":"set_version","items":[..]}`, `{"kind":"count","value":n}`.
  New limits beside the existing ones: 64 host keys, 16 images of 32 keys each, 256 items per set, 64 bytes per item, 40 bytes per version (the longest the grammar allows is four components of nine digits and three dots, 39).
  A value over a limit is refused with `invalid-hello` as every other limit is.
- `Heartbeat.facts_rev` (optional): the revision the agent now holds. `Heartbeat.facts` (optional): the full snapshot, sent whenever the
  agent's revision is newer than the last `facts_ack` it received, so a lost update is repeated with the next heartbeat (the pattern of
  `taint` and `taint_ack`). A full replacement, never a delta: no gap can leave the two sides apart.
- `HeartbeatReply.facts_ack` (optional): the newest revision the server stored. A snapshot whose revision is not above the stored one is
  acknowledged and ignored. The revision orders updates within one session; a new `Hello` replaces everything and starts again at 1.
- **Old peers.** An old server ignores `facts`. To stay matchable by it, a new agent also mirrors every `text` and `version` host fact into
  the legacy `capabilities` map (within its 64 entries). A key present in both forms with different text is refused: `invalid-hello`. A new
  server reading a hello without `facts` takes each legacy entry whose schema kind is `text` or `version` (a value that does not parse is
  skipped) and nothing else, so old agents keep working and can satisfy scalar constraints only.
- `JobSpec` and the lease request gain fields in 5.14 and below; every field is optional and an absent field means today's behaviour.
- **Advertised support for `needs`.** A server from before this change skips an unknown `needs` field and would place the request with no
  constraints, which is the failure semantic 5 exists to prevent (its "unknown op is refused" applies only to a server that knows `needs`).
  So a server lists the feature `needs` in `features`, a field of its `Welcome` to agents and of its version reply to consumers (10.3). A
  consumer refuses to send non-empty `needs`, or a request for a class with a `vm` runtime, to a server that does not list it, fails closed
  and says which feature is missing. Gating `runtime = vm` on `vms >= 1` (5.14) stays as the second guard.

## Trust

Facts are unverified claims. They come from an agent that has already passed the pool credential and the id binding (5.8), so a hostile
agent can attract only work that the pool's consumers already hand to its pool: it cannot reach another pool or consumer, because a lease
token binds it to one consumer. Facts never override pool selection by class and labels. A false `arch`, version set, image profile, `vms`, `gpu_class`
or `exclusive_ready` can at most cause queueing, misplacement or refusal, and a lie found out costs the agent its taint and the
deny-file path (5.12). The claim `sandbox=vm` is the one that is a security property (isolation), and the scheduler cannot check it: a
consumer that needs isolation leases from a pool whose operator it trusts to run the VM backend (K27).

## Storage and refresh

The server keeps, per host, the newest accepted `facts` in memory beside the registry's shape. It is soft state: the agent repeats it at
every hello, so the lease file does not hold it. A lease records, additively (R3), the `rev` it was matched against and the image chosen.
A change reaches the scheduler at the next heartbeat; a change never touches a lease already granted (a runtime removed under a running
job is the job's problem), and it applies to every grant after the revision is stored. The agent re-probes at start, after a job (the
post-job check hook of 5.12 already runs then), after any VM store change, and every `--facts-interval`; it bumps the revision only when
a value changed.

## Constraint language

A request carries `needs`: a list of at most 32 constraints, all of which must hold (a conjunction; there is no `or` and no `not`; an
alternative is a second request or the consumer's own retry, and `in` covers alternatives of one key). A constraint is
`{ "key", "op", "value", "scope" }`; `scope` is `host` (the default when absent) or `guest` (the facts of an image profile). The profile schema is exactly `os`, `os_version`,
`arch`, `xcode` and `sim.*`: a `guest` constraint on any other key (`vms`, `base_images`, `gpu_class`, a namespaced key) is refused with
`constraint-bad-scope` at submit, and a `host` constraint on any key is meaningful (it reads the host's own facts).

| Kind of the key | Ops | Value | True when |
|---|---|---|---|
| `text` | `eq` | token | host value equals it, byte for byte (case matters) |
| `text` | `in` | 1 to 32 tokens | host value equals one of them |
| `version` | `eq` `gt` `ge` `lt` `le` | version | host value compares as named, under the order above |
| `version` | `series` | a version prefix of 1 to 3 components | the host value's first n components equal the prefix's (missing components are zero): `series 16` matches `16`, `16.4.1`, not `17`; `series 16.2` matches `16.2.9`, not `16.3` |
| `version` | `range` | `{lo, hi}`, either may be absent, not both | `lo <= value < hi` |
| `version` | `in` | 1 to 32 versions | equals one of them under the order |
| `count` | `eq` `gt` `ge` `lt` `le` | integer | compares as named |
| `set_text` | `has` | token | the set contains it |
| `set_text` | `has_all` `has_any` | 1 to 32 tokens | contains all, or at least one |
| `set_version` | `has` `has_gt` `has_ge` `has_lt` `has_le` `has_series` `has_range` | as the scalar op | **some member** satisfies the scalar op |
| `set_version` | `has_all` `has_any` | 1 to 32 versions | contains all (equal under the order), or at least one |

**Semantics.**

1. **Absent is unmet.** A host with no value for the key fails every op on it, `ge 0` on a count included. There is no default and no zero.
2. **Constraints are independent.** `sim.ios has_series 18` and `sim.ios has_ge 18.2` may be met by different members. To require one member to
   satisfy both, use one op (`has_range`).
3. **Guest scope.** A host meets the `guest` constraints when at least one image in its `base_images` meets *all* of them against that
   image's profile (one image, not one per constraint). `host` constraints are evaluated on the host's own facts. The match returns the
   eligible images; the grant names the smallest name. A request with a `guest` constraint is a VM request;
   its class must have a `vm` runtime (6.2), else `constraint-bad-scope`.
4. **Evaluated when the grant is made**, under the table lock, on the newest stored facts, and only on hosts the placement pipeline
   already finds eligible (serving, not tainted, not releasing; 5.10). A constraint no host meets leaves the request queued and counts
   toward the unservable wait of 8.2. On an elastic pool a request is demand for a new machine only if the pool's *declared* shape
   capabilities (configuration) meet its `host` constraints and the pool declares a base image that can meet its `guest` ones.
5. **Unknown means refuse.** A constraint with an op this server does not know is refused, never skipped: skipping a need could place
   work on a host that cannot run it. This is the second deliberate exception to "skip what you do not know" (after the phase of 5.3).

**Refusal codes** (plain constants, as the merged wire's; no central table, in line with 12.1). A request with a malformed constraint is
refused at submit, before it is queued, naming the index of the constraint.

| Code | When |
|---|---|
| `constraint-unknown-key` | the key is not in the schema |
| `constraint-bad-op` | the op is not defined for the key's kind, or not known to this server |
| `constraint-bad-value` | the value's type does not fit the op (a non-integer for a count, a list where one token is wanted, an empty or over-long list, a token outside the grammar) |
| `constraint-bad-version` | a version outside the grammar, or a `series` prefix of more than 3 components |
| `constraint-empty-range` | `lo >= hi`, or neither bound |
| `constraint-bad-scope` | a scope other than `host` or `guest`, `guest` on a class without a VM runtime, or `guest` on a key outside the profile schema |
| `constraint-too-many` | more than 32 constraints |

A well-formed constraint that no host can meet is not an error; the request waits (8.2). Selecting pools by class and labels is unchanged
(6.2); a request that matches no pool is refused `no-matching-pool`.

## What a consumer does: kbf's translation

A consumer keeps a table from its own platform properties to constraint templates, in its configuration. The scheduler never sees the
property names. For kbf the table maps an action's platform properties (the names below are illustrative; the property names are kbf's)
and its `sandbox` choice. An unknown property follows kbf's own policy for an unknown request key (step 15); it is never dropped quietly.

Worked example: an iOS test that needs Xcode build 16C5032a and an iOS 18 simulator runtime on arm64, on macOS 15 or newer, run in a VM.

| kbf property | Constraint |
|---|---|
| `OSFamily=darwin` | `{scope:host, key:os, op:eq, value:"macos"}` (the guest is macOS, so the host is too), and `{scope:guest, key:os, op:eq, value:"macos"}`, so the image is macOS and `min-os` below is meaningful |
| `Arch=arm64` | `{scope:host, key:arch, op:eq, value:"arm64"}`, and the same on the guest |
| `sandbox=vm` | `{scope:host, key:vms, op:ge, value:1}` |
| `min-os=15.0` | `{scope:guest, key:os_version, op:ge, value:"15.0"}` |
| `xcode=16C5032a` | `{scope:guest, key:xcode, op:has, value:"16C5032a"}` |
| `sim-runtime=ios-18` | `{scope:guest, key:sim.ios, op:has_series, value:"18"}` |

A host with `os=macos, arch=arm64, vms=2, base_images={mac15-x16-a, mac14-x15-a}` where `mac15-x16-a` has
`os=macos, os_version=15.2, xcode={16B40,16C5032a}, sim.ios={18.0,18.2}, arch=arm64` meets every constraint (guest `os`, `arch`, `os_version`, `xcode`, `sim.ios`); the eligible image set is `{mac15-x16-a}`,
the grant names it, and the `Start` of the VM job names it (5.14). A host holding only `mac14-x15-a` (`os=macos, os_version=14.6, xcode={15F31d}`) is
skipped: no image meets all the guest constraints, though each constraint alone is met by some image of some host. The same need run
natively (a `host` job, off by default, 5.12) drops `sandbox=vm` and puts the three Xcode and OS constraints in `host` scope.

## GPUs (D32)

GPUs exist only on the Mac Studio machines of the GPU pool (two today). Nothing else in the fleet has one, and the design adds none.

- **Shape and fact.** Their shape declares `gpu_class = "apple-m"` and `gpus = 1`: the machine's one GPU, leased with the host. `gpu_class`
  is a `text` fact of the table above, taken from the shape; a host with no GPU does not report it, and a Linux shape declares `gpus = 0`.
  The shape is the scheduler's own record of the pool (5.7), so the fact is not left to the agent's say-so alone (K27 still applies to a
  registered host's other facts).
- **A GPU request is satisfiable only by that pool.** A request is a GPU request when its booking asks `gpus > 0` or it constrains
  `gpu_class`. It can match only hosts whose shape has a GPU, so only the GPU pool; selecting pools by class and labels (6.2) is
  unchanged. The GPU machines register themselves through `js-agent` with a `default` provider (the operator-listed pool is the
  stepping stone, step 54). A GPU request that a registered GPU host could serve once free queues when the hosts are busy, and counts toward
  the unservable wait (8.2); a GPU request that **no** registered host could ever serve (no GPU host registered, or every one tainted
  after the grace) is refused with `no-capable-host` (D35, [providers.md](providers.md)). An elastic provider never covers it,
  because none has a GPU shape; a pool at `max_machines` is not the reason it waits.
- **Classes.** The class that serves it is `whole-node` (5.17, [whole-node.md](whole-node.md)), admitted `Whole`: one whole host per lease,
  GPU included, exclusive and quiet; `gpu-host` is the merged name of the class, and a pool of that class loads as `whole-node`. A GPU
  request under any other class matches no GPU pool and is refused `no-matching-pool`. That whole-host GPU lease service is the merged
  path and stays the only GPU path. Whole-device GPUs only (D10), and with one GPU per
  machine there is nothing to assign among devices (`assignments` carries the device id as before).
- **VMs get no GPU.** `gpu_indices` must be empty for a VM (`invalid-job`, 5.14); GPU work on those machines runs as a job of a
  whole-host lease, not inside a guest.
- **Not a current use: container GPU jobs on Linux.** No Linux host has a GPU, so a GPU request never reaches a container runtime, and
  the agent's container GPU path (the merged GPU probe and device assignment) has nothing to serve in production. It stays in the code;
  it is neither extended nor designed against here. A Linux GPU shape would be a new shape and a new `gpu_class` value, with no change in
  the model.

## Tests (13.2)

A table test per op and kind from the table above, with a case that holds and one that does not, and the ordering properties on generated
versions (`16 == 16.0`; transitivity; `ge` and `lt` partition; `series n` equals `range [n, n+1)` for a one-component prefix; the
boundary `16.9.9` against `17`). Absent is unmet for every op. Each refusal code has a case, and unknown-op is refused, not skipped. Guest
scope: three images, each meeting a different constraint, none meeting all, is no match. Wire: a golden hello with `facts` is skipped by a
decoder of the previous crate version (the cross-version test of 13.6); a legacy-only hello still meets a scalar constraint; a
conflicting legacy entry is `invalid-hello`; a heartbeat whose ack was lost is repeated and a repeat is ignored; a snapshot over each limit
is refused; a version of exactly 39 bytes is accepted and 41 refused; a `guest` constraint on `vms`, `base_images`, `gpu_class` and a
namespaced key is `constraint-bad-scope`; a guest `os=linux` image never meets the worked example; a consumer given a server without the
`needs` feature sends no `needs` and fails closed. The kbf translation table is tested in kbf with the example above. GPUs: over a fleet of one `apple-m` host and several `gpus = 0`
hosts, a request with `gpus > 0` or `gpu_class eq apple-m` is granted only the GPU host; with the GPU host busy it queues and no
acquire is made for it; a VM job with a GPU index is refused.
