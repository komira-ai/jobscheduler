//! `cargo xtask <verb>`: the repository's CI logic, in Rust with tests, so each workflow
//! step is one command (the alias is in `.cargo/config.toml`).
//!
//! - `fetch --url <url> --sha256 <hex> --out <path> [--extract tar.gz|tar.xz --member <path>
//!   [--tree] | --extract zst] [--cache <path>]` ([`fetch`]): a pinned tool, downloaded over
//!   HTTPS (or taken from the file the actions cache restored at `--cache`) and refused unless
//!   its SHA-256 matches, before anything is unpacked or written; `--extract zst` is one
//!   zstd-compressed file (buck2's release form), decompressed whole.
//! - `farm-workers --buck2 <path>` ([`farm::workers`]): the farm lane's first check
//!   (`.github/workflows/farm.yml`): refused unless buck2 gives buildrules the farm's worker
//!   property set.
//! - `farm-table --buck2 <path> --buildrules <path> --patch <path> --summary <path> --repo
//!   <owner/name> --run-id <id>` ([`farm::table`]): the farm lane's check of the generated build
//!   table with the `buildrules` command line the lane built: refused when it is stale, with what
//!   `buildrules sync` changed written as a patch to `--patch` and the command that applies it to
//!   the job summary `--summary`. The lane's buck2 builds on the farm run through komira's
//!   buck2-farm action, not through xtask.
//! - `mac-farm --address <grpc://host:port> --properties <k=v,...> --scratch <dir> [--output
//!   <path>]... [--env NAME=VALUE]... -- <cargo arguments>` ([`mac_farm`]): one Cargo command of
//!   this checkout run on a Mac of the build farm as one REAPI action, with the checkout, the
//!   crates of `Cargo.lock` for `aarch64-apple-darwin` and the pinned Rust toolchain as its
//!   inputs; its output printed, and each `--output` it made fetched to the same path here.
//!   With no `--address` it fails, naming `FARM_ADDRESS`.
//! - `debs --pins <file> --dir <dir>` ([`debs`]): the Debian packages a CI job installs with
//!   `dpkg`, pinned by version and SHA-256 in a file of `.github/debs/`: the files the actions
//!   cache restored into `--dir` when they match, and otherwise each downloaded from the pinned
//!   mirrors in turn, in bounded rounds, and refused unless its SHA-256 matches.
//!
//! - `release plan --head <sha>`, `release stamp --to <version>`,
//!   `release next-version --version <version>` and `release stage --bin <name>
//!   --target <triple> --version <version> --out <dir>` ([`release`]): whether a commit of main
//!   is released and as which version, setting that version in the CI checkout before the build,
//!   the patch version after a version (the macOS update package's), and laying down the files
//!   of each release archive (docs/release.md).
//!
//! - `release pack --bins "<bin> ..." --target <triple> --version <version> --mtime-of <commit>
//!   --out <dir>` ([`release::pack`]): each binary's release archive, staged as `release stage`
//!   stages it and packed as a reproducible `.tar.gz` (name order, the commit's time, owner 0/0,
//!   no name or time in the gzip header).
//! - `release macos-leg --target <triple> --builds "<package>:<bin> ..." --min-macos <x.y> --out
//!   <dir>` ([`release::macos_leg`]): on a Mac, the release's macOS leg from a checkout:
//!   the release build of each binary, its archive directory, its minimum macOS and its
//!   `--version`; nothing is uploaded.
//! - `release check-code-signature <binary> --program <name> [--codesign <program>]`
//!   ([`release::code_signature`]): on a Mac, refuses a js-agent program unless it is signed as the
//!   release signs it (Developer ID Application, the team, its identifier, hardened runtime,
//!   timestamp, its designated requirement), against the table of [`release::mac_programs`].
//! - `release deb --binary <path> --version <X.Y.Z> --platform linux-x86_64|linux-arm64 [--vm <dir>]
//!   --out <dir>` ([`release::deb`]): the js-agent Debian package of one Linux platform, byte for
//!   byte the same for the same inputs; with `--vm` (linux-x86_64 alone) it also carries the VM
//!   files the build farm laid out in `<dir>`, and is checked once written.
//! - `release desired --repo <owner/repo> --version <X.Y.Z> --after-run <id> --dir <dir> [--output <file>]
//!   [--pkg-url <url>]`
//!   ([`release::desired`]): the targets the hostkeeper set of js-agent is given for a release, or
//!   `set=false`. Refused unless the release's `.deb`s are in the stable apt index at the digests
//!   of its `SHA256SUMS`. With `--pkg-url` the published signed Mac package is added as the
//!   `macos-arm64` target (`set-mac=true`), or left out when it is not published (`set-mac=false`).
//! - `release turn --repo <owner/repo> --workflow <file> --run-number <N> --version <X.Y.Z> [--poll-seconds <S>]
//!   [--output <file>]` ([`release::turn`]): the job of `release.yml` before `publish`: waits while an
//!   older run holds the turn to publish and deploy, and writes `go=false` when a newer release or run
//!   has overtaken this one, so only the newest of several queued runs deploys.
//! - `release blackbox-package --dist <dir> --repo <owner/repo> --version <X.Y.Z> [--output <file>]`
//!   ([`release::blackbox_package`]): the release's address of its linux-amd64 js-agent package
//!   and of its linux-x86_64 js-lease-server tarball, each held to `SHA256SUMS`, with its SHA-256
//!   and size: the package and the server the gate before the farm runs the black-box tests on.
//! - `release image-digest --dist <dir> --repo <owner/repo> --version <X.Y.Z> [--output <file>]`
//!   ([`release::image_digest`]): the manifest digest of the release's linux-x86_64 image of
//!   js-lease-server, held to `SHA256SUMS`, and the release's addresses of the image and its bundle:
//!   what the control plane's deploy of `js-server` is given.
//! - `release smoke-bundle pack --tree <dir> --out <dir>`, `release smoke-bundle push --layout
//!   <dir> --user <name> --password-file <file>` and `release smoke-bundle check --tree <dir>
//!   --scratch <dir>` ([`release::smoke_bundle`]): the smoke bundle packed from its committed
//!   tree and refused unless it gives the digest its recipe names, pushed to the recipe's
//!   repository and tag (a held tag is never moved), and pulled back by digest anonymously and
//!   compared with the tree, every byte.
//! - `merge-profiles --dir <dir> --out <file> [--rustc <program>]` ([`merge_profiles`]): one
//!   indexed coverage profile from the raw ones a coverage shard wrote at the top of `--dir`,
//!   merged by the toolchain's llvm-profdata from a list file; a raw profile cut short is
//!   left out by name and counted, and a merge llvm-profdata refuses names each profile it
//!   refuses alone.
//! - `coverage-shard --plan <file> --shard <k> --of <n> -- <program> <args>...`
//!   ([`coverage_shard`]): one coverage shard of `ci.yml` (the plan `.config/coverage-shards.toml`)
//!   or one unit-test shard of `release.yml` (`.config/release-shards.toml`): the program run
//!   once for the named long tests the plan gives shard `k`, and once for each
//!   light slice it gives it, with the filterset and partition of the run appended to its
//!   arguments; every run is started even when an earlier one failed.
//! - `postgres-for-tests --bin-dir <dir> --data-dir <dir> --socket-dir <dir> --github-env <file>`
//!   ([`postgres_for_tests`]): a Postgres server for the tests that need one, on a runner with
//!   no service container (the macOS job), and its URL for the later steps.
//! - `mac-test-artifact --test <name> --target <triple> --build-json <file> --out <dir> --commit
//!   <sha> --summary <file> --github-env <file>` ([`mac_test_artifact`]): a Mac root test binary
//!   and the `js-agent` it starts, staged for an operator with their SHA-256 sums.
//!
//! - `agent-handover-check --server <url> --token-file <file> --out-dir <dir> --host <id>...
//!   [--ca-cert <file>] [--samples <n>] [--interval-secs <s>] [--js <program>]` ([`handover`]):
//!   read-only, through `js`, while a js-agent release rolls onto the hosts: fails a host that
//!   did not move to a new agent version, was seen cordoned (it drained) or tainted, or lost,
//!   failed or started again a job that ran on it before (docs/runbooks/agent-handover-check.md).
//! - `deploy --service NAME... --version X.Y.Z --url <coordinator>` ([`deploy`]): the gamma
//!   step of a release, setting the version of each service on the update coordinator in
//!   order and waiting for it to converge (docs/release.md).
//! - `crun-tests [--sudo <path>] [--root <dir>] [--job-user <name>]` ([`crun_tests`]): the
//!   real-`crun` tests of `js-contain` (every one `#[ignore]`d under a plain `cargo test`),
//!   each test target built as this user and run in a `Delegate=yes` system unit of its own;
//!   with `--job-user`, the targets of a root daemon, run as root, which start every
//!   container as that user.
//! - `mac-root-tests --work <dir> [--sudo <path>] [--root <dir>] [--only <target>]...`
//!   ([`mac_root`]): on a Mac with no lease users, the root tests of `js-mac-provision`,
//!   `js-treestore`, `js-mac-pool` and `js-agent` (every one `#[ignore]`d under a plain
//!   `cargo test`; with `--only`, the named targets alone), built as this user and run as
//!   root through `sudo -n` from the new directory `--work`, the users the `js-agent` ones make
//!   deleted after each, and a table of every test's result printed and written to
//!   `target/mac-root-tests/table.tsv`.
//! - `unit-result --unit <name> --count-file <path> [--sudo <path>]` ([`crun_tests::check_unit`]): fails unless a
//!   system unit a step ran with `systemd-run --wait` exited 0, by the unit's own result, and
//!   ran at least one test, by the `--count-file` its `count-run` wrote.
//!   Each unit runs its binary through `count-run --count-file <path> -- <binary> <args>...`
//!   ([`count_run`]), which writes the number of tests the binary ran; a target fails unless
//!   that count is at least one.
//! - `channels gate|assume|apt|check-apt ...` ([`channels`]): the release's .debs published to the apt
//!   repository at `packages.komira.ai/apt` (suite `testing`, then `stable` once the install check
//!   passed), and the check that the package installs from `testing` in a clean Ubuntu system.
//! - `channels pkg upload --dir <dir> --version <X.Y.Z> --bucket <b> --work <dir>`
//!   ([`channels::pkg`]): the signed macOS installer package and its `SHA256SUMS` into
//!   `pkg/jobscheduler/<X.Y.Z>/` of the same bucket, each put once.
//! - `channels descriptor write --bucket <b> --work <dir> [--distribution-id <id>]`
//!   ([`channels::descriptor`]): `js-agent` mapped to `pkg/jobscheduler` in the repository's
//!   `hostkeeper-repository.json`, the one entry of it this repository writes.
//! - `pkg stage-macos` and `pkg check-macos` ([`macpkg`]): the macOS installer package's
//!   payload (it has no script), laid down for `pkgbuild`, and the built package read back with
//!   `pkgutil` and `lsbom` and refused unless it is exactly that.
//! - `pkg build-macos --version <X.Y.Z>` ([`macpkg::build`]): the package of a stamped checkout
//!   built on a Mac in one command, as the `js-agent-macos-pkg` action builds it: `js-agent`
//!   and its version line, the stage (which renders the two plists) and the plists' lint,
//!   `pkgbuild` and `productbuild`, the read-back, and the sums of the package and of the program.
//! - `site-demo [--out <path>] [--bin-dir <dir>] [--port <n>] [--job-port <n>] [--ready-timeout <s>]` ([`site_demo`]):
//!   records the demonstration the home page of the documentation shows (`docs/index.md`), into
//!   `target/demo.transcript` by default: builds the server and the client, starts the server with the
//!   job service on and a pool no agent joins, submits a GPU job (refused, since no host could serve
//!   it) and lists the jobs.
//! - `queue-run --repo <owner/name> --workflow <file> --job <name>... --key-input <path>...
//!   --before <commit> --attempt <n> --github-output <file>` ([`queue_run`]): whether a push to
//!   main takes the result of the merge queue's run that passed the same tree, instead of running
//!   the jobs again.
//! - `gen-job-surface --out <dir> [--descriptor <path>]` ([`job_surface`]): the job commands
//!   of `js`, the methods of `js_client::jobs::JobClient`, the same calls and commands as Mojo
//!   tables, and the page that says how they are generated, rendered from the job service's
//!   descriptor set by js-job-surface into a directory outside the source tree, to read them.
//!   The builds of js-client and js-cli write the same Rust files into their own output
//!   directories, and the Buck2 target `//crates/js-job-surface:mojo_tables` the same Mojo
//!   tables, which `src/js_job_surface` is compiled from.
//! - `check-report [--root <dir>]` ([`report`]): fails on a crate, path, anchor, test,
//!   constant or metric the technical report, `docs/report/jobscheduler.html`, quotes that the
//!   tree does not have, and writes nothing. The test `cargo test -p xtask --test report` runs
//!   it on this tree.
//! - [`doc_refs`]: every `js` command the runbooks show and every `/v1/` route they and
//!   `docs/http-gateway.md` name exists, used by the `doc_refs` test rather than a verb:
//!   `cargo test -p xtask --test doc_refs`.
//! - `determinism [--root <dir>]` ([`determinism`]): no clock or random source is read in the
//!   crates a `js-sim-cell` run links, but at the sites its allow-list names, each with a
//!   reason (docs/simulation.md). The test `cargo test -p xtask --test determinism` runs it on
//!   this tree.
//! - `image-recipe --out <dir> [--root <dir>] [--pins <file>]` ([`image`]): the build
//!   description of the machine images of `linux-x86_64` and `linux-arm64` (js-agent, crun and
//!   hostkeeper baked in, each pinned by URL and SHA-256), and the cloud-init seed that builds
//!   each one from its base image (docs/runbooks/machine-images.md).
//! - [`layering`]: the workspace's layer rules (`layers.toml`), used by the `layering`
//!   test rather than a verb: `cargo test -p xtask --test layering`.
//! - [`port_probes`]: no Rust file under `crates/` binds a socket to port 0 only to read its
//!   port and let it go (the number is free only until something else binds it), used by a test
//!   rather than a verb: `cargo test -p xtask --test port_probes`.
//! - [`spawn_sites`]: every program the crates `js-agent` and `js-mac-session` are built
//!   from (themselves and their path dependencies built for macOS) start goes through
//!   `js_mac_session::disclaim`, and only the files of `KEEPERS` keep a program's privacy
//!   responsibility, used by tests rather than a verb: `cargo test -p xtask --test
//!   spawn_sites` and `--test spawn_sites_keepers`.
//!
//! Exit status: 0 when the verb passed, 1 when it failed (one reason on stderr), 2 on a
//! usage error.

