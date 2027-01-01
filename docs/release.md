# Releasing js-lease-server, js, js-agent, js-bundle and js-mdm

Releases are continuous. Nobody tags, and nothing is run by hand: every push to `main` that
changes code that ships is released as the next version and deployed, once it has built and its
unit tests have passed, and it reaches the farm once its black-box tests have passed (`blackbox`,
step 8a). The arm64 Debian package of `js-agent` is published, on the release and in the apt
repository, only once its Linux tests have passed natively on arm64 (`beta-linux-arm64`, step 6b).
The rest of `ci` (lint, deny, coverage, the privileged and live jobs) and the rest of the
beta stage (macOS) run beside the release or after it and never hold it back: a failure there opens
a `RELEASE-RED` issue (step 11) and is fixed forward.

## What happens on each merge to main

1. `ci` runs on the push, as for any push, and the `release` workflow (`.github/workflows/release.yml`)
   starts on the same push. It acts only on a push to `main`, and works on the commit pushed: the
   run's own `github.sha`.
2. Nothing in the release waits for `ci` or reports its result: a failing job of `ci` is that run's own
   red check. The one thing it reads of `ci` is the record of a run that has ended: `queue-run`
   looks up the merge group's run of the pushed tree for `unit-tests` (step 3). `ci` and every other check of a pull request run on Linux x86_64 alone: macOS and arm64 are the beta stage of this release (steps 6a and 6b; a pull request that changes `linux-arm64-tests.yml` runs that file's arm64 tests, step 6b). What macOS compiles is checked on the pull request all the same, from Linux: `ci`'s `lint` job runs clippy over the workspace's code and tests for `aarch64-apple-darwin`, the crates and features the beta stage tests (`cargo test -p xtask --test macos_clippy` holds the two lists together), so a change that breaks code under `cfg(target_os = "macos")` fails its pull request; nothing is linked and no macOS test runs there.
3. `plan` (`cargo xtask release plan`) decides at once whether to release and as which version
   (below). When there is nothing to release, the run builds, publishes and deploys nothing
   (`queue-run` and `unit-tests`, which start beside `plan`, still run).
   Beside it, once `queue-run` has answered, `unit-tests` runs the workspace's tests (those `ci`'s `test` job
   runs with `cargo nextest run --workspace`; not its `--ignored` live steps and not doctests), and
   with them the four longest test binaries of `js-sim-cell` (`faults`, `smoke`, `replay` and
   `whole_host_prepare`, built with `--features js-sim-cell/slow-families`) that `test` leaves out,
   under cargo-nextest, in eight shards on eight runners, with a Postgres service as in `ci`, each
   building from nothing. The shards are dealt by time, not by count: `cargo xtask coverage-shard`
   with the plan `.config/release-shards.toml` gives each shard some of the tests the plan names
   (the longest, by what each held of a runner in earlier release runs), longest first to the
   shard with the least so far, and an equal share of all the others, so that no shard gets more
   than its part of the long simulator scenarios. Each shard's build is a full one: it restores no Cargo cache (`ci`'s `test` job keeps none either, and builds the `dev`
   profile in five shards, where this run builds the `test` profile, whose opt-level overrides
   for the simulator and the server crates `ci` does not pay for).
   It starts once `queue-run` (`cargo xtask queue-run`, a checkout and a build of xtask) has answered whether the
   merge queue already tested this tree: when a run of `ci.yml` from a merge group of `main` has
   the pushed commit's tree, completed with success and passed its jobs `test` and
   `coverage-shard` (which between them run every test the shards run, `slow-families`
   included), on the run's first attempt and with `release.yml` (which pins nextest, the shards'
   one cache) unchanged by the push, each shard says which run it reused and skips its two test
   steps. The job still passes, so nothing after it changes: GitHub's implied `success()` is
   false below a skipped job, so `unit-tests` is never skipped for a reuse. Anything else (no
   such run, a record that cannot be read, a re-run) runs every test as before, and a
   `queue-run` that fails holds the release back as a failed shard does.
4. The `artifacts` job calls `.github/workflows/artifacts.yml` with that version; its jobs run in
   the same run, at the same commit. Its `build` stamps the version into the CI checkout, builds the binaries for
   `x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl` (`js-lease-server`, `js`, `js-agent`, `js-bundle`, `js-mdm`, for each of the two Linux architectures) and `aarch64-apple-darwin` (`js`, `js-agent`, `js-bundle`), each Linux target on a GitHub-hosted runner of its own architecture, checks that
   the Linux ones are static and that `--version` prints the release version, and packages them:
   `cargo xtask release stage` lays down the files of each archive (`crates/xtask/src/release/stage.rs`
   lists them) and `tar` makes it. The arm64 leg also packages the `js-agent` it
   built as a Debian package with `cargo xtask release deb` (below), which `dpkg-deb` then reads;
   the amd64 one is made by the job `deb-amd64` (below). Each Linux leg
   builds the `js-lease-server` it built into a container image with `cargo xtask release image`
   (below). The Apple silicon archives are built by the job `build-macos` on a hosted `macos-15`
   runner (`cargo xtask release macos-leg` builds the three binaries and checks each one's minimum
   macOS and version), or, when the repository variable `MACOS_ON_FARM` is `true`, by the call job
   `macos-farm` on a Mac of the build farm from a Linux runner ([mac-farm.md](mac-farm.md)); the two
   upload the same artifact and exactly one runs. `vm-files` (a call of `farm.yml`, [farm.md](farm.md)) has the build farm build the VM files of js-agent's amd64 package (`buck2 build //packaging/js-agent-vm:files --out <dir>`, `packaging/js-agent-vm/README.md`), which only the farm can build, and uploads the directory as the artifact `js-agent-vm-files` (not a release asset). `deb-amd64` needs `build` and `vm-files`, unpacks the released x86_64 `js-agent` binary and makes `js-agent_X.Y.Z_amd64.deb` with `cargo xtask release deb ... --vm <dir>`, which checks the package's VM files after writing it (`js_vm_image::payload_read::check`); `sums` needs it, so while the farm cannot be reached no `SHA256SUMS` is made and nothing is published. `js-mojo` (a call of `farm.yml` too) has the build farm build the Mojo `js` (step J5 of [design/mojo-jobscheduler.md](design/mojo-jobscheduler.md)) as komira's bundle tarball, `buck2 build //src/js_cli:js_release -c js.release_version=X.Y.Z --out <file>`, and uploads it as the artifact `dist-js-mojo`, which `sums` takes with the other release files. The build writes the archive only once its checks passed (`crates/js-mojo-release`): every library its ELF files need beyond glibc's is shipped in the archive, their run paths stay inside it, and its `bin/js --version` prints the release version. `sums` needs `js-mojo` too, so while the farm cannot be reached no `SHA256SUMS` is made. `sums` writes one `SHA256SUMS` over the archives, the Mojo archive, the two Debian packages and the two images.
5. artifacts.yml's `attest` attests every archive and Debian package with build provenance
   (`actions/attest-build-provenance`, from `SHA256SUMS`), after refusing sums other than the ones
   `sums` made and files that differ from them; it then attests each Debian package and each image
   alone and keeps the bundle of that attestation beside it as `<file>.sigstore.json`. Its `verify`
   then checks the attestations the way a user does (below), and each Debian package and each image
   from its bundle. The
   signer of every attestation is `.github/workflows/artifacts.yml`, not `release.yml`: the apt jobs
   below publish a package only after checking its attestation by that file.
5a. `turn` (`cargo xtask release turn`) takes the run's turn at publishing and deploying, once
   the build and every shard of the unit tests passed (see "Several merges at once" below). When
   it says the run is superseded, `publish` and everything after it are skipped and the run ends
   green.
6. `publish` creates the GitHub release for `vX.Y.Z` as a draft (its tag name `vX.Y.Z`, its target the
   commit), uploads the archives, the Debian packages, the images, their bundles and `SHA256SUMS` to
   it, and publishes it in one call. Publishing creates the tag `vX.Y.Z` on the commit. It refuses a
   Debian package or an image without its bundle. It leaves the macOS archives (`*-aarch64-apple-darwin.tar.gz`) out: step 6a adds them; and the arm64 Debian package (`js-agent_X.Y.Z_arm64.deb` and its bundle): step 6b adds it.

6a. The beta stage, the platforms other than Linux x86_64, runs its macOS jobs after `artifacts` and beside `publish` and everything after it (nothing of the Linux files, the Debian packages, the apt repository or `gamma` waits for its tests; the control-plane deploy and hostkeeper wait for its first install alone, through `blackbox`, step 8a). On the hosted `macos-15` runners it runs five jobs, each calling a workflow that holds `contents: read` (but `beta-macos-pkg`, which also grants `id-token: write` for its called workflow's call of `macos-farm.yml`, below): `beta-macos` (`beta.yml`: the workspace's tests on Apple silicon, all but the Linux-only crates js-contain, js-host-step and js-mdm, and js-mac-first-install, which the first-install job builds), `beta-macos-pkg` (`js-agent-macos-pkg.yml`, called with `secrets: inherit`, the one beta call given secrets, since a called workflow reads every secret it is not passed as empty: the installer package of the agent: `build` builds `js-agent` and an unsigned package in a job that names no secret (on a hosted runner, or, when `MACOS_ON_FARM` is `true` or a manual run sets `farm`, `build` and `build-update` are skipped and the call job `farm` has a Mac of the build farm build both, [mac-farm.md](mac-farm.md)); `sign-code`, in the environment `pkg-signing`, signs `js-agent` with the Developer ID Application identity (a hardened runtime, a secure timestamp, a fixed identifier) and fails, naming the secret, when a secret is not set; `package` makes the package of the signed program after `cargo xtask release check-code-signature` read it back, in a job that names no secret; and `sign` signs the package with the installer certificate, in the same environment, and skips with a notice when the installer certificate's secrets are not set; `pkg-upload` uploads the signed package once this job and `publish` passed, so that the deploy (step 10) gives it to the Macs, and uploads nothing when the package job failed, see "macOS" below), `beta-macos-first-install` (`js-agent-macos-first-install.yml`, after `beta-macos-pkg`, called with no secret: the first install of that unsigned package on the runner, the way hostkeeper does it, through hostkeeper's own installer and step runner, then the update hook's prepare, cutover, verify and cleanup as root with launchd loading the jobs, then a config package rolled over the installed agent (the config hook) and an update of the agent to a second package, the next patch version, which `js-agent-macos-pkg.yml`'s `build-update` job builds beside the first with the same local action and uploads as its own artifact for a day (no job signs it and no release takes it), by the ignored test `mac_first_install` of js-mac-first-install (a test-only crate); the lease server runs in the test process, the host certificate is minted by a test CA and the signature answer is the test's; it is one of the black-box tests `blackbox` needs (step 8a), and a manual run of `js-agent-macos-pkg.yml` on a branch runs it too), `beta-macos-probe` (`macos-probe.yml`: what the native runtime relies on, probed on the runner) and `beta-macos-isolation` (`js-agent-native-isolation.yml`: the two-run isolation test of the Mac slot accounts, as root, on a hosted Mac of its own, through `cargo xtask mac-root-tests --only native_isolation`; its failure makes the run red and `release-red` reports it, but nothing waits for it yet, see the workflow's header). When the first four and `publish` succeeded, `promote-macos` (`contents: write` alone, no repository code) adds the macOS archives to the published release; an archive the release already has must equal this run's byte for byte and is kept. `SHA256SUMS` lists them from the start, so until they are added `sha256sum -c --ignore-missing SHA256SUMS` is the check. A beta job that `promote-macos` needs (all but `beta-macos-isolation`) that fails leaves the release without the macOS archives and the run red, and `release-red` opens or comments on the RELEASE-RED issue; the release has been deployed already. Fix forward, or re-run the failed jobs and `promote-macos` adds them. Following the owner's rule, a pull request runs none of this (`cargo test -p xtask --test pr_linux_only`): a pull request that changes `release.yml` runs `plan` as a dry run on Linux x86_64 and builds nothing, since `artifacts.yml` names the arm64 and macOS runners. 
The tag is made last, by that one call, so a run that fails earlier leaves no tag and no public
release: at worst a draft, which only people who can write to the repository see. Re-run the failed
jobs from the run's page (below): the run continues the draft of the version, adds the files it
lacks, and replaces none of a published release (a differing file there fails the run; a stale or
differing draft is replaced).

The run releases its own commit even if `main` has moved on while it built: the attestation
records the commit the run is at, which is the pushed commit, so the files and the provenance agree.
`plan` refuses a commit that a later `v*` tag is past (a tag at a descendant of the commit): a later
release covers it, the version stays monotonic, and no tag lands on an older commit. `publish` checks
this again right before the publishing call: the latest `v*` tag, by version, must be a proper ancestor
of the commit (the compare API says `ahead`), or nothing is published.

Several merges at once. The workflow has no concurrency group (GitHub keeps one waiting run per group
and cancels the older one, which would drop releases), so every push starts its run at once and no run
is cancelled or replaced. The runs build and test side by side, each with its own version (below), and
take turns at publishing and deploying through `turn`:

- a run holds the turn from the start of its `turn` until its job `deployed` has ended; `deployed`
  runs whatever the publish and deploy jobs did (`always()`), so a failed deploy frees the turn too;
- `turn` waits while an older run (a lower run number) holds the turn, polling every 20 seconds;
- `turn` answers `go=false` when a newer run has reached its turn, or a release newer than its own is
  published: of several runs waiting, only the newest publishes and deploys, and the others end green
  without a release (their versions are never published);
- an older run never waits for a newer one, so the turns cannot deadlock.

A run whose build or unit tests fail never reaches `turn`, and holds nothing.

The two checks read tags differently, on purpose. `plan` looks only at `v*` tags merged into the commit;
`publish` compares against the highest `vX.Y.Z` tag of the whole repository, so it fails closed: a `v` tag
that is not on `main` (pushed by hand, or left on a side branch) blocks every release until it is removed
(see Recovery). A push to `main` of a fork runs this workflow in the fork, with the fork's own token, and
`gamma` stays off there without its variables.

The archives are made to be byte-identical when built again from the same commit: sorted file names,
the commit's time as modification time, numeric owner 0, `gzip -n`. The packages are too: their tar
headers carry no owner, name or time, and the zstd frame is a fixed encoder's output. A full re-run therefore uploads
the same files the first run did; if a build still came out different, the run fails at the
comparison rather than mix two builds (see Recovery).

A gap to know: a run superseded by a newer one is made up by the newer release, which contains its
change. If that newer run then fails at `publish` or later, nothing releases either change until the
next push that ships code. Nothing runs on a timer.

6b. `beta-linux-arm64` (`linux-arm64-tests.yml`, `contents: read`) runs the Linux tests of the crates
   of the arm64 Debian package on GitHub's hosted arm64 runner (`ubuntu-24.04-arm`), natively, after
   `plan` and beside the build and the unit tests: `cargo test` of every crate of this workspace in
   `js-agent`'s normal and build dependencies for `aarch64-unknown-linux-musl` (the one program the
   package holds), and of `js-lease-server` and `js-registry`, which the agent's tests start it
   against, with a Postgres service container as in the unit tests. `cargo test -p xtask --test
   release_workflow` derives that list with `cargo metadata --locked` and refuses a run line that leaves a crate
   out. The `#[ignore]`d tests (root and a prepared host: crun, XFS quotas, FUSE, KVM, podman, the
   egress namespaces; the S3-compatible store; macOS) do not run there, as they do not in the unit
   tests. When it and `publish` passed, `promote-arm64` (`contents: write` alone, no checkout) runs
   `xtask release promote` (built by `deploy-tool`, without write credentials) to add the arm64
   package and its bundle to the published release: it checks them against SHA256SUMS, uploads
   what the release lacks, and refuses a package the release already has with other bytes. The apt repository's first job,
   `testing-apt-read`, needs it as well, so a failing arm64 test puts the arm64 package neither on
   the release nor in the apt repository. The apt index carries both architectures in one signed
   write, so the amd64 package waits for it there too, and with it `check-apt`, `blackbox`, the
   control-plane deploy and `desired`: the farm is told nothing. The other files of the release,
   `gamma` and `pkg-upload` do not wait for it. Until it is added, `SHA256SUMS` lists the arm64
   package, so `sha256sum -c --ignore-missing SHA256SUMS` is the check. A pull request that changes
   `linux-arm64-tests.yml` runs it too (the one pull request job not on Linux x86_64, `cargo test -p
   xtask --test pr_linux_only`), so a change to its list or its steps is seen to pass on arm64
   before it merges.
7. The apt jobs (off until their settings exist, below) publish the two Debian packages into the
   suite `testing` of the apt repository at `https://packages.komira.ai/apt`; `check-apt` installs
   `js-agent` from that suite in a clean Ubuntu container on an amd64 and an arm64 runner; only when
   both installs passed are the same packages promoted into the suite `stable`
   ([The apt repository](#the-apt-repository)).
8. `gamma` (off until its variables are set, below) sets the release as the desired version of the
   service `js-server` on the update coordinator and waits for it to converge.
8a. `blackbox`, the gate before the farm: the black-box tests of the release, the published bytes
   started and driven from outside, after `publish`. They are one Buck2 target, `//:blackbox` (a
   `test_suite` in the root `BUCK` file whose `tests` are every `blackbox_test` of the repository
   but those held out while the released server fails them: the update hook's prepare, the
   install smoke, the released agent, the update hook, and the released server's placement, restart
   and queue, below; its recorded-load test is held out, in `BLACKBOX_HELD_TESTS` and the suite
   `//:blackbox_held` that runs it by name, until komira-ai/jobscheduler#1591 is fixed),
   named in `release.yml` alone: `blackbox` calls `farm.yml`, whose last step runs `buck2 test` of
   that target on the build farm in place of `buck2 build //:ci`, with `local: 0`
   ([farm.md](farm.md)), on the release's own js-agent package: `blackbox-package` reads its
   address, SHA-256 and size from the files `publish` uploaded (`cargo xtask release
   blackbox-package`, the package held to `SHA256SUMS`), and the step passes them as
   `-c blackbox.js_agent_url=... -c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...`,
   which each test of the agent runs on in place of the package it pins, and, the same way, the
   release's own js-lease-server tarball as `-c blackbox.js_lease_server_url=...
   -c blackbox.js_lease_server_sha256=... -c blackbox.js_lease_server_size=...`, which each test of
   the server in the suite (its restart and queue) runs on in place of the server release it pins
   (`blackbox-package` holds the tarball to `SHA256SUMS` too, and gives all six values or none).
   A test that fails fails the step.
   `cp-deploy-digest` (step 9) and `desired` (step 10) need it to pass, so a red black-box test
   tells the farm nothing, `release-red` (step 11) reports it, and the next fix is the next
   release. The black-box tests that are jobs of the release are the two others `blackbox` needs,
   and it runs only when both passed: `check-apt` (step 7: js-agent installed from the suite
   `testing` on amd64 and arm64) and `beta-macos-first-install` (step 6a: the release's macOS
   package installed for the first time on a hosted Mac through hostkeeper's installer and the
   update hook, then updated). A test that failed, or was skipped, holds it back: a release whose apt jobs are off (no settings, so
   `check-apt` is skipped) deploys nothing. So does a build farm that cannot be reached: nothing is
   deployed until it answers and the failed jobs are re-run. `blackbox`, `cp-deploy-digest` and
   `cp-deploy` each start their `if:` with `!cancelled() && !failure()` and name every job they
   wait for by `needs.<job>.result == 'success'`: GitHub's implied `success()` is false when any
   job up the chain was skipped, and the apt jobs' retry slots under `check-apt` are skipped on
   every release whose first write meets no conflict, so a job that left it to the implied
   `success()` would never run. `cargo test -p xtask --test release_workflow` holds the job,
   `blackbox-package`, the jobs around it and the suite (every `blackbox_test` in its `tests`)
   to this, and runs release scenarios (a normal release, an apt
   conflict resolved by a retry slot, a failed or skipped black-box test, a failed gate) through
   a model of that rule (`skip_rule`).
9. `cp-deploy-digest` and `cp-deploy` (off until their variables are set, below), once `blackbox`
   passed, deploy the release's
   linux-x86_64 image of `js-lease-server` to the control plane's Docker Swarm service `js-server`
   through docker-swarm-updater and wait for it to converge ([The control-plane
   deploy](#the-control-plane-deploy)).

10. `desired` (while the variable JS_AGENT_SETS_DESIRED is `true`) starts
   `.github/workflows/hostkeeper-desired.yml` with the release's version as soon as the suite
   `stable` lists the release, `blackbox` passed and `pkg-upload` has ended; that workflow sets the release as
   hostkeeper's desired version of `js-agent` ([Deploying through
   hostkeeper](#deploying-through-hostkeeper)). Then `deployed` ends the run's turn.
11. When any job of the run failed (the deploy path, the beta stage, the smoke bundle), `release-red`
   opens an issue titled `RELEASE-RED: jobscheduler <first failing job> failed on main at <commit>`
   with the label `main-red`, its body a `Run:`, a `Head:` and up to five `Failing:` lines, or
   comments those lines on the RELEASE-RED issue that is open. When a run that released had no job
   fail, `release-green` closes the open RELEASE-RED issues with a comment naming the commit and the
   run. Both hold `issues: write` and `actions: read` and run `gh` alone.

Each job holds only the permission it needs: `contents: read` for plan, build, deploy-tool, sums,
verify, the apt index jobs, `check-apt`, `smoke-bundle-pack` and `smoke-bundle-check` (plus `attestations: read` for verify), `id-token` and
`attestations` write for `attest`, `actions: read` and
`contents: read` for `turn`, `actions: write` alone for `desired`, `issues: write` and
`actions: read` for `release-red` and `release-green`, `contents` write for
`publish` (the tag and the release), `contents: read` and `id-token` write for the apt read and
write jobs (the token is exchanged for the apt publish role), `id-token` write alone for `gamma`
and for `cp-deploy` (the call of docker-swarm-updater's deploy workflow), `packages: write` alone
for `smoke-bundle-push` (the push of the smoke bundle), nothing for `cp-deploy-digest`.
The `artifacts` job of release.yml grants `contents: read`, the two writes of `attest` and
`id-token` write for the call of `macos-farm.yml` below, since a called workflow's jobs can hold no
more than the calling job grants; each job of artifacts.yml then asks for its own. In artifacts.yml
`attest` alone holds `id-token` write to sign; its call `macos-farm` also holds it, for the jobs of
`macos-farm.yml`, which join the build farm's network: their tokens name `macos-farm.yml`, not
artifacts.yml, as the workflow, so none can sign as the one signer hosts trust
([mac-farm.md](mac-farm.md)). `beta-macos-pkg` grants `id-token` write for the same reason. No job
that holds a write permission or the signing key compiles this repository's code: `gamma`,
`cp-deploy-digest`, `smoke-bundle-push` and the apt read, index and write jobs run the `xtask` binary that `deploy-tool` built in a job with no token and no secret, so
the build, whose scripts run code from the locked dependency set, never shares a job with the token
service's address, the cloud role or the key. The rules (SHA-pinned
actions, no permission at the top, `id-token` write in `attest`, the apt read and write jobs,
`gamma` and `cp-deploy` only, signing in artifacts.yml's `attest` only) are pinned by
`crates/xtask/tests/release_workflow`, and the apt jobs, the control-plane deploy and every grant of
`id-token` write (only under a push to main or a manual run, through the calls of other workflows
too) by `crates/xtask/tests/apt_workflow`.

## What is released

A push is released when a file that ships changed since the latest release tag. The set is computed
from the dependency graph (`cargo metadata`), not listed: the crates of `js-lease-server`, `js-cli`
(the `js` binary), `js-agent`, `js-bundle-cli` (the `js-bundle` binary) and `js-mdm`, and every workspace crate they depend on through normal or build
dependencies. Every file of those crates ships (`src/**`, `Cargo.toml`, `build.rs`, a sample
configuration compiled in with `include_str!`) except `tests/`, `benches/`, `examples/` and markdown;
so do the root `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml` and everything under `.cargo/`,
`packaging/js-lease-server/updater.d/js-lease-server.toml`, the host updater's declaration, which the
Linux `js-lease-server` archives carry as they are, and the files the Debian package of `js-agent`
is made of, which `release deb` compiles in: those under `packaging/js-agent/deb/` (markdown aside)
and `packaging/js-agent/js-agent.service`, `packaging/js-agent/tmpfiles.conf` and
`packaging/js-agent/crun_host_setup.sh` (`DEB_DIRS` and `DEB_FILES` in `crates/xtask/src/release.rs`),
and the smoke bundle's tree and recipe under `packaging/js-smoke-bundle/` (its README aside), which
the release publishes ([The smoke bundle](#the-smoke-bundle)).

The VM files of js-agent's amd64 package ship too (`packaging/js-agent-vm/README.md`):
js-vmm, the guest image with the guest agent `kbf-guest` in it, and the build that makes them. Every
file under `images/vm-guest/` and `packaging/js-agent-vm/` ships (their READMEs aside), and so do the
workspace crates the build files there name by `release_bin("<crate>", "<binary>")`, read by `plan`
from the build itself rather than from a list of its own: today `js-vmm`, `js-guest` (the guest
agent) and `js-vm-image` (the tool that builds the image and the overlay's init), each with the
workspace crates it depends on, by the same rules as the crates above (source ships; `tests/`,
benches, examples and markdown do not). A `release_bin(` whose crate is not a plain string literal,
or names a crate that is not a workspace member, fails the plan (the run goes red) rather than ship
less (`crates/xtask/src/release/vm_build.rs`). The Buck2 setup the build runs in (`.buckconfig`, the
root `BUCK`, `buildrules.bzl`, `buildrules.lock.bzl`, which `buildrules sync` writes from the shipped
`Cargo.toml` and `Cargo.lock`, and the toolchains) does not ship: a change to it alone releases nothing.

A file in one of the excluded places still ships when a shipped source compiles it in. `plan` reads
the `include_str!`, `include_bytes!` and `include!` calls of every shipped `.rs` file (not those
under `tests/`, `benches/` or `examples/`), resolves each path from the source file, and counts that
file as shipped wherever it is: an `include_str!("../help.md")` makes `help.md` release. The path must
be a plain string literal; `concat!`, `env!`, a raw string or an escape in an include fails the plan
(the run goes red) rather than guess what is compiled in.

A change that moves a shipped file out of a shipped directory, or deletes one, releases: the old path
is a change of the crate.

These do not release: `docs/**` and every `*.md`, `.github/**`, a crate's `tests/`, benches and
examples, and the crates that neither a shipped binary nor the VM files' build depends on (`xtask`,
`js-coverage`, `js-conformance`). A push that changes only those releases nothing: its run has `plan`, the unit
tests and the wait for `ci`, and no build. A later push that does
ship releases everything since the latest tag, including code an earlier push left unreleased.

## Which version

The next version is the latest `vX.Y.Z` tag (by version order) that is merged into the commit, with
its patch number raised by the number of first-parent commits from that tag to the commit
(`git rev-list --count --first-parent <tag>..<commit>`): one for the commit right after a release,
three for the third. Runs that build at once therefore never take the same version, whichever tags
first, and versions rise along `main`. A version whose run was superseded, or whose commit shipped
nothing, is never released, so the published versions have gaps. A higher tag that is not an ancestor of the commit (on another
branch, or pushed by mistake) is not a release of this history and is ignored. With no tag yet it is
the workspace version.

To release a minor or major version, merge a pull request that raises the workspace version in
`Cargo.toml` (`[workspace.package] version`) above the latest tag, for example to `0.2.0`. The next
release that ships code uses that version as it is (the pull request changes `Cargo.toml`, so it
ships and releases itself), and the releases after it count patches from it, by first-parent commits
as above. Two runs that start while the workspace version is above the latest tag both take it; the
later one's `publish` refuses the tag the earlier one made, and the next push releases its change. A
workspace version at or below the latest tag changes nothing, so the version in `Cargo.toml` need
not be kept up to date for patch releases.

The release version is not committed. `build` runs `cargo xtask release stamp --to X.Y.Z` in its
checkout, which sets the `[workspace.package] version` in `Cargo.toml` and the version of each
workspace package in `Cargo.lock`, so `cargo build --locked` accepts the files and every binary prints
the release version with `--version`. A build from the repository itself prints the workspace version.

## Assets

For version `X.Y.Z`:

| Asset | Contents |
|---|---|
| `js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.tar.gz` | the `js-lease-server` binary, `LICENSE` and `updater.d/js-lease-server.toml`, the host updater's declaration (below) |
| `js-X.Y.Z-x86_64-unknown-linux-musl.tar.gz` | the `js` binary and `LICENSE` |
| `js-agent-X.Y.Z-x86_64-unknown-linux-musl.tar.gz` | the `js-agent` binary and `LICENSE` |
| `js-X.Y.Z-aarch64-apple-darwin.tar.gz` | the `js` binary for Apple silicon Macs and `LICENSE` |
| `js-agent-X.Y.Z-aarch64-apple-darwin.tar.gz` | the `js-agent` binary for Apple silicon Macs and `LICENSE` |
| `js-mdm-X.Y.Z-x86_64-unknown-linux-musl.tar.gz` | the `js-mdm` binary and `LICENSE` |
| `js-bundle-X.Y.Z-x86_64-unknown-linux-musl.tar.gz` | the `js-bundle` binary (packs, prints, verifies and pushes darwin bundles) and `LICENSE` |
| `js-bundle-X.Y.Z-aarch64-apple-darwin.tar.gz` | the `js-bundle` binary for Apple silicon Macs and `LICENSE` |
| `js-lease-server-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the `js-lease-server` binary for arm64 Linux hosts, `LICENSE` and `updater.d/js-lease-server.toml`, as in the x86_64 archive |
| `js-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the `js` binary for arm64 Linux hosts and `LICENSE` |
| `js-agent-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the `js-agent` binary for arm64 Linux hosts and `LICENSE` |
| `js-bundle-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the `js-bundle` binary for arm64 Linux hosts and `LICENSE` |
| `js-mdm-X.Y.Z-aarch64-unknown-linux-musl.tar.gz` | the `js-mdm` binary for arm64 Linux hosts and `LICENSE` |
| `js-X.Y.Z-linux-x86_64.tar.gz` | the client `js` built from Mojo (step J5 of [design/mojo-jobscheduler.md](design/mojo-jobscheduler.md)): komira's bundle, the launcher `bin/js`, the program and its libraries under `lib/`; needs glibc 2.34 or newer and an x86-64-v3 CPU; for operators to try against the Rust server; the Rust `js` archives stay the supported client |
| `js-agent_X.Y.Z_amd64.deb` | the Debian package of `js-agent` for x86_64 Linux hosts (below); it carries the VM files (`js-vmm`, Firecracker and the guest image), which the build farm builds |
| `js-agent_X.Y.Z_arm64.deb` | the Debian package of `js-agent` for arm64 Linux hosts; it carries no VM file |
| `js-agent_X.Y.Z_<arch>.deb.sigstore.json` | for each of the two Debian packages, the Sigstore bundle of its own build provenance attestation |
| `js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar` | the `js-lease-server` container image for x86_64 Linux hosts, an OCI image layout that `docker load` reads (below) |
| `js-lease-server-X.Y.Z-aarch64-unknown-linux-musl.oci.tar` | the same image for arm64 Linux hosts |
| `js-lease-server-X.Y.Z-<target>.oci.tar.sigstore.json` | for each of the two images, the Sigstore bundle of its own build provenance attestation |
| `SHA256SUMS` | SHA-256 of every archive, the two Debian packages and the two images (not of the bundles) |

Each archive unpacks to a directory named like the archive without `.tar.gz`.

The Linux `js-lease-server` archives, of both architectures, also hold `updater.d/js-lease-server.toml`,
the declaration the host updater loads the hook's rights from
(`packaging/js-lease-server/updater.d/js-lease-server.toml`; the updater's own install step puts it
in `/etc/updater.d` from a verified release, after checking it asks for no more than the approved
one). It sits beside the binary, at the name kbf's release unpacker takes a declaration by
(`updater.d/<binary>.toml`), and the attestation of the archive covers it. Its `signer` is this
repository's `artifacts.yml`, the workflow that signs every release file. A host whose
`/etc/updater.d/js-lease-server.toml` still names `release.yml` refuses the releases signed by
`artifacts.yml`: set that line to `workflow = "artifacts.yml"` on the host.
`crates/xtask/tests/js_lease_server_declaration.rs` reads it as the declaration's shape and with the
hook's own reader, and `crates/xtask/tests/release_stage.rs` fails if the archive leaves it out.
What the server's hook does is in [lease-server-update.md](lease-server-update.md). The `js-agent`
archives carry no declaration: the agent is updated through hostkeeper (below).

### The Debian package of js-agent

`js-agent` is a hostkeeper service, named `js-agent`, installed on a Linux host from its Debian
package by hostkeeper's `apt` installer. `build` makes the arm64 package, and `deb-amd64` the amd64 one, from
the binary built for that architecture, with
`cargo xtask release deb --binary <path> --version X.Y.Z --platform linux-x86_64|linux-arm64 [--vm <dir>] --out dist` (`crates/xtask/src/release/deb.rs`), and `dpkg-deb` reads its
control and its files back:

| File | Mode | From |
|---|---|---|
| `/usr/bin/js-agent` | 0755 | the release binary, byte for byte |
| `/usr/lib/systemd/system/js-agent-crun.service` | 0644 | `packaging/js-agent/deb/js-agent-crun.service`, the agent run with crun |
| `/usr/lib/systemd/system/js-agent-crun-gpu.service` | 0644 | `packaging/js-agent/deb/js-agent-crun-gpu.service`, the oneshot that writes the GPU drop-in |
| `/usr/lib/systemd/system/js-agent-crun-scratch.service` | 0644 | `packaging/js-agent/deb/js-agent-crun-scratch.service`, the oneshot that makes and mounts the scratch filesystem, or takes the one there |
| `/usr/lib/systemd/system/jobscheduler.slice.d/10-js-agent.conf` | 0644 | `packaging/js-agent/deb/jobscheduler-slice.conf`, the memory setting of the unit's slice: `MemoryMin=512M` for the agent, and no memory limit on the jobs |
| `/usr/lib/tmpfiles.d/js-agent-crun.conf` | 0644 | `packaging/js-agent/deb/tmpfiles.conf`, the directories of the unit, the package's one tmpfiles.d file |
| `/usr/lib/sysusers.d/js-agent.conf` | 0644 | `packaging/js-agent/deb/sysusers.conf`, the job user `jsjob` of the unit and the VM user `jsvm` |
| `/usr/lib/systemd/system/js-agent.service` | 0644 | `packaging/js-agent/js-agent.service`, the agent run through Docker or Podman on a host without hostkeeper |
| `/usr/share/js-agent/crun_host_setup.sh` | 0755 | `packaging/js-agent/crun_host_setup.sh`, the held host setup script |
| `/usr/share/js-agent/tmpfiles.conf` | 0644 | `packaging/js-agent/tmpfiles.conf`, the directories of that unit, which its `ExecStartPre` applies (outside tmpfiles.d, so boot reads only the crun unit's file) |
| `/usr/share/doc/js-agent/copyright` | 0644 | `LICENSE` |
| `/usr/bin/js-vmm` | 0755 | amd64 with `--vm` only: the VM driver helper (`crates/js-vmm`), built on the build farm |
| `/var/lib/js-vm/base/manifest.json`, `rootfs.ext4`, `vmlinux` | 0644 | amd64 with `--vm` only: the guest image `//images/vm-guest:blackbox` |
| `/var/lib/js-vm/bin/firecracker`, `jailer` | 0755 | amd64 with `--vm` only: the Firecracker v1.18.0 release binaries |
| `/var/lib/js-vm/bin/manifest.json` | 0644 | amd64 with `--vm` only: the SHA-256 of `firecracker` and `jailer` |
| `/usr/share/js-agent/vm/SHA256SUMS` | 0644 | amd64 with `--vm` only: the SHA-256 of every store file, which `postinst` checks |
| `/usr/share/js-agent/licenses/firecracker/LICENSE`, `NOTICE`, `THIRD-PARTY` | 0644 | amd64 with `--vm` only: Firecracker's licence files |

The package is `js-agent`, version `X.Y.Z`, architecture `amd64` or `arm64`. Its dependency,
`systemd | systemd-standalone-sysusers` (the binary is static), provides the `systemd-sysusers` its
one maintainer script, `postinst` (`packaging/js-agent/deb/postinst`), runs to make the job user
from the package's sysusers file and to give it a subordinate uid and gid range where it has none
(`packaging/js-agent/deb/README.md`), which the update hook's `prepare` of a first install also makes,
with the same rules. On `configure` on a host booted with systemd it also runs `systemctl daemon-reload`
and then `systemctl set-property --runtime jobscheduler.slice MemoryMax=infinity`, which clears the
`MemoryMax=85%` an older package's drop-in gave the running slice (gone at the next boot, when the
drop-in, with no limit, applies); a call that fails is said on standard error and fails nothing. Nothing enables or starts its units. The release's amd64 package, made with `--vm`, also carries the VM files
(the last six rows), also depends on `e2fsprogs` (`mkfs.ext4` makes each run's disks), and conflicts with and
replaces `js-vm-payload`, the separate package it supersedes; its `postinst` checks, on `configure`, the SHA-256 of every
store file against `/usr/share/js-agent/vm/SHA256SUMS` and fails the install naming a file that differs. After writing the package
the verb checks those files (`js_vm_image::payload_read::check`). The arm64 package carries no VM file (Firecracker's pinned
archive and the guest image are x86_64), and an arm64 agent given the VM flags serves containers only. hostkeeper runs
`js-agent-crun.service` (the manifest's `run` unit, below); `js-agent.service` is the unit of a host
that installs the package by hand and starts it as that unit's header says. The bytes depend
only on the binary and the packaging files: root-owned entries, a fixed modification time, sorted
names, gzip without a name. The verb refuses a version that is not `X.Y.Z`, a binary that does not
carry the version's `--version` line, and a file that is already there. The package carries no
server address, pool, token or host name: the host's own flags are in `/etc/js-agent/flags` (read
with `--flags-file`), which names the host's certificate and key (`--host-cert` and `--host-key`; hostkeeper keeps them, and the host group's config package names them in the flags file). The agent is admitted by that certificate alone (`packaging/js-agent/deb/README.md`).

The `.deb` replaces the hostkeeper archive package of earlier releases (`js-agent-X.Y.Z-<platform>.tar.zst`
and `js-agent-index.json`): hostkeeper installs native packages only. The pull-request check
`.github/workflows/js-agent-deb.yml` builds the x86_64 package the same way, without `--vm` (a pull request has no build farm files, so it is js-agent alone), on every pull request
that changes a crate, the lock file, the toolchain or the packaging, and publishes nothing.

### The js-lease-server image

`build` makes an image of the `js-lease-server` it built for each Linux target, with
`cargo xtask release image --binary <path> --version X.Y.Z --target x86_64-unknown-linux-musl|aarch64-unknown-linux-musl --out dist`
(`crates/xtask/src/release/server_image.rs`). The file is an OCI image layout in a tar: `oci-layout`,
`index.json`, the blobs under `blobs/sha256/` (the manifest, the config and one gzip layer) and a
`manifest.json` that engines older than the OCI layout read, which names the same config and layer.
`docker load -i` reads it; so does anything that reads an OCI layout from a directory once the tar is
unpacked.

The layer holds two files and the directories above them, all owned by `root`:

| File | Mode | From |
|---|---|---|
| `/usr/local/bin/js-lease-server` | 0755 | the release binary, byte for byte |
| `/usr/share/doc/js-lease-server/LICENSE` | 0644 | `LICENSE` |

Nothing else is in the image: no shell, no libraries (the binary is static musl) and no certificate
bundle. The server does not read the system's certificates. Its calls to the cloud providers' APIs and
the Tailscale API trust the public roots built into the binary, so they need nothing mounted; the
root certificate of the state store's TLS (`verify-ca` and `verify-full`) is the file the store URL
names with `sslrootcert`, which the operator mounts into the container.

The config runs `/usr/local/bin/js-lease-server` as the numeric user and group `65532:65532` (the
image has no `/etc/passwd`) from `/`, with `SIGTERM` as the stop
signal, and gives the program no command: the server's flags follow the image in `docker run`. It
exposes no port, because the server listens where its flags say (`--listen` is the loopback by
default, and a listener off the loopback needs TLS), and declares no volume. The labels are
`org.opencontainers.image.version` (`X.Y.Z`), `org.opencontainers.image.source` (this repository) and
`org.opencontainers.image.licenses` (`Apache-2.0`). The config has no creation time, so the bytes depend
only on the binary, the version and the target: root-owned entries, a fixed modification time, sorted
names, gzip without a name or a time. The verb refuses a target other than the two, a version that is
not `X.Y.Z`, a binary that does not hold the version as text, and a file that is already there. It
prints the file's SHA-256 and size and the image's digest.

The image has no name and no tag. It is identified by its digest: the `sha256` of the manifest that
`index.json` names. Read it from the tar, or from the line `release image` printed:

```sh ignore (names a release OCI tarball by a placeholder version that readers download)
tar -xOf js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar index.json
```

`manifests[0].digest` is `sha256:<hex>`; `manifests[0].platform` says `linux/amd64` or `linux/arm64`. On
an engine that uses the containerd image store, `docker load` reports that same digest as the image
ID. Deploy by that digest, not by a tag the image does not have.

#### Running the image

What a deployer gives the container, and what it can expect back. The server's flags, with their
defaults and refusals, are documented in `crates/js-lease-server/src/lib.rs` ("Flags"); this is
what changes when the server runs in a container.

**Command.** The entrypoint is `/usr/local/bin/js-lease-server` and the image has no command, so
everything after the image in `docker run` is the server's flags: either the flags themselves or
`--config <path>`, the one file that replaces them. The server's own required settings apply
(`--boot`, `--state-file`, `--token-file`, `--agent-pool-config` or the file's `[[pool]]`, and
`--store` where the state is kept in a store). The image adds no flag and no environment variable.

**Network and ports.** The image exposes no port: each listener is where its flag puts it.

| Flag | Default | Serves | Note for a container |
|---|---|---|---|
| `--listen` | `127.0.0.1:7300` | the API, the agents, `GET /healthz` | an address off the loopback needs `--tls-cert` and `--tls-key`. With the default, run on the host's network or nothing outside the container reaches it |
| `--job-listen` | off | the job service | same TLS rule |
| `--metrics-listen` | off | `GET /metrics` | a private address |
| `--ready-listen` | off | `GET /readyz`, `GET /readyz/sizes` | the loopback only: the probe must run in the container's network namespace (the host's network, or a sidecar in the same namespace). The image has no shell and no HTTP client, so an engine `HEALTHCHECK` that runs a command inside it cannot be used |

**Files and volumes.** The image declares no volume and runs as `65532:65532`. Mount:

| What | Mode in the container | Why |
|---|---|---|
| the directory of `--state-file` | read-write, owned by `65532` | the server writes `<path>.agents`, `<path>.scaler`, and, without `--store`, `<path>.jobs` and, unless `--usage-db` puts it elsewhere, `usage.db` beside them (with `--store` the job store and the usage rows are in the database). This is the state that must outlive the container |
| `--usage-db`'s directory, when it is not that one | read-write, owned by `65532` | the usage file |
| `--token-file`, `--client-token` files, `--store`, `--tls-key` | read-only, owned by `65532`, mode 0600 or 0400 | the server refuses a secret file that is not owner-only. For `--tls-key` a symbolic link, as secret mounts make, is followed and the file it leads to is checked |
| `--agent-pool-config` or `--config`, `--tls-cert` | read-only | |
| the store's `sslrootcert`, or the directory of a Postgres Unix socket | read-only | the store URL names them |

**Readiness and health.** Two routes answer two questions:

- `GET /readyz` on `--ready-listen`: 503 `waiting for the store's writer lock` while another process
  holds a SQLite store's file lock (a Postgres store has none), 503 `starting` until every listener serves, 200 `ready`, then 503 `draining` from SIGTERM
  until the process exits. Route traffic to a container only while it answers 200. With
  `--ready-listen` and a SQLite store, a server whose store's file lock is held waits for it instead of
  exiting. Over Postgres a replacement is started before the old process stops and both serve.
- `GET /healthz` on `--listen`: 200 `ok` while the tick loop runs; 503 `tick loop stopped`, or 503
  `store unreachable` once the store paths have failed for `--store-unreachable-after`. It says
  nothing about a lock: a Postgres store has none.
- `GET /readyz/sizes` on `--ready-listen`: 503 `teaching` while the server is still reading the
  ended jobs its start rebuilds the job sizes from (it answers `/readyz` 200 before that read ends,
  and until it ends a job that books nothing is sized from the newest runs the start read alone), then 200 `taught`, or
  200 `nothing to teach` or `not taught: ...` when there was nothing to read (a start that loaded the
  job sizes the last server kept in the store reads none) or the read failed or was stopped. Replacing a server that answers `teaching` starts that read over in the new one, so
  a deploy can wait for a 200 here, with a bound, before it replaces the running server. Do not use
  it as the health check: a server that teaches serves.

**Stopping.** The stop signal is `SIGTERM` (ctrl-c's `SIGINT` does the same). The server answers
`/readyz` 503 `draining` at once and keeps serving the job service for `--drain-hold` (`15s` by default), so a proxy that polls `/readyz` takes it out of rotation while requests still succeed. The agents leave at the signal: the listener that serves the agent routes (`server.agent_listen`, or `--listen` with every route on it when they share it) takes no new connection and closes each one once it has answered, a held heartbeat or dispatch poll is answered at once, a dispatch poll that has already claimed its messages is answered with them and its claim is committed (it finishes within `--drain-timeout`, which the stop timeout below covers), and the server places no more jobs and claims no more dispatch messages, so each agent's next heartbeat or poll reaches the server that took over (which serves its session from the host's row, so it says no hello again, and it keeps its runs) or, with none, retries with its backoff. Then it stops
accepting, gives the requests in flight `--drain-timeout` (`10s` by default) to finish, cuts what is
still open, ticks once more and exits 0. Give the engine a stop timeout longer than `--drain-hold`
plus `--drain-timeout` plus that last tick, for example `docker stop --time 40` with the defaults, so the engine's `SIGKILL` never cuts the drain. A
signal while the server waits for the lock or starts ends it at once with status 0, without taking
the lock.

**Exit status.** 0 after a stop. 2 when the start is refused: a bad flag or file, the store
unreachable, or (without `--ready-listen`, on SQLite) another process holding the store's file lock. Do not
restart a container in a loop on 2: the same flags are refused again. 1 when the server stops on its
own while running.

**Servers per store.** Over Postgres any number of servers serve one store at once (one in steady state,
two while an update starts the new server before it stops the old): none is the leader, and the store's
transactions keep them from placing one job twice or over-booking a host. A SQLite store is written by one
process: its file lock lets one in, and with `--ready-listen` a second server waits and answers 503 until the
first lets the lock go.

An example, with the server on the host's network, its state in `/var/lib/js-lease-server` and its
flags in a file under `/etc/js-lease-server`, run by the image ID `docker load` printed (the manifest's digest on an engine with the containerd image store):

```sh ignore (needs docker, a release tarball, host mounts and an image id placeholder)
docker load -i js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar
docker run --name js-lease-server --network host --stop-timeout 30 \
  -v /var/lib/js-lease-server:/var/lib/js-lease-server \
  -v /etc/js-lease-server:/etc/js-lease-server:ro \
  sha256:<image id> \
  --config /etc/js-lease-server/server.toml
```

with the `[server]` table of `server.toml` setting `state_file = "/var/lib/js-lease-server/state"`,
`ready_listen = "127.0.0.1:<port>"` and the rest of the server's settings.

### The apt repository

The packages are published into the shared apt repository at `https://packages.komira.ai/apt` (an S3
bucket behind a CDN; component `main`, architectures `amd64` and `arm64`), in two suites over one
pool: `testing` first, then `stable`. The pool path of this repository's packages is
`pool/jobscheduler/`, the one prefix its publish role may write to (besides the suites' indexes). The
jobs are tierstore's (`crates/xtask/src/channels`, `cargo xtask channels ...`); they keep the entries
of every other product of the repository as they are.

| Job | Environment | What it does |
|---|---|---|
| `testing-apt-read` | `apt-publish` | assumes the publish role through the job's OIDC token (`channels assume`) and reads the suite's index and the ETag of each file from the bucket (`channels apt read`) |
| `testing-apt-index` | `apt-signing` | checks the two packages against `SHA256SUMS` and their attestation by artifacts.yml at this commit, merges them into the index read (`channels apt index`) and signs `Release` (`InRelease`, `Release.gpg`) with the repository's subkey (`channels apt sign`), which it then removes |
| `testing-apt-write` | `apt-publish` | checks the packages again, uploads each once to the pool (never over other bytes), writes the signed index with `If-Match` on the ETags read, and invalidates `/apt/dists/*` on the CDN (`channels apt write`) |
| `check-apt` | none | on an amd64 and an arm64 runner, in a clean Ubuntu container pinned by digest: adds the repository with its keyring, installs `js-agent=X.Y.Z` from `testing`, and checks the version, the files, that the agent's own start check accepts the job user `jsjob` (a system account with no home and no login) and its subordinate uid and gid ranges, that nothing is enabled and that nothing runs (`channels check-apt`) |
| `stable-apt-read`, `stable-apt-index`, `stable-apt-write` | as above | only when `check-apt` passed on both: read both suites, list in `stable` the entries `testing` holds for this version, held to the digests of `SHA256SUMS` (`channels apt promote`), sign, and write the index alone (`--no-pool`): `stable` serves the very bytes `testing` was checked with |

No job holds both the signing key and the cloud role. A write that loses the race for the shared
index to another product's release (an `If-Match` that fails) says so (`conflict=true`) and the next
attempt reads, merges, signs and writes again: each suite has three attempts (`-2` and `-3` jobs);
the third fails the run if it loses too. Each read, index and write job first runs `channels gate`
on its settings: with none of them set it does nothing and passes (a notice), with some of them set
it fails naming the missing ones. With nothing written to `testing`, `check-apt` and the promotion to
`stable` do not run.

What the project owner sets (Settings, Environments; both restricted to `main`):

| Environment | Variables | Secrets |
|---|---|---|
| `apt-publish` | `APT_PUBLISH_ROLE_ARN` (the role this repository's release assumes; it may write `apt/pool/jobscheduler/` and the suites), `APT_BUCKET`, `APT_DISTRIBUTION_ID` (the CDN distribution), `APT_HOSTNAME` (`packages.komira.ai`) | none |
| `apt-signing` | `APT_GPG_FINGERPRINT` (the signing subkey; several, comma-separated, during a rotation) | `APT_GPG_PRIVATE_KEY`, `APT_GPG_PASSPHRASE` |

To install the agent by hand from the repository:

```sh ignore (installs a package as root on a Debian host with curl, apt-get and writes under etc)
curl -fsSL https://packages.komira.ai/apt/komira-archive-keyring.gpg -o /usr/share/keyrings/komira-archive-keyring.gpg
cat > /etc/apt/sources.list.d/komira.sources <<'SOURCES'
Types: deb
URIs: https://packages.komira.ai/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/komira-archive-keyring.gpg
SOURCES
apt-get update && apt-get install js-agent
```

### Deploying through hostkeeper

`.github/workflows/hostkeeper-desired.yml` sets the desired version of the hostkeeper service
`js-agent` on hostkeeper's coordinator, through hostkeeper's reusable workflow `set-desired.yml`
pinned at a hostkeeper release (its `hkctl` is downloaded and its attestation checked before any
step holds a token). It is started with a version (`workflow_dispatch`): by the job `desired` of a
run of `release` on `main`, with the version that run published, as soon as the suite `stable` lists
it, `blackbox` passed and `pkg-upload` has ended (so the farm moves after the release's black-box
tests passed, but before the rest of the run's beta stage and `ci` have finished, and whatever they
say), or by hand from `main` (a rollback may name an older version). Its runs share
one concurrency group: one runs at a time, and a newer waiting run replaces an older waiting one. A
rollback started while release runs are still deploying can be replaced by theirs, or override them;
start it again once they have deployed. Its `check` job (`cargo xtask release desired`,
`crates/xtask/src/release/desired.rs`) refuses a release unless the suite `stable` lists both of
its js-agent Debian packages, read through the CDN as a host reads it, with the digests of its `SHA256SUMS`,
and writes the release's targets: for each of `linux-x86_64` and `linux-arm64` one `apt` entry
naming the host's repository entry `komira-stable`, the Debian version `X.Y.Z`, the package's
SHA-256 as the pin, and the manifest:

| Manifest field | Value |
|---|---|
| `package` | `js-agent` |
| `hook.command` | `/usr/bin/js-agent update-hook` (hostkeeper runs it from the staged copy of the package) |
| `hook.drain`, `hook.resume` | `drain`, `resume`: the words of the two maintenance steps hostkeeper calls around a run that needs the host quiet (see below) |
| `hook.timeoutSecs` | prepare 3900, cutover 4320, verify 615, rollback 8220, cleanup 120; no uninstall: hostkeeper refuses an uninstall order of the agent |
| `hook.verifyDeadlineSecs`, `hook.cleanupRetries` | 9000, 3 |
| `run` | `js-agent-crun.service` |
| `healthUrl` | `http://127.0.0.1:7311/healthz`: the route of the agent's `--health-listen` in the package's unit (a test holds the two equal). hostkeeper probes it once per round and reports the service unhealthy unless it answers `2xx`; the agent answers `503` while it or the lease server holds a taint on the host, so a tainted host is shown as unhealthy and holds a rollout's bake |
| `params` | the inputs of `js-agent update-hook` (`js_agent::update_hook::params::KEYS`): the unit, the hook's state directory, hostkeeper's `current` link, the flags file, the state root, the runtime, the cordon and drain bounds and the step bounds |
| `minHostkeeper` | `0.1.225`, the first hostkeeper whose daemon runs a native entry's hook command |
| `installerBounds` | stage 600, activate 300, remove 300 |

The update steps do not drain a host whose agent can hand its jobs over (a crun host whose running
agent prints `stops: drain handover` in `js-agent --version`, with the unit unchanged (see below)
and, where the flags file sets an `--egress` ceiling, `egress-handover` on the `stops:` line of
both the running and the staged agent): `prepare` neither cordons nor waits. When both agents also
list `in-place` on that line, `cutover` and `rollback` hand the jobs over in place: they write the
handover file in the agent's state root and send SIGHUP to the unit's main process, and the agent
hands over and runs its program again as the same process, and the hook waits until the agent has
removed the file. Otherwise they write the file before they stop the unit, so the stopping agent
exits within seconds leaving its jobs to the agent started next, which adopts them; that is allowed
only on a systemd older than 258, and a host with a newer systemd (or whose `systemctl --version`
cannot be read) whose agents do not both list `in-place` drains instead (systemd 258 starts a
service's first process in the unit's own cgroup, which the jobs a stop leaves keep from taking
one). A unit that changes only in the memory keys or `--supervisor-memory-min` hands over by stop
and start; other unit changes drain. Under an egress ceiling each job's wiring stays in the kernel
and its record in the state root's `egress` directory, from which the new agent takes the wiring
over (docs/runbooks/crun-host-setup.md, "Agent updates while jobs run"). A start that fails after
the cutover says in its report that the staged release is installed and its agent is not running; a
rollback whose start fails says that the previous release is installed again but its agent is not
running. The timeouts above cover the drain of any other host, and the in-place wait is bounded by
the cutover's and the rollback's stop bounds.

The two maintenance steps. `drain` writes the hold file in the agent's state root, cordons the
host on the lease server and returns once the host is idle (no lease, no running job, not
releasing, no mark). It has no bound unless the run gives a deadline; once the deadline passes
with the host not idle it puts the host back and exits 75 with the reason `drain_deadline`. A host
that is idle succeeds whatever the deadline. The hold file carries its own end (`expires_unix`,
six hours after `drain` last wrote it; a waiting `drain` writes it again at least hourly): an
agent that finds it past its expiry treats the host as not held, so a run that is forced or
abandoned between the two steps gives the host back by itself. `resume` removes the hold file and lifts the cordon,
unless the host was cordoned before `drain`; when the host's facts changed since `drain` and the
host is idle it restarts the agent first. `resume` on a host that has no hold file changes
nothing and does not call the lease server.

A hostkeeper coordinator older than komira-ai/hostkeeper#468 refuses a manifest with these two
fields on its JSON gateway (it refuses unknown fields), so a hostkeeper release carrying that
change must be deployed before a js-agent release with these fields sets `desired`. A daemon that
predates the two steps ignores the fields and never runs them, so `minHostkeeper` is not raised
for them.

When the release's signed Mac package is published (`--pkg-url`, below) the targets also hold a
`macos-arm64` entry of the installer `macos-pkg`, with the Mac form of this manifest; when it is not,
there is no `macos-arm64` entry and the Linux targets are what they were. The set does not wait for
the fleet: the coordinator rolls the version out by its own plan.

**Which hosts.** Every deployment of hostkeeper targets a host group (hostkeeper's
`docs/design/hostgroups.md`), which the call names with the `host_group` input of `set-desired.yml`:
the job `set-desired` names `all-in-one`, the first Linux build nodes; after it, the job
`set-desired-linux-build` names `linux-build`, the Linux build servers that run the Linux jobs, with
the same version and targets, for every release; and the job `set-desired-mac` names `mac-build`, the
Macs, with the same version and targets, only when the release has a macOS package (`set-mac=true`,
below). Which hosts of a group are ordered the package is the group's.

**It is off by default.** Until the repository variable `JS_AGENT_SETS_DESIRED` is `true`, exactly,
every job is skipped. Its other settings are repository variables, none of them secret:

| Variable | Meaning |
|---|---|
| `JS_AGENT_SETS_DESIRED` | `true` turns the workflow on |
| `HOSTKEEPER_COORDINATOR_URL` | the coordinator's private listener, `https://<host>[:<port>]` |
| `HOSTKEEPER_COORDINATOR_CA` | the PEM certificates of the CA that listener chains to |
| `HOSTKEEPER_TAILNET_CLIENT_ID` | the client ID of the tailnet's federated identity for this repository; empty: the runner does not join the tailnet |
| `HOSTKEEPER_TAILNET_AUDIENCE` | the audience of that federated identity |
| `HOSTKEEPER_TAILNET_COORDINATOR` | the coordinator's name on the tailnet, which the join pings |
| `HOSTKEEPER_TAILNET_TAG` | the tag the join gives the runner's node, the one that identity issues (such as `tag:ci`) |

The coordinator lets the job's OIDC token set the version only through an entry of its allow-list
(`[[remote_operator]]` of its `--oidc-config`) for this repository:

```toml
[[remote_operator]]
issuer = "https://token.actions.githubusercontent.com"
audience = "jobscheduler-hostkeeper-desired"
repository_id = "<gh api repos/komira-ai/jobscheduler --jq .id>"
repository = "komira-ai/jobscheduler"
job_workflow_ref = ["komira-ai/hostkeeper/.github/workflows/set-desired.yml@30141591c292d8881ce5bc16c9d0b3ba7fcfdca1"]
refs = ["refs/heads/main"]
event_names = ["workflow_dispatch"]
runner_environment = "github-hosted"
services = ["js-agent"]
host_groups = ["all-in-one", "linux-build", "mac-build"]
```

`job_workflow_ref` is hostkeeper's `set-desired.yml` at the commit this repository pins, so moving
the pin (a reviewed change of the `uses:` line, `hostkeeper_version` and `hostkeeper_commit`
together) moves the entry. The call names the host group `all-in-one` (the `host_group` input), which must list
`js-agent`; each host needs the `komira-stable` repository entry. The Linux build servers' call names the host group `linux-build`, and the Macs' call the host group `mac-build`, which must each list `js-agent` too. `host_groups` is optional in hostkeeper's allow-list (its `docs/deploy/ci-client.md`, "Host groups"): an entry without it admits every group that lists the service, and a call by an entry with it is refused `forbidden` for a group the entry does not list.

### macOS

**Signing.** The package's one program, `js-agent`, is signed with the Developer ID Application identity of the team (`Developer ID Application: Komira AI, Inc. (U7RTX4XD3X)`, the table in `crates/xtask/src/release/mac_programs.rs`) before the package is made: by the job `sign-code` of `js-agent-macos-pkg.yml`, in the environment `pkg-signing`, which holds the secrets `MACOS_APPLICATION_P12` and `MACOS_APPLICATION_P12_PASSWORD` and runs nothing built from the repository. The program gets `--options runtime --timestamp` and a fixed identifier (`com.komira.js-agent`), so its designated requirement names the identifier, Apple's Developer ID chain and the team, and no hash: every release of the program meets it. The job imports Apple's Developer ID intermediate certificate, fetched over HTTPS and held to its SHA-256 (a hosted runner that holds it already makes the import answer that the item already exists, and that answer alone, exactly, passes), requires `security find-identity -v` to list the identity as a valid code-signing identity, and fails 30 days before the identity expires. A signing run (`gh workflow run js-agent-macos-pkg.yml --ref <branch> -f version=X -f sign=true`, on a branch of this repository) runs `sign-code`, `package` and `sign` as the release does and publishes nothing, so a change to the signing is proved before it merges; on a tag or in a fork it fails by name. The job `package` then checks the staged program with `cargo xtask release check-code-signature <binary> --program <name>`, which refuses an ad hoc signature, another identifier or team, another authority chain, no timestamp, no hardened runtime and another requirement. The profile `packaging/js-agent-macos/mdm/js-agent-full-disk-access.mobileconfig` grants Full Disk Access to `js-agent` alone, by its installed path and that requirement; `cargo test -p xtask` holds the file to the table. The owner installs it through device management (packaging/js-agent-macos/mdm/README.md).

The Mac agent is installed on a Mac by its hostkeeper as a `macos-pkg` entry: the signed installer
package `js-agent-X.Y.Z-macos-arm64.pkg` (identifier `com.komira.js-agent`, built and signed by
`.github/workflows/js-agent-macos-pkg.yml`, not notarized). The release publishes it in two steps,
and `release desired` adds it to the targets only when both happened.

**Publishing.** Once `publish` and `beta-macos-pkg` passed (it waits for no test of the beta stage,
the first install included; a package job that failed uploads nothing, and its first install, which
`blackbox` needs, does not run, so the farm is told nothing; a package that was built but not
signed is simply not uploaded), the job `pkg-upload` of
`release.yml` runs
`cargo xtask channels pkg upload --dir <dir> --version X.Y.Z --bucket <b> --work <dir>`. It holds the `SHA256SUMS` in `--dir` to list exactly the package, at the digest of the file,
and refuses before any call otherwise. It then puts the package and, after it, the `SHA256SUMS` to
`pkg/jobscheduler/X.Y.Z/` of the apt repository's bucket, each with one single-part `put-object` and
`If-None-Match: *` (the publishing role may write nothing else under `pkg/`, and nothing twice). An
answer `412` is a success only when the stored object's SHA-256 equals the local file's, so a
re-run of the job passes and a different file at a version's key fails and is never replaced. The
package is then at `https://packages.komira.ai/pkg/jobscheduler/X.Y.Z/js-agent-X.Y.Z-macos-arm64.pkg`
beside its `SHA256SUMS`.

A last step of the same job runs
`cargo xtask channels descriptor write --bucket <b> --distribution-id <id> --work <dir>`: a hostkeeper coordinator finds a `macos-pkg` package through the repository's descriptor,
`https://packages.komira.ai/hostkeeper-repository.json`, and a package with no entry in its
`formats.macos-pkg.packages` is looked for in `pkg/<name>/`, which for `js-agent` does not exist. The verb reads
the descriptor with its ETag and adds only this repository's part: `formats.macos-pkg.path` is `pkg`, the
platforms hold `macos-arm64`, and `packages.js-agent` is `{"dir": "jobscheduler"}`. Every other key (`apt`, `rpm`,
`key`, `channels`, other products' packages) stays as it was. It puts the result with `If-Match` on the ETag read
(a `412` reads and decides again, up to `--attempts`, 3 by default), puts nothing when the descriptor holds the
mapping already, and then invalidates `/hostkeeper-repository.json` when `APT_DISTRIBUTION_ID` is set. It
refuses, writing nothing, a descriptor that is absent (hostkeeper's release creates it, and this repository only
adds to it), one of a version newer than 1, one with a part that is not of its form, one whose format has another
`path`, and one that maps `js-agent` to another directory.

A coordinator reads the descriptor once, when an operator adds the repository (`hkctl repositories
discover`, then `hkctl repositories add`), and resolves every `macos-pkg` entry from the copy it stored then.
So the first release whose step writes the `js-agent` entry reaches the Macs only after the repository is
added again on each coordinator; until then they keep looking in `pkg/js-agent/` and report
`fetch_failed`. Later releases change nothing in the descriptor and need no such step. The step reads the
descriptor with the publishing role, so an `AccessDenied` (which it cannot tell from a missing key) while
`https://packages.komira.ai/hostkeeper-repository.json` answers means the role has no grant on the
descriptor yet.

**Desired version.** `cargo xtask release desired --pkg-url https://packages.komira.ai/pkg/jobscheduler`
downloads `<base>/X.Y.Z/SHA256SUMS` and the package over HTTPS and holds the package's SHA-256 to the
digest the sums list. When both are there it writes the output `set-mac=true` and adds this entry
to `targets` under `macos-arm64`:

| Entry field | Value |
|---|---|
| `installer` | `macos-pkg` |
| `repository` | `komira-stable` |
| `packageVersion` | `X.Y.Z` |
| `digest`, `bytes` | the SHA-256 and the size of the signed package, `bytes` as a JSON string (proto3 64-bit integer) |
| `manifest` | the Mac manifest below |

When `SHA256SUMS` does not exist (an answer `404`, or `403`: `packages.komira.ai` is CloudFront
over an S3 bucket it may not list, which answers every missing object with `403`) it writes
`set-mac=false`, and `targets` is exactly what it is without `--pkg-url`: the Linux platforms
alone. Any other failure to read it, sums that do not list the package, or a package whose digest
is not the listed one is an error and nothing is set. The call of the reusable workflow with the host group `mac-build` sets the same
version and targets when `set-mac` is `true`.

The Mac manifest is the Linux one (`minHostkeeper`, `installerBounds`, the hook's bounds and the
`params` bounds are the same values) with these differences:

| Manifest field | Mac value |
|---|---|
| `package` | `com.komira.js-agent` |
| `hook.command` | `/Library/Application Support/js-agent/bin/js-agent update-hook` |
| `hook.drain`, `hook.resume` | the same words, `drain` and `resume` |
| `run` | the launchd labels `js-agent` and `js-agent.pf-pool` (the agent and the job that keeps the pool's pf anchor loaded) |
| `healthUrl` | none: the Mac agent is started without `--health-listen` |
| `params.unit`, `params.pf_unit` | `js-agent`, `js-agent.pf-pool` |
| `params.state_dir` | `/Library/Application Support/js-agent/update` |
| `params.state_root` | `/var/db/js-agent/state` |
| `params.scratch_root` | `/var/db/js-agent/scratch/runs`, the agent's scratch root, which `prepare` makes on an APFS volume of its own mounted on its parent `/var/db/js-agent/scratch` (root's, 0711) |
| `params.runtime` | `native` |

The `release_link` (`/var/lib/hostkeeper/packages/js-agent/current`), and `flags_file`
are the Linux values (a manifest that still carries `token_file` passes; the key is ignored). The Mac archives (`*-aarch64-apple-darwin.tar.gz`) are released as before, except that there is no `js-mac-session` archive and no `js-mac-provision` archive any more. The params of an earlier release's manifest that name `helper_unit` or `socket_group` are ignored by the hook, and the hook's cutover boots out the retired job `js-agent.session` and removes its plist (`packaging/js-agent-macos/README.md`, "What hostkeeper does").

The Linux binaries of the Rust programs are statically linked against musl, for both architectures (`x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl`), so each runs on any Linux host of its architecture, including `gcr.io/distroless/cc-debian12`. Each Linux target is built natively on a GitHub-hosted runner of its architecture (`ubuntu-24.04` for x86_64, `ubuntu-24.04-arm` for arm64), with no cross linker and no emulation, so the `--version` check runs every binary on a host of the kind it is for, and the static check (no `NEEDED` entry in `readelf -d`) is the same for both. The TLS stack (rustls with ring) needs a C compiler for ring, which the workflow gets from `musl-tools` on both Linux runners, its packages pinned by version and SHA-256 in `.github/debs/musl-tools.toml` and installed with `dpkg` after `cargo xtask debs` took them from the actions cache or, when the cache missed, from the pinned mirrors (on the arm64 runner a link gives its `musl-gcc` the name `aarch64-linux-musl-gcc`, the one the `cc` crate looks for there); musl itself needed no crate code change (the Mac build needed one: `js` draws its run label and `js-agent` its retry jitter through the `getrandom` crate, which both targets share). The one exception is the Mojo `js` archive (`js-X.Y.Z-linux-x86_64.tar.gz`): the Mojo program links its libraries dynamically and ships them under `lib/` (Mojo's runtime and the C++ runtime), so the static check does not apply to it, and its build refuses an archive that needs a library it does not ship. The macOS assets (`aarch64-apple-darwin`) are built on a `macos-15` runner, or on a Mac of the build farm when `MACOS_ON_FARM` is `true` ([mac-farm.md](mac-farm.md)), with `MACOSX_DEPLOYMENT_TARGET=11.0` pinned (the build fails if a binary's minimum macOS is above it) and are dynamically linked against the system libraries, as every Mac binary is; there is no macOS `js-lease-server`. `js-mac-provision`, `js-mac-session` and `js-mac-pool` are libraries (`js-mac-provision` and `js-mac-session` are linked into `js-agent` and have no program; the package's pf job runs the agent's hidden verb `__pf-anchor`) and `js-mac-probe` runs only on hosted CI runners, so neither is shipped. The darwin binaries of the release archives are not codesigned or notarized. The one program inside the Mac installer package (`js-agent`) is signed, see "macOS" below. The Mac agent refuses `--container-bin`, whose post-job checks read `/proc`.

Not yet proven: that the Mac archives come out byte-identical when a partly published release is re-run, nor that the Linux arm64 ones do when they are built again on a hosted arm64 runner. The Linux archives of both architectures are held to this by the comparison in `publish`, as every archive is; for the Mac ones and the Linux arm64 ones it is watched on the first real release. `crates/xtask/tests/release_archive_compat.rs` checks the archiving half for the arm64 agent archive: the workflow's `tar` options and `gzip -n` make the same bytes from the same files, whatever the working directory and the files' own times.

## Downloading and verifying

Needs the GitHub CLI (`gh`), signed in.

```sh ignore (needs gh signed in, network and a git checkout; the release tag is a placeholder)
gh release download vX.Y.Z -R komira-ai/jobscheduler -p 'js-lease-server-*-x86_64-unknown-linux-musl.tar.gz' -p SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.tar.gz -R komira-ai/jobscheduler \
  --signer-workflow komira-ai/jobscheduler/.github/workflows/artifacts.yml \
  --source-ref refs/heads/main \
  --source-digest "$(git rev-parse vX.Y.Z^{commit})"
```

`git rev-parse` needs a clone with the tags; without one, the commit is the one the release page shows
for the tag. For the client, use `-p 'js-[0-9]*-x86_64-unknown-linux-musl.tar.gz'` instead
(`js-[0-9]*` keeps the other archives out of the match, the Mojo archive too), for the Mojo client `-p 'js-[0-9]*-linux-x86_64.tar.gz'`, and for the agent
`-p 'js-agent-*-x86_64-unknown-linux-musl.tar.gz'` (the Debian package: `-p 'js-agent_*_amd64.deb'`), and for the bundle tool `-p 'js-bundle-*-x86_64-unknown-linux-musl.tar.gz'`. The server archive pattern `js-lease-server-*-x86_64-unknown-linux-musl.tar.gz` leaves the image out; the image has its own, below.

On an arm64 Linux host, write `aarch64-unknown-linux-musl` where these say `x86_64-unknown-linux-musl`,
in the pattern and in the file name: for the agent `-p 'js-agent-*-aarch64-unknown-linux-musl.tar.gz'`
and `gh attestation verify js-agent-X.Y.Z-aarch64-unknown-linux-musl.tar.gz ...`. On either Linux
architecture `uname -m` prints the first part of the target (`x86_64` or `aarch64`), so
`-p "js-agent-*-$(uname -m)-unknown-linux-musl.tar.gz"` picks the host's own.

The checksum check proves the download is intact. The attestation check proves the file was built
from this repository by the `artifacts` workflow (which the `release` workflow calls), from `main`
(`--source-ref`), at exactly that commit (`--source-digest`), which is the commit the tag `vX.Y.Z`
names. A release whose assets have no `.sigstore.json` was signed by `release.yml`: check it with
`--signer-workflow komira-ai/jobscheduler/.github/workflows/release.yml`.

A Debian package can also be checked from its bundle, as the apt jobs do, with
`gh attestation verify js-agent_X.Y.Z_amd64.deb --bundle js-agent_X.Y.Z_amd64.deb.sigstore.json`
and the same flags (download the bundle with `-p 'js-agent_*_amd64.deb.sigstore.json'`).

A `js-lease-server` image is checked from its bundle before it is loaded, and is deployed by its digest:

```sh ignore (needs gh, docker, network and a git checkout; the release tag is a placeholder)
gh release download vX.Y.Z -R komira-ai/jobscheduler -p 'js-lease-server-*-x86_64-unknown-linux-musl.oci.tar*' -p SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar \
  --bundle js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar.sigstore.json -R komira-ai/jobscheduler \
  --signer-workflow komira-ai/jobscheduler/.github/workflows/artifacts.yml \
  --source-ref refs/heads/main \
  --source-digest "$(git rev-parse vX.Y.Z^{commit})"
docker load -i js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar
```

The pattern ends in `.oci.tar*` to take the bundle too, and `--bundle` makes `gh attestation verify`
read the attestation from that file instead of fetching it. The digest to deploy by is in the
tar's `index.json` ([The js-lease-server image](#the-js-lease-server-image)); for arm64 write
`aarch64-unknown-linux-musl`.

## Configuration the project owner must set

Apart from the apt jobs' two environments ([The apt repository](#the-apt-repository)) and the
control-plane deploy's environment `controlplane` ([The control-plane
deploy](#the-control-plane-deploy)), the workflow needs no secret and no environment. It does need repository settings that only the
project owner can make. This section says what to set; it does not say what has been set. At the time
of writing the repository has no ruleset and no branch protection, so none of the following holds
until it is set.

- **A tag ruleset for `v*`**: block update and deletion of the tags, and allow creation only for the
  GitHub Actions identity (a bypass for GitHub Actions, and for nobody else). Without it anyone who
  can write to the repository can move or delete a release tag, or push a `v*` tag by hand. A
  hand-pushed tag starts nothing (below), but a tag merged into `main` is the base the next version
  counts from.
- **Branch protection for `main`**: require a pull request. A push to `main` that ships code is a
  release once it builds and its unit tests pass (`ci` does not gate it), so whoever can push to `main` can cut one. The workflow does not depend on this, but the
  guarantee that a release is a reviewed change does. Its required status checks name Linux x86_64
  checks only. `macos` (ci.yml) and `js-agent-macos-pkg` (js-agent-macos-pkg.yml) were required
  while every pull request ran them; no pull request runs them now (they are the beta stage of the
  release, step 6a), so remove them from the required checks, or every pull request waits for a
  check that never reports. A change that breaks the Mac build or package is found by the beta
  stage after the merge and fixed forward.
- **The smoke bundle's package public, once**: the first release that publishes the smoke bundle
  creates the package `js/smoke` of the organisation on GitHub's container registry, and GitHub
  makes a new package private, with no API to change that. In the package's settings, set its
  visibility to public (once; later pushes keep it). Until then `smoke-bundle-check` fails with the
  registry's refusal (`https://ghcr.io/token: the registry answered 401`) followed by this step,
  and the release run is red ([The smoke bundle](#the-smoke-bundle)). The next release run after
  the change passes it.
- **Building the macOS files on the build farm (optional)**: the repository variable `MACOS_ON_FARM`
  set to `true`, with the organisation variables `TS_CLIENT_ID`, `TS_AUDIENCE`, `FARM_ADDRESS`,
  `FARM_INSTANCE`, `FARM_TLS` and `FARM_DARWIN_ARM64_PROPERTIES` ([mac-farm.md](mac-farm.md)).
  Without `MACOS_ON_FARM` the hosted runners build them, as before.
- **The environments `apt-publish` and `apt-signing`**, restricted to `main`, with the variables and
  secrets [The apt repository](#the-apt-repository) lists. Until they exist every apt job passes
  doing nothing, and the release ends with the GitHub release published and no package in the
  repository.

Not proven until the first real run on `main`, and fixed there if it differs:

- that creating the tag by publishing the release is allowed under the tag ruleset above;
- the values of the attestation's source claims, `--source-ref refs/heads/main` and
  `--source-digest <commit>`, and the signer `artifacts.yml` (the called workflow, not its
  caller `release.yml`), for a run started by a push (artifacts.yml's `verify` refuses the release
  before anything is published if they differ);
- the draft and asset calls of `publish` (listing drafts, uploading to a draft, reading an asset
  back to compare it).

## The black-box test of the released agent

`//crates/js-blackbox:released_blackbox` is a `blackbox_test` of buildrules (its `rules/blackbox`):
`buck2 test` runs it on the build farm, where the js-agent `.deb` is unpacked onto the farm's base
image (no root, no install script, no systemd, loopback only) and the driver, the binary
`js-blackbox-driver` of `crates/js-blackbox` (`tests/bin/driver.rs`), runs in it with the root as its one argument; the test is the
driver's exit status. The package is pinned to a release (`crates/js-blackbox/BUCK`); a release
passes the package it is about to publish in its place with
`-c blackbox.js_agent_url=... -c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...`.

The driver runs the agent the package ships with the connection and identity flags of the farm's
flags file (`crates/js-blackbox/farm/js-agent.flags`: the server by name over TLS, hostkeeper's facts
file, its host certificate and key) and `--no-jobs`, against this repository's js-lease-server, the
same release, which it runs in its own process with the control host's command line
(`crates/js-blackbox/farm/js-server.args`: TLS on every listener, hosts admitted by their certificates,
the store a SQLite file in place of Postgres; the test's own arguments are the SQLite store's and
a pool of its own, which the agent joins, since an agent that runs no job reports none of the
capabilities the farm's pools ask for), behind a TCP router that can cut the agent off or send it
to a stand-in that answers in the server's place (the server's certificate, one status and a
coded body for every request). The agent reaches the server by a name that is in no file of the
image: the driver first makes a user and a mount namespace of its own (its user mapped to root
there) and binds a hosts file of its own over the job's read-only /etc/hosts in them, which names
the server, so that it can take the name away while the agent runs. It reads the job service's
host list, the server's metrics (how many hellos and heartbeats of the agent it answered) and the
agent's health route, and says `PASS`, `FAIL` or `NOT RUN` for each scenario.
A scenario that finds the agent exited (a scenario before it ended it) starts the same program
again first, so each fails on its own:

| Scenario | Passes when |
|---|---|
| J1, the released agent with the farm's flags | the host is listed live with the package's version and the agent's health route answers 200 within 60 s of the agent's start |
| The server unreachable for 60 s | the agent is back in a session within 30 s of the server's return |
| The server restarted | at least one listing of the hosts is read after the restart and none shows the host lost, until the host is in a session again (within 60 s) |
| `server-errors`: the server answers 503 (`state-write-failed`) for 6 s, then 404 (`not-found`) for 6 s | each span starts from a host the server has just heard (the driver waits for the server to answer a hello or heartbeat of the agent, not only for a listing that is still live); through each and until the host is in a session again (within 60 s: the server answered the agent after the span and lists the host live), the agent does not exit, every listing of the hosts answers and none shows the host lost (one span is shorter than the 15 s grace by more than a heartbeat on each side and the agent's longest wait between two tries; two back to back are not), and the stand-in answered at least one request of each |
| `server-busy`: the server answers 503 (`session-unavailable`) for 90 s, longer than the grace | the agent does not exit, the stand-in answered at least 12 requests (one for each half of the 15 s grace), and the agent is in a session within the grace of the server's answering again |
| `name-not-found`: the server's name taken out of the hosts file after the agent reached it, and the server restarted | the agent does not exit, and for 30 s (twice the grace) after the restart at least one listing is read and none shows the host lost; then the host is in a session (within 60 s), the name still not found |

The package is pinned at 0.1.609, the newest release when these scenarios were written.

What the farm's job cannot hold yet: a restart of the agent without the host listed lost (an
agent that runs no job never hands its process over to the next one, so the restarted agent is
refused `host-live` until the grace passes; komira-ai/jobscheduler#1284's hand-over is the job
runtime's, which needs root), a job of the agent (its crun runtime needs root, so the agent
runs no job and refuses the farm's job runtime flags, kept in
`crates/js-blackbox/farm/js-agent-jobs.flags`), so a job killed on the server's errors cannot show,
an update of the agent from one package to the next (the runner puts one package at each path),
and the server's image (no container runtime).

The target is one of the gate's tests (the suite `//:blackbox`, step 8a), run on each release's
own package.

## The black-box tests of the released server's placement

`//crates/js-server-blackbox:placer`, `//crates/js-server-blackbox:recorded` and
`//crates/js-server-blackbox:restart` are `blackbox_test`s of the released js-lease-server: `buck2 test` runs each on the build farm, where the server's
release tarball (the release's own in a release's `blackbox` job, and otherwise the release
pinned in `crates/js-server-blackbox/BUCK`) and a Postgres (the theseus-rs build of
PostgreSQL 16, pinned there too), each written again as a Debian package by the target's packer
(`tests/bin/pack.rs`), are unpacked onto the farm's base image. The test's driver, the binary
`js-server-blackbox-placer`, `js-server-blackbox-recorded` or `js-server-blackbox-restart`
(`tests/bin/placer.rs`, `tests/bin/recorded.rs`, `tests/bin/restart.rs`, sharing
`tests/bin/driver/`), runs with the root as its one argument; the
test is its exit status. A run of another release passes its tarball in place of
the pin with `-c blackbox.js_lease_server_url=... -c blackbox.js_lease_server_sha256=...
-c blackbox.js_lease_server_size=...`.

The driver starts the released server as a child process with the control host's command line
(`crates/js-blackbox/farm/js-server.args`) over the Postgres, which it starts beside it, and is
everything else the server talks to: three stand-in agents on the agent wire (hosts that run
nothing and report, when each job's run is over, the CPU and memory it measured), and the client
that submits jobs on the job service's gateway. In `placer` and `restart` the hosts have 88 cores
and 256 GiB and each job measures what its replay profile says. In `recorded` they are the three
hosts of the farm's recorded runs, `host-1` to `host-3`, with the cores, memory and swap the file
records (`crates/js-cpu-replay/tests/fixtures/placement.runs.gz`, the file the placement replay
gate replays, read with its own reader); each job is one recorded run, submitted at its recorded
time with the classes the farm's client named, and its stand-in reports, while it runs, the memory
its recorded series held at its age and the host's load from them, and at its end its recorded CPU
and memory series. No other
program of this repository runs.

| Test | Passes when |
|---|---|
| `placer` | after four classes are taught through ended runs (a heavy-tail CPU class, a bimodal memory class in chunks, a young class of ten runs, small jobs), three bursts each more than the hosts hold are placed with no placement breaking a bound when it reaches its stand-in (a heavy-tail job booked at most its class's mean, not its peaks; a bimodal job booked between its heavy runs' peak and that peak with its margin; at most five young jobs on a host; the peaks of each host's jobs within its bookable memory; the CPU its jobs are expected to use within its cores times the slack and one peak; the largest total of the server's own CPU sum of each host within its cores times the slack), every burst job ended successfully, and the server's queue was seen holding a job during each burst |
| `recorded` | the farm's recorded evening burst (19:19Z to 19:36Z on its second day, when the farm's own placement held every host above its memory, two for minutes), after the last 64 runs of each of its classes, target classes and kinds ended before it are taught: its runs are submitted at their recorded times, and wherever the server starts them no host holds more than its memory for more than 30 s, or more than its memory and swap together at any second, and the server has started nine in ten of the runs the farm had started by the burst's close |
| `restart` | with six classes of 12 runs each ended and then 10,500 more runs (more than the 10,000 newest a server before komira-ai/jobscheduler#1327 read at its start), `js_curve_classes{state="curve"}` and the booking of a probe of one of those classes are the same at the server's first readiness after a SIGTERM and a start over the same store as before it, and every job submitted across the restart ended successfully |

`crates/js-server-blackbox/src/lib.rs` gives the bounds and how each follows from the profile.
`placer` and `restart` are gate tests (the suite `//:blackbox`, step 8a), on the release's own
server. `recorded` is held out while the server fails it (komira-ai/jobscheduler#1591: one pass
places a new target's compiles, booked at their kind's short runs, together on a host, which then
stands above its memory for about 150 s; [curve-sum.md](design/curve-sum.md), section 9):
`buck2 test //:blackbox_held` runs it by name, and no release waits for it. `restart`
runs for 5 to 8.5 minutes on the farm, most of it the 10,500 filler runs, and `recorded` plays
its burst for 17 minutes in real time after its teaching, so `blackbox` gives each test of the
suite 30 minutes in buck2's test runner (`-- --timeout 1800`; [farm.md](farm.md), "Time
limits"); a run of `recorded` by hand needs the same flag, buck2's default of 10 minutes being
shorter than its burst. A stand-in of `recorded` takes a stop of a job whose recorded run has not
ended as a breach, as `placer`'s do: the recorded runs ran to their end on the farm.

## The black-box test of the update hook

`//crates/js-blackbox:update_hook` is a third `blackbox_test` of the same package (pinned as
`released_blackbox`'s is, and replaced the same way). Its driver, the binary
`js-blackbox-update-hook` (`crates/js-blackbox/tests/bin/update_hook.rs`), runs the package's own
`js-agent update-hook` steps as hostkeeper runs them, in hostkeeper's place, against a running
agent of the package (`--no-jobs`) in a session with this repository's js-lease-server. It lays
out what a host gives the hook below the image's /var/lib (the previous and the staged release,
the release link, the state directory, the agent's state root, the host's flags file and the
params of an update) in a user namespace of its own where the job's user is root (the hook holds
its state directory to be root's), and puts a stand-in of systemd's `systemctl` at
/usr/bin/systemctl (a copy of the driver, which writes each request down; the driver stops the
agent with SIGTERM for a stop and starts the agent of the release the link names for a start,
and says systemd 255). The runner puts one package at each path, so the previous release's agent
is the package's own program, named in the params as the target's version with `-previous`.
The params also carry `token_file`, which the hook of earlier releases requires and the current
one ignores, so a run of an earlier package reads them. Each scenario starts a server, an agent,
a stand-in and an update of its own, so one that fails leaves no record or cordon for the next.

| Scenario | Passes when |
|---|---|
| `mount-root-missing` | with the host's flags naming a mount root that is not there (`--mount-root-ro=trees=...`), `prepare` exits 75 with `host_setup_missing` naming `--mount-root-ro trees`, leaves no record and no cordon, asks systemd for nothing, the running agent is still in a session, and stopped and started again it is in a session within 60 s |
| `memory-only-unit-change` | with the staged unit differing only in `MemoryMin=` and `--supervisor-memory-min`, `prepare` exits 0 saying the cutover hands the jobs over by a stop and a start with no cordon and no drain, for `Service.MemoryMin`; its record is a hand-over with no cordon, the server lists none, and nothing is asked of systemd; `rollback` then exits 0 and leaves no record |
| `server-call-hangs` | with every call to the lease server hanging (the flags name a port that takes the connection and never answers) and an update that drains, `prepare` exits 75 with `lease_unreachable`, class `environment`, naming the params' `defer_retry_secs` (240) for its next try, while a call of its was seen hanging; the server lists no cordon, and `rollback` with the server back exits 0 and leaves no record |
| `exec-start-change-drains-under-the-update-bound` | with the staged unit's `ExecStart` changed (`--stop-grace`), `prepare` exits 0 saying the unit changes, its record places the cordon and drains under the update's own bound (`bounded_drain`), and the server lists the cordon; `cutover` exits 0 having stopped the unit once, the drain bound file holding at the stop a bound of more than 0 and at most 300 s (never the agent's `drain_wait_secs`, 3600), the file gone once the unit is down, and the new agent started; `verify` and `cleanup` exit 0, the cordon lifted and no record left |

What it cannot hold yet: the same update on a Mac under launchd with no tierstore mount (its
cutover and rollback), since a black-box job on the farm's Macs runs as an account that is not
root and the hook's launchd job is root's; and a job of the agent running through the update.
It is one of the gate's tests (the suite `//:blackbox`, step 8a).

## The VM suite of the released agent

`//crates/js-blackbox:vm_jobs` is a `blackbox_test` of the same package that books a VM of its own
(2 CPUs, 4 GiB) from the guest image the host's contract tests book (`:farm_guest`, see "The host's
contract tests" below), with the same Debian 12 `uidmap` and `libsubid4` and the Debian 13
`xfsprogs`, `liburcu8t64` and `libinih1` of the jobs-mode suite beside the package. Its
driver, the binary `js-blackbox-vm-jobs` (`crates/js-blackbox/tests/bin/vm_jobs.rs`), runs as the
guest's root user and installs the package as those tests do
(`crates/js-blackbox/tests/bin/guest/system.rs`). Where they put a stand-in of the agent's wire in
the job service's place, this suite runs the job service itself: this repository's
js-lease-server, in the driver's process, with a pool of its own
(`crates/js-blackbox/vm/pool.toml`), and gives the agent jobs through its HTTP gateway as a client
does. The driver writes hostkeeper's facts and identity and the flags file: the farm's connection
part and a job part (`crates/js-blackbox/vm/js-agent-jobs.flags`) whose image comes from a
registry of the driver's on the guest's loopback and whose tierstore is a stand-in mount provider
of the driver's. It gives the scratch mount point an XFS file system with project quota and the
guest a swap, as the downloads suite does (`crates/js-blackbox/tests/bin/guest/disk.rs`,
`guest/swap.rs`): a crun agent starts no job without the one, and the job service places no job on
a host whose jobs' slice is capped and that reports no swap. It starts the agent with the
package's own `js-agent-crun.service`. Each job runs
`/bin/sh` from an image of the guest's own shell and C library, in one layer.

| Scenario | Passes when |
|---|---|
| the agent's start by its unit | the agent its unit started is listed live with the package's version within 120 s |
| a job's exit and output | a job that prints a line and exits 0 ends `JOB_STATE_SUCCEEDED`, exit code 0, the line its standard output, within 180 s of its submit |
| a job's failure | a job that exits 3 ends `JOB_STATE_FAILED`, `RESULT_REASON_EXIT`, exit code 3, within 180 s |
| a job's cancel | a job that loops is running within 180 s, and after its cancel ends `JOB_STATE_CANCELLED`, `RESULT_REASON_CANCELLED`, within 150 s |
| a provider's tree | a job that mounts a tree of the stand-in provider and reads a file of it prints its line and exits 0, within 180 s |

The driver prints the guest's uptime when it starts (the boot and the unpack) and how long each
wait took; when a scenario fails it prints the unit's status and journal. It is one of the
gate's tests where the farm books VMs: `//:blackbox` names it when `[buildrules_re]
vm_properties` is set, which release.yml's `blackbox` passes from the organisation variable
`FARM_VM_PROPERTIES` (docs/farm.md, "How the job reaches the build farm").

## The install smoke

`//crates/js-blackbox:install_smoke` is a second `blackbox_test` of the same package: a clean
install as the install page ([`docs/install.md`](install.md)) has a user make one. `buck2 test` runs it
on the build farm, on the farm's bare Ubuntu 24.04 image, with the released js-agent `.deb`
unpacked onto it (pinned to a release, and replaced by `-c blackbox.js_agent_url=...
-c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...` as the other test's is). Its driver,
the binary `js-blackbox-install-smoke` (`crates/js-blackbox/tests/bin/install_smoke.rs`), says
`PASS` or `FAIL` for each step, and the test is its exit status:

| Step | Passes when |
|---|---|
| `package-walk` | the package's tmpfiles.d file (`/usr/lib/tmpfiles.d/js-agent-crun.conf`, as the package put it) gives `/var/lib/js-agent`, the scratch mount point and the scratch root a mode others can search (`x`): a crun job's ids walk down them to their run directory. komira-ai/jobscheduler#1013's package (the scratch mount point `0700`) fails it |
| `install-page` | this repository's js-lease-server, started in the driver's process with the install page's command line and pool file (`crates/js-blackbox/install/`, which `tests/judge.rs` holds to the page and to what the server takes), its `--tls-cert`, `--tls-key` and `--agent-client-ca` certificates minted by the driver for the run, and the released agent, given the page's `--pool` and the host's certificate and key, reaching the server over TLS on the loopback, with `--no-jobs`, are in a session (the host listed live with the package's version, the agent's health route 200) within 60 s of the agent's start |

What the farm's job cannot do, which a host's install does: run dpkg and the package's maintainer
script, apply the tmpfiles file, run systemd, mount the scratch disk, make the certificates with
OpenSSL, or run a job (the job is an ordinary user, and the agent's job runtime needs root): the page's last steps, from its certificates to a job's result, are `crates/js-blackbox/tests/install_page.rs`, which ci.yml's `agent-privilege` job runs as root with this commit's server, agent and client, the page's image served on the loopback. The
test runs on Linux x86-64 only: the farm has no arm64 job and no black-box test on a Mac. It is
one of the gate's tests (the suite `//:blackbox`, step 8a).

## The host's contract tests

Two more `blackbox_test`s of the same package do what the install smoke cannot: each books a VM
of its own on a Linux host of the build farm (`vm_image`), the farm's Linux VM guest
(`images/vm-guest`, Ubuntu 24.04 with systemd as its init) pinned by its manifest's SHA-256
(`//crates/js-blackbox:farm_guest`), and the driver runs as the guest's root. The runner puts the
released js-agent `.deb` onto the guest's root (pinned to a release, and replaced by `-c
blackbox.js_agent_url=... -c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...` as the
other tests' are), with Debian 12's `uidmap` and `libsubid4`, which the agent's crun runtime needs
and the guest lacks; the slice-containment test, whose jobs run, also gets Debian 13's `xfsprogs`,
`liburcu8t64` and `libinih1`, and its driver gives the scratch mount point an XFS file system with
project quota (`crates/js-blackbox/tests/bin/guest/disk.rs`), without which a crun agent starts no
job. The driver then does what dpkg and the postinst do beyond the package's files
(the set-uid bit of `newuidmap` and `newgidmap`, the job user, its subordinate ids, the tmpfiles
file, the scratch mount point), mounts a tmpfs of its own at the agent's state root (the agent
refuses a state root on its scratch root's file system, and a farm host keeps the two on disks of
their own; the guest has one disk), and starts the package's own `js-agent-crun.service` through the
guest's systemd, in the package's `jobscheduler.slice` with the package's drop-in. In the job
service's place is a stand-in on the guest's loopback that welcomes the agent, reads its
heartbeats, and starts and stops the jobs the test asks for; no other program of this repository
runs beside the agent.

| Test | Passes when |
|---|---|
| `//crates/js-blackbox:memory_reading` (4 GiB) | with each of three files bound over `/proc/meminfo` in turn while the agent runs (`crates/js-blackbox/src/meminfo.rs`: 256 GiB with 18 GiB of reclaimable slab, its twin with none, and slab larger than what is left), every heartbeat's `host_nonfile_bytes` is exactly `MemTotal - MemFree - (Buffers + Cached - Shmem) - SReclaimable`, never below 0, for the file bound (or the one before, until that reading has come), and three heartbeats carry each. An agent that counts the reclaimable slab as held fails it |
| `//crates/js-blackbox:slice_containment` (4 GiB) | on a guest given a 2 GiB swap file and zswap (on, its pool at most 10% of memory), four jobs, each booking 512 MiB and touching 1 GiB (three of every four pages random, which zswap cannot keep), run until together they hold all they touched and then on, while a unit outside the slice, with `MemoryMin=` above its block (and its slice too), holds 256 MiB of patterned memory (`crates/js-blackbox/src/slice.rs`): the slice's `memory.max` reads `max` and the agent's `actions/memory.zswap.writeback` reads 1, zswap held some of the jobs' memory and the swap file some (each read every 100 ms), the slice's `oom` and `oom_kill` do not grow and the kernel logs no OOM kill, every job ends by the test's stop, the agent keeps beating, never restarted; and the unit outside ends with its every page as it wrote it, never swapped out, killed or restarted. A package whose drop-in sets `MemoryMax=`, or whose agent turns zswap writeback off, fails it |

`tests/host_contract.rs` holds the slice test's sizes to the package's drop-in and to the VM the
BUCK file books: the drop-in sets no `MemoryMax=`, the four jobs together touch more than the
guest's memory and, with the unit outside and the guest's own allowance, less than its memory and
its swap file, and their bookings fit in its memory. A VM test is incompatible on a farm that books no VM (`[buildrules_re] vm_properties`
unset), so the root BUCK file lists the two apart (`BLACKBOX_VM_TESTS`) and the suite `//:blackbox`
names them only where the farm books VMs (buildrules' `vm_booking_configured()`); there they are
the gate's tests too (step 8a). The guest image is pinned: a host boots only an image it holds, so
the pin moves to a newer guest after the release that ships it is on the farm's hosts.

## The agent's jobs-mode suite

`//crates/js-blackbox:agent_jobs_mode` is the agent's jobs-mode black-box suite in a VM, the first
suite of the VM leases' order of work ([`design/vm-leases-linux.md`](design/vm-leases-linux.md),
section 5, step 4). It is a `blackbox_test` of the same package that books a VM of its own (2
CPUs, 4 GiB) from `:farm_guest`, with Debian 12's `uidmap` and `libsubid4` and Debian 13's
`xfsprogs`, `liburcu8t64` and `libinih1` beside the package. It is one of `//:blackbox`'s tests
where the farm books VMs, so the release's `blackbox` stage runs it, as it runs the host's
contract tests; no pull request runs it. Until the black-box environment image (the design's step
I9) and the rule's `vm = True` (step 3d) are in a release, it boots the fixed guest image as the
other VM tests do.

Its driver, the binary `js-blackbox-agent-jobs-mode`
(`crates/js-blackbox/tests/bin/agent_jobs_mode.rs`), has two parts. The harness,
`crates/js-blackbox/tests/bin/guest/`, decides nothing of a case:
- it installs the package as the host's contract tests do;
- it gives the scratch mount point an XFS file system with project quota (a crun agent starts no
  job without one; the disk is an image on a tmpfs of the guest);
- it starts the package's `js-agent-crun.service` in jobs mode, with every program the agent talks
  to a stand-in in the driver's process:
  - a FUSE root at `/trees` in tierstore's place, which refuses to be listed (`OPENDIR` answers
    `EACCES`) and answers `EIO` while a case says it is dead (`crates/js-blackbox/src/fuse.rs`);
  - a put root, `/put`, on a tmpfs of its own;
  - a mount provider on the agent's socket (js-testkit's `FakeProvider`, whose answers a case
    scripts);
  - a registry on the loopback serving the jobs' image, built from the driver's own program;
  - the job service's wire stand-in of the host's contract tests.

The cases, `crates/js-blackbox/tests/bin/agent_jobs_mode/cases.rs`, drive it. Each job names a tree
and a put directory, both owned by the job's one id (the subordinate id of the container's uid
1000) with mode 0700, as tierstore presents them. Its program waits on a FIFO in its put directory
until the driver lets it go, then reads its tree and writes what it read into the put directory.

| Case | Passes when |
|---|---|
| J1, a job's exit and output | a job let go ends `succeeded`, exit 0, its tree's line its standard output and written into its put directory |
| J2, a job's failure | a job whose program exits 1 (the file it reads is not in its tree) ends `failed`, exit 1, with no input failure |
| J3, a job's stop | a running job the stand-in stops ends `killed`, with no exit status of its own |
| A1, one job a slot | four jobs placed together are all running at once, then each ends exit 0, printing its tree's line and having written it into its put directory |
| A2, the provider restarts | while a job runs and another's `Mount` is out, the provider's socket goes away; the agent's `provider-backoff` findings count at least three failures in a row of the waiting tree, the count never going down and no wait above its ceiling (1 s doubled with each failure, at most 16 s); the provider comes back with nothing prepared, answering a `Mount` of what it does not hold `UNAVAILABLE` as tierstore does, is asked to `Prepare` the waiting tree again, and both jobs end exit 0 |
| A3, the provider's answers | `INVALID_ARGUMENT` to `Prepare` ends the start `provider-refused: <reason>`, a job's fault, with one `Prepare` asked; `FAILED_PRECONDITION` to `Prepare` ends it `provider-failed: <reason>`, the host's, and the job placed again runs; a first `FAILED_PRECONDITION` to `Mount` is asked again from its `Prepare` (two of each) and the job runs; two `UNAVAILABLE`s to `Mount` are asked again (three of each), backed off, and the job runs; a `NOT_FOUND` to every `Mount` ends the start `input-unavailable: provider-wait: <reason>` at the agent's wait (`--mount-provider-wait 60`), the host's |
| A4, the shapes of a tree's path | a tree at `/trees/<agent>/<run>/<index>` and one at `/trees/<agent>/<run>/a<attempt>/<index>` are given to their jobs, which end exit 0; a path beneath no root of the agent's and one not in normal form end the start `input-not-allowed`, the agent's `start-failed` finding saying why |
| A5, the root dies | while the FUSE root answers `EIO`, a running job let go fails its read and ends `input-unreadable`; a new start ends `input-unavailable`, the host's; the heartbeats list the provider in `providers_down`; once the root serves they no longer do, and a new job ends exit 0 |
| A6, refused, then placed again | a start refused `input-unavailable: provider-wait`, acknowledged in one reply and stopped `replaced` in a later one, once the agent has taken the acknowledgement (as the job service answers a heartbeat that still listed it), runs to exit 0 when the same job is placed on the host again under a new allocation |

A job's fault is the job service's own classing of the refusal code (`js_types::decide`). The pass
conditions are the header of `crates/js-blackbox/src/jobs_mode.rs`. Its tests, and those of the
FUSE root's protocol, are `crates/js-blackbox/tests/jobs_mode.rs` and `tests/fuse.rs`, which ci.yml
runs with the workspace.

## The downloads suite

`//crates/js-blackbox:job_downloads` holds three releases together to what a build target's download
promises: the job reaches only what its host's allow-list admits, only the pinned bytes are stored,
and a download that is stored is not made again. It is a `blackbox_test` that books a VM of its own
(2 CPUs, 4 GiB) from `:farm_guest`, with the released js-agent `.deb` (pinned, and replaced by `-c
blackbox.js_agent_url=...` and the rest as the other tests' is), the released buildrules and
tierstore `.deb`s (pinned in `crates/js-blackbox/BUCK`), and what the agent needs that the guest
lacks: Debian 12's `uidmap` and Debian 13's `xfsprogs` and `nftables`, with the libraries they link.
It is one of `//:blackbox`'s tests where the farm books VMs; no pull request runs it.

Its driver, the binary `js-blackbox-job-downloads` (`crates/js-blackbox/tests/bin/job_downloads.rs`),
runs as the guest's root user. It starts the agent with the package's own `js-agent-crun.service` on
an XFS scratch disk, with a swap and zswap on as a farm host has (the job service places no job on a
host whose jobs' slice is capped, as the package caps it, and that reports no swap), with the farm's connection flags, in a session over TLS with this repository's
js-lease-server (in the driver's process), to which the agent presents its host certificate. A client of the class
`target` submits the jobs at the network level `allow-list`, so each reaches the endpoints of
`--egress-target-allow` alone. Each job runs `buildrules job-build` of a target with one
`download_file` and one written file, with the bucket of tierstore's S3 front as its store. The store
and two download hosts of the driver's, which count the connections they take, are in a second
network namespace of the guest behind a veth pair: the agent's firewall refuses a job every address
of the guest itself, and forwards it to these as it does to a farm host's endpoints. The driver
reads the store with signed requests of its own, and the firewall's rules and their counts with `nft`.

The first three cases run with an allow-list of the store and one download host. Then the agent is
started again with an allow-list of the store alone, and the last two run.

| Case | Passes when |
|---|---|
| a host the allow-list refuses | the job ends exit 1, its standard error the one line that names the download, `NetworkUnreachable` and the URL; the store, empty before, still lists nothing; the host, which serves the pinned bytes, took no connection; and the count of the firewall's `default-reject` rule grew |
| a pin the bytes do not have | the job ends exit 1, its standard error naming `PinMismatch`, the URL, the SHA-256 of the bytes and the pinned one, and that nothing was stored; the store still lists nothing; the host took one connection |
| a download that is admitted and matches | the job ends exit 0 having run its two actions; the store holds the blob under its SHA-256 with the host's bytes, an action's record that names it, and the target's record under the job's key; the host took one connection |
| the same download again, every download host refused | a target with another key and the same pinned file ends exit 0 having run its written file's action alone; no host took a connection, and no rule of the firewall that refuses counted a packet |
| a download not in the store, every download host refused | the job ends as the first case's does, on the host the third case downloaded from, so the allow-list of the case before it does refuse that host |

The pass conditions are the header of `crates/js-blackbox/src/downloads.rs`; its tests,
`crates/js-blackbox/tests/downloads.rs`, run in ci.yml with the workspace.

## The black-box test of the released lease server

`//crates/js-queue-blackbox:released_blackbox` is a `blackbox_test` of the released
js-lease-server: its queue order, its backfill and its store's cost, read only through what it
serves (the job API, the agents' wire and `/metrics`). `buck2 test` runs it on the build farm, on the
farm's base image, with two packages unpacked onto it: the server read out of its release archive
(the release's own in a release's `blackbox` job, and otherwise pinned to a release in
`crates/js-queue-blackbox/BUCK`; another release's archive is passed with
`-c blackbox.js_lease_server_url=... -c blackbox.js_lease_server_sha256=...
-c blackbox.js_lease_server_size=...`), and buildrules' pinned Postgres with its `pg_run`. Both are
written as a build by the crate's packer (`tests/bin/pack.rs`). The driver, the binary
`js-queue-blackbox-driver` (`crates/js-queue-blackbox/tests/bin/driver.rs`), starts a private
Postgres under `pg_run` (a unix socket, no network), applies the store's schema to a database for each
scenario, as the control host's installer does, and starts the server with the control host's command
line (`crates/js-blackbox/farm/js-server.args`) over that database. Every host is a stand-in: a
scripted fixture of the agents' wire with a certificate the driver mints, not the agent. It says
`passed` or `FAILED` for each scenario, with what broke, and the test is its exit status:

| Scenario | Passes when |
|---|---|
| Q1, queue order by class | with the farm's flags as a configuration file that adds a client of class `release` and one of class `pr-check`, and one host with room for one job: of twenty pr-check jobs and then one release job, the release job is placed before every pr-check job submitted less than 30 minutes before it (by the server's own queued times), and the jobs of a class are placed in the order they were submitted |
| Q2, backfill under load | with three hosts each running a job that leaves room for small jobs and not for the big one, a big job and then 120 small ones: in each of four passes the big job waits, small jobs are placed, and exactly one host is held for the big job; once that host's job ends, the big job is placed on it within three passes, ahead of every small job there |
| Q3, the store's cost | with sixteen full hosts sending load readings, over 20 and then 2,000 queued jobs: a window of heartbeat rounds that change nothing starts no thread for a store call (`js_store_call_threads_total` 0, and fewer thread ids handed out than four a heartbeat), writes no queued job's status (`js_queue_status_writes_total` flat), and runs no more statements a heartbeat at 2,000 queued than at 20; a SubmitJob runs no more statements at 2,000 queued than at 20 |

The red runs it is held to are the releases before each fix: v0.1.562 (no job classes: it refuses the
configuration's `class`), v0.1.568 (no backfill: no small job is placed while the big one waits) and
v0.1.487 (a thread for each Postgres statement, and none of the counters). It is one of the gate's
tests (the suite `//:blackbox`, step 8a), on the release's own server.

## The smoke bundle

A darwin bundle of one program that prints the host name, the user and uid it runs as, the macOS
version and its arguments, so that a Mac host is proven with one job
([docs/runbooks/mac-smoke-bundle.md](runbooks/mac-smoke-bundle.md)). Its tree and its recipe are
committed under `packaging/js-smoke-bundle/`; the recipe (`bundle.toml`) names the repository and tag
it is published under and the manifest digest the tree packs to, which
`cargo test -p xtask --test smoke_bundle` holds it to. Each release publishes it, in three jobs after
`deploy-tool`, none of which the deploy path waits for:

1. `smoke-bundle-pack` (`contents: read`) checks out the commit and runs `xtask release smoke-bundle
   pack`, which packs the tree with `js-bundle pack` and the recipe's fields, and fails unless the
   manifest digest is the recipe's. The layout goes to the next job as the artifact `smoke-bundle`.
2. `smoke-bundle-push` (`packages: write` alone; no checkout, no build) runs `xtask release
   smoke-bundle push`, which is `js-bundle push` of that digest to `ghcr.io/komira-ai/js/smoke`
   under the recipe's tag, with the job's own token given on standard input. The push first asks
   the registry what the tag names: the same digest ends it with nothing sent (`unchanged`);
   another digest is refused and the tag left as it is (a new bundle comes with a new tag); no
   tag yet uploads the config and the layer and puts the manifest under the tag (`pushed`). The
   package is linked to this repository by the manifest's `org.opencontainers.image.source`
   annotation.
3. `smoke-bundle-check` (`contents: read`) runs `xtask release smoke-bundle check`: it pulls the
   bundle by digest from the registry with the agent's registry client and no credentials, checks
   it as an agent does (the manifest against the digest, the bundle kind, every blob's length and
   digest, the config's rules), extracts its layer with the agent's extractor, and compares every
   entry with the committed tree: paths, kinds, execute bits, link targets and bytes. It fails while
   the package is not public: when the registry answers the manifest's fetch 401 or 403 (ghcr.io answers 401
   for a private package and 403 for one that is not there), the error says so after the
   registry's answer and names the owner's step ([Configuration the project owner must
   set](#configuration-the-project-owner-must-set)).

A failure of any of them makes the run red (`release-red` counts `smoke-bundle-check`, and so the
two before it); the release itself is published and deployed as without them. The bundle is not a
release asset and not in `SHA256SUMS`: its pin is its manifest digest.

## The gamma step

After a release is published, `gamma` tells the farm's update coordinator which version of the
lease server is wanted, so the hosts that run js-lease-server update themselves. It runs
`cargo xtask deploy` (`crates/xtask/src/deploy.rs`, which documents the calls) for one service,
`js-server`, the binary `js-lease-server`. js-agent is not set here: it is a hostkeeper service,
set by `hostkeeper-desired.yml` ([Deploying through hostkeeper](#deploying-through-hostkeeper)).
js-lease-server is not deployed by hostkeeper and has no Debian package: the host updater installs
it from its archive with its declaration (above).

The job reads `GET /v1/convergence?service=NAME` (the hosts live now are the baseline),
sets the version with `POST /v1/desired` (`{"service": NAME, "version": V, ...}`), then polls the
convergence every 30 seconds with a fresh OIDC token each time (audience: the coordinator's URL).
It passes when the coordinator says `converged` and every role has at least as many hosts at the
version as were live before. It fails when a host failed its update (`blocked`), when a role lost
hosts, when the counts have not changed for 20 minutes, after 60 minutes, when the token is
refused (401, 403: the coordinator's allow-list must name this repository, this workflow on `main`
and the service), or when another writer replaced the desired version.

**The version text** is the release version `X.Y.Z` of the `plan` job: the text `release stamp`
puts in the build, which each binary prints as the last word of `--version`
(`build` checks it) and which `js-lease-server` reports as its version in the coordinator
heartbeat. It is not the tag (`vX.Y.Z`) and has no commit suffix. It is defined in
one place, `deploy::check_version`, which refuses anything but three numbers without leading
zeros, so a different form fails the job before any call is made, whether or not a coordinator
is set. The workflow passes the plan's `version` output and derives nothing from it.

**It is off by default.** With the repository variable `JS_COORDINATOR_URL` empty or unset the job
prints `::notice::the deploy step is off` and passes. It sets nothing and holds no secret.
Repository variables (Settings, Secrets and variables, Actions, Variables):

| Variable | Meaning |
|---|---|
| `JS_COORDINATOR_URL` | the coordinator's control address, `https://<name>:<port>`; unset: the step is off |
| `JS_COORDINATOR_CA` | the CA certificate (public, PEM text) the coordinator's certificate chains to; unset: the runner's system roots |
| `TS_CLIENT_ID`, `TS_AUDIENCE` | when the coordinator is reachable only on a Tailscale network: the trust credential the job joins it with, as an ephemeral node tagged `tag:ci`, using its own OIDC token; either unset: no join |

The coordinator must already run the service `js-server` and allow this repository's `release`
workflow on `main` to set it; until it does, the calls are refused and
the job fails, so leave `JS_COORDINATOR_URL` unset until then. The job fails the run's last step
only: the release is already published, and "Re-run failed jobs" repeats the step.

## The control-plane deploy

After a release is published, `cp-deploy` deploys the release's linux-x86_64 image of
`js-lease-server` (`js-lease-server-X.Y.Z-x86_64-unknown-linux-musl.oci.tar`, above) to the Docker
Swarm service `js-server` of the control plane, through docker-swarm-updater. It calls that
repository's reusable workflow `komira-ai/docker-swarm-updater/.github/workflows/deploy.yml`, pinned
by the full commit the updater's allow-list names for the calling workflow (`c1fcc476...`, the
updater's v0.1.3); a newer commit is refused by the updater until its allow-list names it.

`cp-deploy-digest` comes first. It holds no permission and compiles nothing: it downloads the files
`publish` uploaded (the run's `release-assets` and `bundles` artifacts, the same bytes) and the
`xtask` that `deploy-tool` built, and runs that
`xtask release image-digest --dist dist --repo <owner/repo> --version X.Y.Z` (`crates/xtask/src/release/image_digest.rs`). That refuses the image
unless `SHA256SUMS` lists it exactly once with its SHA-256 and its bundle is there, then reads the
one manifest the image's `index.json` names, checks that the manifest's blob hashes to that digest,
and outputs `digest=sha256:<hex>` and the release's download addresses of the image and its bundle
(`https://github.com/<owner/repo>/releases/download/vX.Y.Z/<file>`).

`cp-deploy` then calls the deploy workflow with `id-token: write` alone and these inputs:

| Input | Value |
|---|---|
| `service` | `js-server` |
| `version` | the plan's `X.Y.Z`, as for `gamma` |
| `image-digest`, `image-url`, `bundle-url` | the outputs of `cp-deploy-digest` |
| `endpoint`, `audience` | the variables `CP_DEPLOY_ENDPOINT`, `CP_DEPLOY_AUDIENCE` |
| `environment` | `controlplane` |
| `wait-minutes` | 90 |
| `tailscale-oauth-client-id`, `tailscale-audience`, `tailscale-tags` | the variables `CP_DEPLOY_TAILSCALE_CLIENT_ID`, `CP_DEPLOY_TAILSCALE_AUDIENCE`, `CP_DEPLOY_TAILSCALE_TAGS` |

The signer inputs keep the called workflow's defaults: this repository, `.github/workflows/artifacts.yml`
and `refs/heads/main`, which is the signer of every attestation of the release. The called job runs in
this repository's environment `controlplane`, joins the updater's Tailscale network when
`CP_DEPLOY_TAILSCALE_CLIENT_ID` is set, and asks GitHub for a fresh OIDC token for each request.
docker-swarm-updater (its `docs/design.md`) checks the token's claims and the image's bundle against
the signer, then updates the service by digest; nothing in this repository enforces that side. The job passes when the deploy
is reported converged and fails otherwise, or when 90 minutes pass first (the deploy then goes on).

**Holding the update while the running server learns its job sizes (planned).** A start loads the
job sizes the last server kept in the state store and reads no ended job. Only a start that finds
none kept (the first of a release that keeps them, or a store no server of it wrote to) reads every
ended job its store holds to rebuild the history its job sizes come from, after it answers
`/readyz` 200; until that read ends a job that books nothing is sized from the newest runs the start
read alone, while each pass keeps what it sizes from for the next start. The running server says where its read is on
`GET /readyz/sizes` (its readiness listener, loopback only): 503 `teaching` during the read, 200
once there is nothing left to learn. Only docker-swarm-updater, on the control plane, can reach
the running task, so the hold is planned there: a service entry's `before_update` would name a
probe of that route, run inside the running task before Swarm is asked to update the service, a
bound (30 minutes for `js-server`) and a round (15 seconds); the update would go ahead once the
probe passes, or at the bound with the deploy record and the updater's log saying so, or at once
when the probe cannot run. Today docker-swarm-updater has no such key and the deploy replaces the
running server at once.

What this repository already does for it: `wait-minutes` is 90, so that the hold (30 minutes) and
the updater's converge timeout (40 minutes), which the hold would not count in, fit in the job's
wait with the fetch and push before them; and releases do not stack up behind a long deploy: a run
holds its turn until its `deployed` has ended, and of the runs waiting at `turn` meanwhile only the
newest publishes and deploys ("Several merges at once", above). With the hold in place, the pinned
client of `cp-deploy` prints `deploy <id>: running, phase before_update` when the hold starts and
the next phase when it ends; the per-round note is in the deploy's record on the deploy front.

The project owner sets up the environment `controlplane` with deployments from `main` only and no
required reviewer; this repository does not check that it is so.

**It is off by default.** With either of the repository variables `CP_DEPLOY_ENDPOINT` and
`CP_DEPLOY_TAILSCALE_TAGS` empty or unset both jobs are skipped and the release ends as it did
without them. The tags are required because the Tailscale join refuses a workload-identity client
id without tags. Repository variables (Settings, Secrets and
variables, Actions, Variables):

| Variable | Meaning |
|---|---|
| `CP_DEPLOY_ENDPOINT` | the deploy front, `http[s]://host[:port]`; unset: the deploy is off |
| `CP_DEPLOY_AUDIENCE` | the audience of the OIDC tokens, the one the deploy front is configured with |
| `CP_DEPLOY_TAILSCALE_CLIENT_ID`, `CP_DEPLOY_TAILSCALE_AUDIENCE` | the Tailscale workload-identity client the job joins the deploy front's network with, and its audience; the client id unset: no join |
| `CP_DEPLOY_TAILSCALE_TAGS` | the tags the ephemeral node takes, ones that client can issue; unset: the deploy is off |

Like `gamma`, the deploy fails the run's last steps only: the release is already published, and
"Re-run failed jobs" repeats it. The rules of the two jobs are pinned by
`crates/xtask/tests/apt_workflow` (`cp_deploy.rs`).

## Recovery

Open the failed run on the Actions page and use "Re-run failed jobs", not "Re-run all jobs": the files
that were built and verified are kept and nothing is built twice. Re-running only the failed jobs
keeps the `plan` job that succeeded, with its outputs: `plan` does not look at `main` again. The
guards of such a re-run are in the jobs that run again: `publish` checks the tag before it
publishes (and once more right before the publishing call), and artifacts.yml's `verify` checks the
attestations against the commit. "Re-run all jobs" runs `plan` again, which checks that `main` is still at the
commit and may find nothing to release.

A published release is never changed: its files are never deleted or replaced and its commit never
moves. A draft is not published and has no tag, so `publish` may replace it: a draft that targets
another commit, or holds a file that differs from this run's, is deleted and made again, and a file
whose upload did not finish is deleted before it is uploaded again.

| What happened | State | What to do |
|---|---|---|
| `plan`, `build`, `sums`, `attest` or `verify` failed | No tag, no release | Re-run failed jobs. After `verify` failed nothing was published; fix the cause (a change to the workflow is a new push) or re-run. |
| An apt job of `testing` failed, or all three attempts lost the race | The release is published; the suite holds this version or not | Re-run failed jobs: a re-run of a read job reads again, and a write never puts other bytes in the pool under a name it holds. A package already in the pool is accepted when its bytes are equal. |
| `check-apt` failed | The release and `testing` hold the version; `stable` does not | Nothing is promoted, and `blackbox` is skipped, so neither `desired` nor the control-plane deploy runs: hosts and the control plane keep their version. Fix forward: the next release supersedes it in `testing`. |
| `beta-macos-pkg`, `beta-macos-first-install` or another black-box test failed, or `blackbox` itself (a test of its suite on the build farm, or the farm) did | The release is published (and in `stable` when `check-apt` passed), but not deployed: the farm and the control plane keep their version; RELEASE-RED is open | Fix forward with a new push, or re-run the failed jobs (once the build farm answers, when it was the cause): `blackbox` runs again, and `desired` and the control-plane deploy follow when it passes. |
| `beta-linux-arm64` failed (an arm64 test) | The release is published without the arm64 package; the apt repository is not written and nothing is deployed; RELEASE-RED is open | Fix forward with a new push. Re-running the failed jobs runs the arm64 tests again; when they pass, `promote-arm64` adds the package and the apt jobs, the gate and the deploy follow. |
| Another beta job or `promote-macos` failed | The release is published and deployed; RELEASE-RED is open | Fix forward with a new push; its green release run closes the issue. Re-running the failed jobs adds the macOS archives when the four beta jobs `promote-macos` needs pass. |
| A run that `turn` gave the turn failed after it, and a newer release has been published since | The failed run is older than what is deployed | Do not re-run its failed jobs: a re-run keeps its `turn`, and its `gamma` or control-plane deploy would move those back to the older version (`desired` checks and starts nothing for an older release, so hostkeeper is not moved). Fix forward. |
| `turn` failed or timed out | Nothing published by this run | A newer push releases the change. `turn` fails on an error reading the runs or releases, or after three hours waiting for an older run's `deployed`. |
| The run was green but `publish` and everything after it were skipped | `turn` said `go=false` | A newer run has the turn, or a newer release is published: it carries this change. Nothing to do. |
| hostkeeper raises `failed_update` with `manifest_invalid` for the service `js-vm-payload` in a host group | Nothing of this release: no release sets `js-vm-payload`, a package retired when js-agent's amd64 package took its files. The group still lists it, at a version that was set on the coordinator outside `hostkeeper-desired.yml`, and every hostkeeper daemon refuses that version's manifest, which has no hook command and no run unit (the tests of `release::desired::manifest` hold every manifest a release sends to the daemon's rules of a manifest's fields, hook and run units). js-agent's own version is ordered to the group as before | Do not retry it: it is refused again. An operator takes `js-vm-payload` out of the group's package list (hostkeeper's `HostGroups.Put`), which drops its desired version and orders the package removed from the group's hosts, which hold none of it. |
| An apt job of `stable` failed | `testing` holds the version, `stable` may not | Re-run failed jobs. |
| `publish` failed before the release was published (an upload, the draft) | A draft release, no tag | Re-run failed jobs. The run finds the draft of the version, deletes a half-uploaded file, adds the files it lacks and publishes it. |
| `main` moved after such a failure and the new push plans the same version | A draft at the older commit | Nothing to do: the new run deletes the stale draft (or one holding a file that differs), makes a new one and publishes it. |
| `publish` says the tag appeared and names another commit | A draft, nothing published, a tag on the wrong commit | The tag was pushed by hand. Check that the commit is not on `main` (`git merge-base --is-ancestor <commit> origin/main` says no, exit status 1), delete the tag (`git push origin :refs/tags/vX.Y.Z`; the tag ruleset lets the owner), and re-run failed jobs. If the commit is on `main`, see the row for a release on the wrong commit. |
| `plan` chose a version whose tag exists on a commit that is not on `main`, and `publish` fails at its tag check on every run | A hand-pushed tag, no release | List the commits the tag names (`git ls-remote origin 'refs/tags/v*'`) and check each is not on `main`: `git fetch origin main` then `git merge-base --is-ancestor <commit> origin/main`, which exits 1 for a commit that is not. Delete such a tag (`git push origin :refs/tags/vX.Y.Z`), then re-run failed jobs (or push a change that ships). Never delete a tag whose commit is on `main` or that a published release uses. |
| A published release is on the wrong commit (the tag does not name the commit the files were built from) | A public release that must not be trusted | Its files are not changed and the release is not edited. Mark it so on the release page and in a new issue, and cut the next version by pushing a change that ships; users verify with `--source-digest` (above), which fails for these files at the tag's commit. |
| `publish` failed at the last call or after it | Possibly the tag and a published release | Re-run failed jobs: the tag stays, files the release lacks are added, the tag is checked to name the commit. |
| `publish` says a file differs | The release holds a file that is not this run's | Never delete or replace assets of a published release. Cut a new version: push a change that ships (the next version counts from the tag). |
| The run was green but released nothing | `plan` printed why | a later release exists past the commit, or nothing that ships changed. Nothing to do. |
| "Re-run all jobs" after a successful release | The release is complete | It rebuilds the same files and signs them again; `publish` compares each against the release and keeps them, and keeps the release's bundles without comparing them (each signing writes new bytes for the same file). If a file differs the run fails and nothing is changed. |

Runs that wait: a release run starts with its push and does not wait for `ci`; it waits only at `turn`, for an older
run's publish and deploy. If a job of `ci` fails, the release has gone out and only the `ci` run is red; the fix is the next push.

There is no dispatch and no tag trigger for `release.yml`: a `v*` tag pushed by hand does not start a release, and
it has no `workflow_dispatch`. An old run that is re-run with "Re-run all jobs" cannot publish its
old commit under a newer release, because `plan` finds a later tag past it, and `publish` checks the tag order again. A re-run of only the failed jobs does not run `plan`
again; the tag checks in `publish` and the attestation check in artifacts.yml's `verify` are what guard it (the draft
it finds is replaced when it targets another commit). To release by hand there is nothing to do but merge a change that ships.