use std::io::Write;
use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand};

/// `agent-handover-check`: the check lives in its own crate, so the build farm can build its
/// program (`js-handover-check`) without this one.
pub use js_handover_check as handover;

pub mod channels;
pub mod count_run;
pub mod coverage_shard;
pub mod crun_tests;
pub mod debs;
pub mod deploy;
pub mod determinism;
pub mod doc_refs;
pub mod farm;
pub mod fetch;
pub mod image;
pub mod job_surface;
pub mod layering;
pub mod mac_farm;
pub mod mac_root;
pub mod mac_test_artifact;
pub mod macpkg;
pub mod merge_profiles;
pub mod port_probes;
pub mod postgres_for_tests;
pub mod queue_run;
pub mod release;
pub mod report;
pub mod site_demo;
pub mod spawn_sites;
pub mod test_build;

/// Why a verb failed.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// A release verb failed.
    #[error(transparent)]
    Release(#[from] release::Error),
    /// `release check-code-signature` refused a program.
    #[error(transparent)]
    CodeSignature(#[from] release::code_signature::Error),
    /// `release desired` set nothing, or could not tell.
    #[error(transparent)]
    Desired(release::desired::Error),
    /// `release turn` could not decide.
    #[error(transparent)]
    Turn(release::turn::Error),
    /// `release blackbox-package` gave no package.
    #[error(transparent)]
    BlackboxPackage(release::image_digest::Error),
    /// `release image-digest` gave no digest.
    #[error(transparent)]
    ImageDigest(#[from] release::image_digest::Error),
    /// `release promote` did not add the files to the release.
    #[error(transparent)]
    Promote(#[from] release::promote::Error),
    /// `release smoke-bundle` failed.
    #[error(transparent)]
    SmokeBundle(#[from] release::smoke_bundle::Error),
    /// The agent hand-over check did not pass. A usage error of it is [`Error::Usage`].
    #[error(transparent)]
    Handover(handover::Error),
    /// The deploy verb failed.
    #[error(transparent)]
    Deploy(#[from] deploy::Error),
    /// The determinism lint failed, or could not read the tree.
    #[error(transparent)]
    Determinism(#[from] determinism::Error),
    /// A check of the farm lane failed.
    #[error(transparent)]
    Farm(#[from] farm::Error),
    /// A Cargo command on a build farm Mac failed, or its outputs could not be fetched.
    #[error("mac-farm: {0}")]
    MacFarm(#[from] mac_farm::Error),
    /// The fetch verb failed.
    #[error(transparent)]
    Fetch(#[from] fetch::Error),
    /// The debs verb failed.
    #[error(transparent)]
    Debs(#[from] debs::Error),
    /// A channels verb (the apt repository, its install check) failed. A usage error of one is
    /// [`Error::Usage`], through the conversion in [`channels`].
    #[error(transparent)]
    Channels(channels::Error),
    /// The macOS package could not be staged or checked.
    #[error(transparent)]
    MacPkg(#[from] macpkg::Error),
    /// The macOS package could not be built.
    #[error(transparent)]
    MacPkgBuild(#[from] macpkg::build::Error),
    /// A program `count-run` ran ended with a failure status, which is also this one's.
    #[error("the program ended with status {0}")]
    Child(u8),
    /// The site demonstration could not be recorded.
    #[error("site-demo: {0}")]
    SiteDemo(#[from] site_demo::Error),
    /// The answer of `queue-run` could not be written.
    #[error(transparent)]
    QueueRun(#[from] queue_run::Error),
    /// The Postgres server for the tests could not be started.
    #[error(transparent)]
    PostgresForTests(#[from] postgres_for_tests::Error),
    /// A Mac root test binary could not be staged.
    #[error("mac-test-artifact: {0}")]
    MacTestArtifact(#[from] mac_test_artifact::Error),
    /// A coverage shard could not be run, or a run of it failed. A usage error of it is
    /// [`Error::Usage`].
    #[error("coverage-shard: {0}")]
    CoverageShard(coverage_shard::Error),
    /// A coverage shard's raw profiles could not be merged.
    #[error("merge-profiles: {0}")]
    MergeProfiles(#[from] merge_profiles::Error),
    /// The real-crun tests or the Mac root tests, or the build of their targets, failed.
    #[error(transparent)]
    CrunTests(#[from] test_build::Error),
    /// The machine image recipes could not be made.
    #[error("image-recipe: {0}")]
    Image(#[from] image::Error),
    /// The job surface could not be generated or written.
    #[error(transparent)]
    JobSurface(#[from] job_surface::Error),
    /// The report's generated block could not be written, or the report does not hold to the
    /// tree.
    #[error(transparent)]
    Report(#[from] report::ReportError),
    /// Flags that do not fit together (exit status 2, like a clap error).
    #[error("{0}")]
    Usage(String),
}

/// The command line: one verb.
#[derive(Parser)]
#[command(name = "cargo xtask", about = "The repository's CI steps")]
struct Cli {
    #[command(subcommand)]
    verb: Verb,
}

/// The verbs.
#[derive(Subcommand)]
enum Verb {
    /// Download a pinned file, check its SHA-256 and install it (mode 0755), or with `--tree`
    /// a directory of a tar.
    Fetch {
        /// Where to download it from (HTTPS; redirects must stay on HTTPS). With `--cache`, it
        /// may be given more than once: the URLs are tried in turn, in rounds, on a miss.
        #[arg(long, required = true)]
        url: Vec<String>,
        /// The SHA-256 of the download (before unpacking), 64 lowercase hex digits.
        #[arg(long)]
        sha256: fetch::Sha256,
        /// The file to install (with `--tree`, the directory); its directory is created when
        /// missing.
        #[arg(long)]
        out: PathBuf,
        /// How the download is packed (default: it is the file).
        #[arg(long, value_enum)]
        extract: Option<fetch::Format>,
        /// The file to take out of a tar (`--extract`): its path inside the archive; with
        /// `--tree`, the directory to take. Not given with `--extract zst`.
        #[arg(long)]
        member: Option<PathBuf>,
        /// Install the directory `--member` and everything under it as the directory `--out`.
        #[arg(long)]
        tree: bool,
        /// The file the actions cache restores and saves: when it exists it is checked and
        /// used in place of the download; when it does not, the checked download is kept there.
        #[arg(long)]
        cache: Option<PathBuf>,
    },
    /// Fail unless buck2 gives buildrules the build farm's worker property set (the `farm`
    /// workflow's first check, before any build).
    FarmWorkers {
        /// The buck2 program.
        #[arg(long)]
        buck2: PathBuf,
    },
    /// Fail unless the generated build table is fresh, handing over a stale table's fix as a
    /// patch (the `farm` workflow's step between its two builds on the farm).
    FarmTable {
        /// The buck2 program, which `buildrules sync` is given.
        #[arg(long)]
        buck2: PathBuf,
        /// The `buildrules` command line, built from the pinned buildrules cell.
        #[arg(long)]
        buildrules: PathBuf,
        /// Where a stale table's patch (what `buildrules sync` changed) is written.
        #[arg(long)]
        patch: PathBuf,
        /// The job summary a stale table's fix is appended to.
        #[arg(long)]
        summary: PathBuf,
        /// The repository of the run, `owner/name`, for the command that downloads the patch.
        #[arg(long)]
        repo: String,
        /// The run's id, for the command that downloads the patch.
        #[arg(long)]
        run_id: u64,
    },
    /// Run a Cargo command of this checkout on a Mac of the build farm as one remote action
    /// (its toolchain and crates sent with it), print its output, and fetch the files it makes.
    MacFarm(mac_farm::Args),
    /// Make a directory hold exactly the pinned Debian packages of this host's architecture,
    /// each checked against its SHA-256: those already there, the rest downloaded.
    Debs {
        /// The pins file (`.github/debs/<set>.toml`).
        #[arg(long)]
        pins: PathBuf,
        /// The directory the actions cache restores and saves; created when missing.
        #[arg(long)]
        dir: PathBuf,
    },
    /// Set the release's version for services on the update coordinator and wait for them.
    Deploy(deploy::Args),
    /// Watch hosts, read-only, while a js-agent release rolls onto them, and fail one that did
    /// not hand its running jobs to the new agent.
    AgentHandoverCheck(handover::Args),
    /// Fail unless every clock and random-source site in the crates the simulation cell
    /// links is on the lint's allow-list, and every entry of the list matches a site.
    Determinism {
        /// The repository root.
        #[arg(long, default_value = ".")]
        root: PathBuf,
    },
    /// Run the real-crun tests of js-contain, each test target in its own `Delegate=yes`
    /// system unit as this user (a Linux host with crun, uidmap and passwordless sudo).
    CrunTests {
        /// The sudo program; it is run with `-n`, so it never prompts.
        #[arg(long, default_value = "sudo")]
        sudo: PathBuf,
        /// The repository root, where cargo builds the test targets.
        #[arg(long, default_value = ".")]
        root: PathBuf,
        /// Run the tests of a root daemon instead: each target in a unit as root, starting
        /// every container as this job user (an existing account with a subordinate id
        /// range).
        #[arg(long)]
        job_user: Option<String>,
    },
    /// Run the Mac root tests of js-mac-provision, js-treestore, js-mac-pool and js-agent as
    /// root on this Mac (one with no lease users), from a new work directory, and print a
    /// table of every test's result.
    MacRootTests {
        /// The work directory, made root-owned with mode 0755; it must not exist, and its
        /// parent must (`/Users/Shared/<name>` suits).
        #[arg(long)]
        work: PathBuf,
        /// The sudo program; it is run with `-n`, so it never prompts.
        #[arg(long, default_value = "sudo")]
        sudo: PathBuf,
        /// The repository root, where cargo builds the test targets.
        #[arg(long, default_value = ".")]
        root: PathBuf,
        /// Run only the target of this key (repeatable, e.g. `native_isolation`); every
        /// target when not given.
        #[arg(long)]
        only: Vec<String>,
    },
    /// Fail unless the system unit a step ran with `systemd-run --wait` (without
    /// `--collect`) exited 0, reading the unit's own result rather than `systemd-run`'s
    /// exit status, and clear the unit's failed state.
    UnitResult {
        /// The sudo program; it is run with `-n`, so it never prompts.
        #[arg(long, default_value = "sudo")]
        sudo: PathBuf,
        /// The unit's name (`--unit` of the `systemd-run`).
        #[arg(long)]
        unit: String,
        /// The file the unit's `count-run` wrote the number of tests it ran to: the unit
        /// fails unless it holds a count of at least one.
        #[arg(long)]
        count_file: PathBuf,
    },
    /// Run a test binary and write the number of tests it ran to a file (what a `crun-tests`
    /// unit runs; the exit status is the binary's).
    CountRun {
        /// Where to write the count.
        #[arg(long)]
        count_file: PathBuf,
        /// The test binary and its arguments.
        #[arg(last = true)]
        command: Vec<std::ffi::OsString>,
    },
    /// Run one coverage shard: the command once for the long tests the plan gives the shard,
    /// and once for each light slice it gives it, each with its own filterset appended.
    CoverageShard(coverage_shard::Args),
    /// Record the demonstration the home page of the documentation shows (a build of the server and
    /// the client, a server on 127.0.0.1 with the job service on, a job submitted and the jobs listed).
    SiteDemo {
        /// The repository root, where cargo builds.
        #[arg(long, default_value = ".")]
        root: PathBuf,
        /// Where to write the transcript (default: `target/demo.transcript` under `--root`).
        #[arg(long)]
        out: Option<PathBuf>,
        /// Use the `js-lease-server` and `js` in this directory instead of building them.
        #[arg(long)]
        bin_dir: Option<PathBuf>,
        /// The server's port on 127.0.0.1; the recording shows the default, 7300.
        #[arg(long, default_value_t = site_demo::DEFAULT_PORT)]
        port: u16,
        /// The job service's port on 127.0.0.1; the recording shows the default, 7301.
        #[arg(long, default_value_t = site_demo::DEFAULT_JOB_PORT)]
        job_port: u16,
        /// How many seconds to wait for the server to answer.
        #[arg(long, default_value_t = site_demo::READY_TIMEOUT.as_secs())]
        ready_timeout: u64,
        /// The directory the run's scratch directory is made in, and removed from after (default:
        /// `target` under `--root`, cargo's own directory of the workspace).
        #[arg(long)]
        scratch: Option<PathBuf>,
    },
    /// Whether a push to main takes the result of the merge queue's run of the same tree
    /// (writes `reused=true` and the run's id, or `reused=false`, with the reason).
    QueueRun(queue_run::Args),
    /// Start a Postgres server for the tests that need one, from an installed Postgres's
    /// programs, and append its URL (`KBF_TEST_POSTGRES_URL`) to the workflow's environment file.
    PostgresForTests(postgres_for_tests::Args),
    /// Stage a Mac root test binary and the `js-agent` it starts, checked to be arm64 Mach-O
    /// executables, with their SHA-256 sums, for the manual Mac root-test workflows.
    MacTestArtifact(mac_test_artifact::Args),
    /// Merge the raw coverage profiles at the top of a directory into one indexed profile,
    /// with the toolchain's llvm-profdata.
    MergeProfiles(merge_profiles::Args),
    /// Render the job commands of js, the job client's methods and their page from the job
    /// service's descriptor set into a directory outside the source tree.
    GenJobSurface(job_surface::Args),
    /// Fail when the technical report quotes what the tree does not have.
    CheckReport(report::Args),
    /// Write the build descriptions of the linux-x86_64 and linux-arm64 machine images, and the
    /// cloud-init seed that builds each one (no network: every archive is pinned).
    ImageRecipe(image::Args),
    /// The apt repository the release is published to, and the check that it installs.
    Channels {
        /// Which verb.
        #[command(subcommand)]
        verb: channels::Verb,
    },
    /// The js-agent Linux package.
    Pkg {
        /// Which step.
        #[command(subcommand)]
        verb: PkgVerb,
    },
    /// The continuous release's decisions.
    Release {
        /// Which one.
        #[command(subcommand)]
        verb: ReleaseVerb,
    },
}

/// The `pkg` verbs.
#[derive(Subcommand)]
enum PkgVerb {
    /// Lay the macOS package's payload and scripts down, ready for `pkgbuild`.
    #[command(name = "stage-macos")]
    Stage(macpkg::StageArgs),
    /// Refuse a macOS package that is not exactly the js-agent package (a Mac only).
    #[command(name = "check-macos")]
    Check(macpkg::CheckArgs),
    /// Build the macOS package of the stamped checkout here, on a Mac: the program, stage,
    /// `pkgbuild`, `productbuild`, the read-back and the sums.
    #[command(name = "build-macos")]
    Build(macpkg::build::BuildArgs),
}

/// The `release` verbs.
#[derive(Subcommand)]
enum ReleaseVerb {
    /// Whether a commit of main is released, and as which version.
    Plan(release::plan::PlanArgs),
    /// Set the release version in this checkout (not committed).
    Stamp(release::stamp::StampArgs),
    /// The version after a package's: its patch plus one.
    NextVersion(release::next_version::NextVersionArgs),
    /// Lay down the files of one release archive.
    Stage(release::stage::StageArgs),
    /// Stage and archive each binary of a release leg as a reproducible `.tar.gz`.
    Pack(release::pack::PackArgs),
    /// Build, stage, check and package the darwin leg of a release.
    MacosLeg(release::macos_leg::LegArgs),
    /// Refuse a macOS program that is not signed as the release signs it (a Mac only).
    CheckCodeSignature(release::code_signature::CheckArgs),
    /// Build the Debian package of js-agent for one Linux platform.
    Deb(release::deb::DebArgs),
    /// Build the OCI image tar of js-lease-server for one Linux target.
    Image(release::server_image::ImageArgs),
    /// What the hostkeeper set of js-agent is given for a release, or why it sets nothing.
    Desired(release::desired::DesiredArgs),
    /// The release's address of its linux-amd64 js-agent package and of its js-lease-server
    /// tarball, each with its SHA-256 and its size: the package and the server the black-box tests
    /// are run on.
    BlackboxPackage(release::blackbox_package::PackageArgs),
    /// The manifest digest of the release's linux-x86_64 image of js-lease-server, and the
    /// release's addresses of it and its bundle.
    ImageDigest(release::image_digest::DigestArgs),
    /// Add files to a published release: upload the ones it lacks, compare or keep the others.
    Promote(release::promote::PromoteArgs),
    /// Wait for this run's turn to publish and deploy, or skip it when a newer one has it.
    Turn(release::turn::TurnArgs),
    /// Pack, push or check the smoke bundle (`packaging/js-smoke-bundle/`).
    SmokeBundle {
        /// Which step.
        #[command(subcommand)]
        verb: release::smoke_bundle::Verb,
    },
}

/// Runs the verb `cli` names: the line to print when it passed.
fn run(cli: Cli) -> Result<String, Error> {
    match cli.verb {
        Verb::Fetch {
            url,
            sha256,
            out,
            extract,
            member,
            tree,
            cache,
        } => {
            let unpack = fetch::Unpack::new(extract, member, tree).map_err(Error::Usage)?;
            let roots = fetch::host_roots();
            match (cache, url.as_slice()) {
                (Some(cache), urls) => Ok(fetch::fetch_cached(
                    &fetch::Cached {
                        urls,
                        sha256: &sha256,
                        unpack: &unpack,
                        out: &out,
                        cache: &cache,
                    },
                    &fetch::https(&roots, fetch::ATTEMPT_TIMEOUT),
                    &std::thread::sleep,
                )?),
                (None, [url]) => Ok(fetch::fetch(url, &sha256, &unpack, &out, &roots)?),
                (None, _) => Err(Error::Usage(
                    "--url is given once without --cache: only a cached fetch tries several URLs"
                        .to_owned(),
                )),
            }
        }
        Verb::FarmWorkers { buck2 } => Ok(farm::workers(&buck2)?),
        Verb::FarmTable {
            buck2,
            buildrules,
            patch,
            summary,
            repo,
            run_id,
        } => {
            let handoff = farm::Handoff {
                patch,
                summary,
                repo,
                run_id,
            };
            Ok(farm::table::ensure_fresh(
                &buildrules,
                &buck2,
                &handoff,
                &mut std::io::stderr(),
            )?)
        }
        Verb::MacFarm(args) => Ok(mac_farm::run(&args)?.join("\n")),
        Verb::Debs { pins, dir } => {
            let roots = fetch::host_roots();
            Ok(debs::run(
                &pins,
                debs::Arch::host()?,
                &dir,
                &debs::https(&roots),
                &std::thread::sleep,
            )?)
        }
        Verb::Deploy(args) => Ok(deploy::run(&args)?),
        Verb::AgentHandoverCheck(args) => handover::run(&args).map_err(|e| match e {
            handover::Error::Usage(why) => Error::Usage(why),
            other => Error::Handover(other),
        }),
        Verb::Determinism { root } => Ok(determinism::run(&root)?),
        Verb::CrunTests {
            sudo,
            root,
            job_user,
        } => {
            // `cargo xtask` runs this program under cargo, which sets `CARGO`.
            let cargo = std::env::var_os("CARGO").unwrap_or_default();
            Ok(crun_tests::run(&crun_tests::CrunTests {
                cargo: &cargo,
                sudo: &crun_tests::SudoProgram(&sudo),
                root: &root,
                job_user: job_user.as_deref(),
            })?)
        }
        Verb::MacRootTests {
            work,
            sudo,
            root,
            only,
        } => {
            // `cargo xtask` runs this program under cargo, which sets `CARGO`.
            let cargo = std::env::var_os("CARGO").unwrap_or_default();
            let machine = mac_root::RealMachine {
                cargo: &cargo,
                root: &root,
                sudo: &sudo,
            };
            Ok(mac_root::run(&mac_root::MacRootTests {
                os: std::env::consts::OS,
                machine: &machine,
                root: &root,
                work: &work,
                owner_uid: rustix::process::getuid().as_raw(),
                only: &only,
            })?)
        }
        Verb::UnitResult {
            sudo,
            unit,
            count_file,
        } => Ok(crun_tests::check_unit(
            &crun_tests::SudoProgram(&sudo),
            &unit,
            &count_file,
        )?),
        Verb::CountRun {
            count_file,
            command,
        } => count_run::run(&count_file, &command),
        Verb::CoverageShard(args) => coverage_shard::run(&args).map_err(|e| match e {
            coverage_shard::Error::Usage(why) => Error::Usage(why),
            other => Error::CoverageShard(other),
        }),
        Verb::SiteDemo {
            root,
            out,
            bin_dir,
            port,
            job_port,
            ready_timeout,
            scratch,
        } => {
            let cargo = std::env::var_os("CARGO").unwrap_or_else(|| "cargo".into());
            let out = out.unwrap_or_else(|| root.join(site_demo::DEFAULT_OUT));
            let scratch = scratch.unwrap_or_else(|| root.join("target"));
            Ok(site_demo::run(&site_demo::SiteDemo {
                cargo: &cargo,
                root: &root,
                bin_dir: bin_dir.as_deref(),
                out: &out,
                scratch: &scratch,
                port,
                job_port,
                ready_timeout: std::time::Duration::from_secs(ready_timeout),
            })?)
        }
        Verb::QueueRun(args) => Ok(queue_run::run(&args)?),
        Verb::PostgresForTests(args) => Ok(postgres_for_tests::run(&args)?),
        Verb::MacTestArtifact(args) => Ok(mac_test_artifact::run(&args)?),
        Verb::MergeProfiles(args) => Ok(merge_profiles::run(&args)?),
        Verb::GenJobSurface(args) => Ok(job_surface::run(&args)?),
        Verb::CheckReport(args) => Ok(report::run(&args)?),
        Verb::ImageRecipe(args) => Ok(image::run(&args)?),
        Verb::Channels { verb } => Ok(channels::run(verb)?.join("\n")),
        Verb::Pkg { verb } => Ok(match verb {
            PkgVerb::Stage(args) => macpkg::stage(&args)?,
            PkgVerb::Check(args) => macpkg::check(&args)?,
            PkgVerb::Build(args) => macpkg::build::run(&args)?,
        }),
        Verb::Release { verb } => Ok(match verb {
            ReleaseVerb::Plan(args) => release::plan::run(&args)?,
            ReleaseVerb::Stamp(args) => release::stamp::run(&args)?,
            ReleaseVerb::NextVersion(args) => release::next_version::run(&args)?,
            ReleaseVerb::Stage(args) => release::stage::run(&args)?,
            ReleaseVerb::Pack(args) => release::pack::run(&args)?,
            ReleaseVerb::MacosLeg(args) => release::macos_leg::run(&args)?,
            ReleaseVerb::CheckCodeSignature(args) => release::code_signature::run(&args)?,
            ReleaseVerb::Deb(args) => release::deb::run(&args)?,
            ReleaseVerb::Image(args) => release::server_image::run(&args)?,
            ReleaseVerb::Desired(args) => release::desired::run(&args).map_err(|e| match e {
                release::desired::Error::Usage(why) => Error::Usage(why),
                other => Error::Desired(other),
            })?,
            ReleaseVerb::BlackboxPackage(args) => {
                release::blackbox_package::run(&args).map_err(Error::BlackboxPackage)?
            }
            ReleaseVerb::ImageDigest(args) => release::image_digest::run(&args)?,
            ReleaseVerb::Promote(args) => release::promote::run(&args)?,
            ReleaseVerb::Turn(args) => release::turn::run(&args).map_err(|e| match e {
                release::turn::Error::Usage(why) => Error::Usage(why),
                other => Error::Turn(other),
            })?,
            ReleaseVerb::SmokeBundle { verb } => release::smoke_bundle::run(&verb)?,
        }),
    }
}

/// Prints `result` (the line on `out`, the reason on `err`) and picks the exit status.
pub fn report(result: Result<String, Error>, out: &mut dyn Write, err: &mut dyn Write) -> ExitCode {
    match result {
        Ok(line) => {
            let _ = writeln!(out, "{line}");
            ExitCode::SUCCESS
        }
        Err(Error::Child(code)) => ExitCode::from(code),
        Err(Error::Usage(why)) => {
            let _ = writeln!(err, "xtask: {why}");
            ExitCode::from(2)
        }
        Err(e) => {
            let _ = writeln!(err, "xtask: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The program: parses the arguments, runs the verb and prints its result.
pub fn main() -> ExitCode {
    let result = run(Cli::parse());
    report(result, &mut std::io::stdout(), &mut std::io::stderr())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The outcome of [`report`] as text: the exit status, stdout and stderr.
    fn reported(result: Result<String, Error>) -> (String, String, String) {
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let code = report(result, &mut out, &mut err);
        (
            format!("{code:?}"),
            String::from_utf8(out).expect("utf-8"),
            String::from_utf8(err).expect("utf-8"),
        )
    }

    /// Asserts that a passed verb prints its line on stdout and exits 0, and that a usage
    /// error exits 2 and any other failure exits 1, each with its reason on stderr only.
    #[test]
    fn report_maps_each_result_to_a_status_and_a_stream() {
        let (code, out, err) = reported(Ok("done".to_owned()));
        assert_eq!(code, format!("{:?}", ExitCode::SUCCESS));
        assert_eq!(out, "done\n");
        assert_eq!(err, "");

        let (code, out, err) = reported(Err(Error::Usage("bad flags".to_owned())));
        assert_eq!(code, format!("{:?}", ExitCode::from(2)));
        assert_eq!(out, "");
        assert_eq!(err, "xtask: bad flags\n");

        let failed = fetch::Error::NoMember(PathBuf::from("a/b"));
        let (code, out, err) = reported(Err(Error::Fetch(failed)));
        assert_eq!(code, format!("{:?}", ExitCode::FAILURE));
        assert_eq!(out, "");
        assert_eq!(err, "xtask: the archive has no \"a/b\"\n");
    }
}
