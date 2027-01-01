//! The registry fetch in a process of its own (`js_agent::image::fetch`): the verb that
//! pulls, run in this process against the in-process registry, and [`JobFetch`], the image
//! source that starts it, run against stand-in programs (a shell that does what a test
//! says) and against this package's own `js-agent`. What the fetch of a root daemon runs as
//! is `tests/pull_root`'s, which runs as root.

use std::cell::RefCell;
use std::ffi::OsString;
use std::os::fd::OwnedFd;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use js_agent::image::fetch::{FetchCommand, INDEX, VERB, run};
use js_agent::image::{CONFIG_LIMIT_BYTES, JobFetch, config_path};
use js_contain::oci::image::{FetchError, ImageSource, PinnedImage};
use js_contain::oci::{JobDrop, OciConfig};
use js_oci::{Allow, Client, Credentials, Digest};
use js_testkit::dir::TestDir;
use js_testkit::oci_registry::{Artifact, Fixture, REGISTRY};

use crate::config::{config_json, host_config_json};

/// A digest no registry is asked for: the stand-ins never fetch.
const DIGEST: &str = "sha256:1111111111111111111111111111111111111111111111111111111111111111";

fn pinned() -> PinnedImage {
    PinnedImage {
        reference: format!("registry.example/team/app@{DIGEST}"),
        digest: DIGEST.to_owned(),
    }
}

/// One test's directories: `record`, where a stand-in keeps what it saw, and `blobs`, the
/// directory a fetch writes in, made `0755` as the image store makes it.
struct Cell {
    record: TestDir,
    blobs: TestDir,
    configs: TestDir,
}

impl Cell {
    fn new(name: &str) -> Self {
        let blobs = TestDir::under(env!("CARGO_TARGET_TMPDIR"), &format!("{name}-blobs"));
        std::fs::set_permissions(blobs.path(), std::fs::Permissions::from_mode(0o755))
            .expect("mode");
        Self {
            record: TestDir::under(env!("CARGO_TARGET_TMPDIR"), &format!("{name}-record")),
            blobs,
            configs: TestDir::under(env!("CARGO_TARGET_TMPDIR"), &format!("{name}-configs")),
        }
    }

    fn record(&self, name: &str) -> PathBuf {
        self.record.path().join(name)
    }

    fn blobs(&self) -> &Path {
        self.blobs.path()
    }

    /// A shell that keeps its standard input as `request` and its arguments as `argv` in
    /// the record, finds the blobs directory in the request, then runs `body`.
    fn standin(&self, body: &str) -> FetchCommand {
        let script = format!(
            r#"cat > "$1/request"
printf '%s\n' "$@" > "$1/argv"
blobs=$(sed -n 's/.*"blobs":"\([^"]*\)".*/\1/p' "$1/request")
{body}"#
        );
        FetchCommand::new(
            PathBuf::from("/bin/sh"),
            ["-c", &script, "standin"]
                .into_iter()
                .map(OsString::from)
                .chain([self.record.path().as_os_str().to_owned()])
                .collect(),
        )
    }

    /// A source over `command` that keeps configs in this cell.
    fn source(&self, command: FetchCommand) -> JobFetch {
        JobFetch::new(vec![Allow::parse("registry.example/team").expect("entry")])
            .with_command(command)
            .keeping_configs(self.configs.path().to_owned())
    }
}

/// The body of a verb that wrote two layers and the config of [`DIGEST`].
fn pulled_body() -> String {
    let hex = DIGEST.trim_start_matches("sha256:");
    format!(
        r#"printf 'zero' > "$blobs/0.tar"
printf 'one' > "$blobs/1.tar.gz"
printf '{{"config":{{}}}}' > "$blobs/{hex}.json"
printf '0.tar\n1.tar.gz\n'"#
    )
}

fn failed_text(result: Result<Vec<String>, FetchError>) -> String {
    match result.expect_err("refused") {
        FetchError::Failed(why) => why,
        FetchError::Index => panic!("named an index"),
    }
}

/// The names the verb printed come back, the layers are where it wrote them, and the config
/// it kept in the blobs directory is now the agent's kept config, readable by all. Catches
/// a source that reads the names from anywhere but the verb, and a config left behind.
#[tokio::test]
async fn a_fetch_returns_the_layers_the_verb_wrote_and_keeps_its_config() {
    let cell = Cell::new("fetch-pulled");
    let source = cell.source(cell.standin(&pulled_body()));
    let names = source
        .fetch(&pinned(), cell.blobs())
        .await
        .expect("fetched");
    assert_eq!(names, ["0.tar", "1.tar.gz"]);
    assert_eq!(
        std::fs::read(cell.blobs().join("0.tar")).expect("layer"),
        b"zero"
    );
    assert_eq!(
        std::fs::read(cell.blobs().join("1.tar.gz")).expect("layer"),
        b"one"
    );
    let kept = config_path(cell.configs.path(), DIGEST);
    assert_eq!(std::fs::read(&kept).expect("kept"), br#"{"config":{}}"#);
    let mode = std::fs::metadata(&kept).expect("kept").mode();
    assert_eq!(mode & 0o777, 0o644);
    assert!(source.job_user().is_none());
}

/// A source that keeps no configs reads none: the verb's config is left where it is.
#[tokio::test]
async fn a_source_that_keeps_no_configs_reads_none() {
    let cell = Cell::new("fetch-no-configs");
    let source = JobFetch::new(vec![]).with_command(cell.standin(&pulled_body()));
    let names = source
        .fetch(&pinned(), cell.blobs())
        .await
        .expect("fetched");
    assert_eq!(names, ["0.tar", "1.tar.gz"]);
    assert_eq!(
        std::fs::read_dir(cell.configs.path())
            .expect("configs")
            .count(),
        0
    );
}

/// The request is on the verb's standard input, whole (the image, its digest, the blobs
/// directory and the allow-list with its flags and credentials), and the command line holds
/// only what the command names. Catches credentials put on a command line, which every user
/// of the host can read, and an allow-list that loses an entry's flags on the way.
#[tokio::test]
async fn the_request_goes_on_standard_input_and_never_on_the_command_line() {
    let cell = Cell::new("fetch-request");
    // Made when the test runs: a password is never a literal here.
    let password = format!("run-{}", std::process::id());
    let credentials = Credentials::new("puller", &password).expect("credentials");
    let allow = vec![
        Allow::parse("registry.example/team")
            .expect("entry")
            .with_credentials(credentials),
        Allow::parse("127.0.0.1:5000/local")
            .expect("entry")
            .loopback()
            .plain_http_loopback(),
    ];
    let source = JobFetch::new(allow.clone()).with_command(cell.standin("printf ''"));
    let names = source
        .fetch(&pinned(), cell.blobs())
        .await
        .expect("an image of no layers");
    assert!(names.is_empty());

    let argv = std::fs::read_to_string(cell.record("argv")).expect("argv");
    assert_eq!(argv, format!("{}\n", cell.record.path().display()));
    let request: serde_json::Value =
        serde_json::from_slice(&std::fs::read(cell.record("request")).expect("request"))
            .expect("json");
    assert_eq!(request["reference"], pinned().reference);
    assert_eq!(request["digest"], DIGEST);
    assert_eq!(request["blobs"], cell.blobs().display().to_string());
    let sent: Vec<Allow> = serde_json::from_value(request["allow"].clone()).expect("allow");
    assert_eq!(sent, allow);
}

/// The verb's index status is the store's index, not a failure.
#[tokio::test]
async fn an_index_is_told_apart_from_a_failure() {
    let cell = Cell::new("fetch-index");
    let source = cell.source(cell.standin(&format!("exit {INDEX}")));
    let refused = source.fetch(&pinned(), cell.blobs()).await;
    assert_eq!(refused.expect_err("an index"), FetchError::Index);
}

/// A verb that failed is a failure in its own words, its prefix dropped; one killed by a
/// signal says so; one that said nothing says how it ended. Catches a failure reported as
/// a pull, and a reason lost.
#[tokio::test]
async fn a_failed_verb_is_a_failure_in_its_own_words() {
    for (body, want) in [
        (
            format!("echo 'js-agent {VERB}: the registry said no' >&2; exit 1"),
            "the fetch as the job user exit status: 1: the registry said no",
        ),
        (
            "echo 'not the prefix' >&2; exit 2".to_owned(),
            "the fetch as the job user exit status: 2: not the prefix",
        ),
        (
            "kill -9 $$".to_owned(),
            "the fetch as the job user signal: 9 (SIGKILL): ",
        ),
    ] {
        let cell = Cell::new("fetch-failed");
        let refused = cell
            .source(cell.standin(&body))
            .fetch(&pinned(), cell.blobs())
            .await;
        assert_eq!(failed_text(refused), want, "{body}");
    }
}

/// The names must be `<n>.tar` or `<n>.tar.gz` from 0 in order, in UTF-8: anything else is
/// refused before a file is opened. Catches a name that leaves the blobs directory, layers
/// out of order, and a blank line taken for a layer.
#[tokio::test]
async fn names_out_of_order_or_outside_the_directory_are_refused() {
    for (printed, want) in [
        (r"1.tar\n", r#"the fetch printed "1.tar" as layer 0"#),
        (r"0.tar\n0.tar\n", r#"the fetch printed "0.tar" as layer 1"#),
        (r"../0.tar\n", r#"the fetch printed "../0.tar" as layer 0"#),
        (r"0.tar\n\n", r#"the fetch printed "" as layer 1"#),
        (r"0.zip\n", r#"the fetch printed "0.zip" as layer 0"#),
        (
            r"\377\n",
            "the fetch printed layer names that are not UTF-8",
        ),
    ] {
        let cell = Cell::new("fetch-names");
        let body = format!(r#"printf 'x' > "$blobs/0.tar"; printf '{printed}'"#);
        let refused = cell
            .source(cell.standin(&body))
            .fetch(&pinned(), cell.blobs())
            .await;
        assert_eq!(failed_text(refused), want, "{printed}");
    }
}

/// A layer that is a link, a directory or a FIFO is refused, and the FIFO does not block
/// the source; a link is not followed. Catches a root process that opens, gives back or
/// reads what the job user pointed a layer name at.
#[tokio::test]
async fn a_layer_that_is_not_a_regular_file_is_refused() {
    let cell = Cell::new("fetch-links");
    let target = cell.record("target");
    std::fs::write(&target, b"the daemon's").expect("target");
    let layer = cell.blobs().join("0.tar");
    let link = format!(r#"ln -s '{}' "$blobs/0.tar"; echo 0.tar"#, target.display());
    let refused = cell
        .source(cell.standin(&link))
        .fetch(&pinned(), cell.blobs())
        .await;
    let why = failed_text(refused);
    assert!(why.starts_with(&format!("{}: ", layer.display())), "{why}");
    assert_ne!(why, format!("{}: not a regular file", layer.display()));

    for body in [
        r#"mkdir "$blobs/0.tar"; echo 0.tar"#,
        r#"mkfifo "$blobs/0.tar"; echo 0.tar"#,
    ] {
        let cell = Cell::new("fetch-not-regular");
        let refused = cell
            .source(cell.standin(body))
            .fetch(&pinned(), cell.blobs())
            .await;
        let layer = cell.blobs().join("0.tar");
        assert_eq!(
            failed_text(refused),
            format!("{}: not a regular file", layer.display()),
            "{body}"
        );
    }
}

/// A layer with a second name is refused: the job user could keep writing to it through
/// the other name, or have named a file that is not its own.
#[tokio::test]
async fn a_layer_with_a_second_name_is_refused() {
    let cell = Cell::new("fetch-hard-link");
    let body = r#"printf 'x' > "$blobs/0.tar"; ln "$blobs/0.tar" "$blobs/other"; echo 0.tar"#;
    let refused = cell
        .source(cell.standin(body))
        .fetch(&pinned(), cell.blobs())
        .await;
    let layer = cell.blobs().join("0.tar");
    assert_eq!(
        failed_text(refused),
        format!("{}: has 2 names, not one", layer.display())
    );
}

/// Whatever modes the verb gave the blobs directory and the layers, they come back as the
/// image store made them: the directory `0755` and each layer `0644`, so no other user
/// (the job user, once the directory is the daemon's again) may write in or to them.
#[tokio::test]
async fn the_modes_the_verb_chose_are_taken_back() {
    let cell = Cell::new("fetch-modes");
    let body = format!(
        r#"{}
chmod 666 "$blobs/0.tar" "$blobs/1.tar.gz"; chmod 777 "$blobs""#,
        pulled_body()
    );
    let source = cell
        .source(cell.standin(&body))
        .as_job_user(None, (7001, 7002), (0, 0))
        .with_chown(recording);
    source
        .fetch(&pinned(), cell.blobs())
        .await
        .expect("fetched");
    let mode = |path: &Path| std::fs::metadata(path).expect("mode").mode() & 0o777;
    assert_eq!(mode(cell.blobs()), 0o755);
    assert_eq!(mode(&cell.blobs().join("0.tar")), 0o644);
    assert_eq!(mode(&cell.blobs().join("1.tar.gz")), 0o644);
}

/// The kept config must be there, a regular file, and no longer than the config limit.
#[tokio::test]
async fn a_config_that_is_missing_or_too_long_is_refused() {
    let hex = DIGEST.trim_start_matches("sha256:");
    let cell = Cell::new("fetch-no-config");
    let refused = cell
        .source(cell.standin("true"))
        .fetch(&pinned(), cell.blobs())
        .await;
    let config = config_path(cell.blobs(), DIGEST);
    let why = failed_text(refused);
    assert!(why.starts_with(&format!("{}: ", config.display())), "{why}");

    let cell = Cell::new("fetch-long-config");
    let body = format!(
        r#"head -c {} /dev/zero > "$blobs/{hex}.json""#,
        CONFIG_LIMIT_BYTES + 1
    );
    let refused = cell
        .source(cell.standin(&body))
        .fetch(&pinned(), cell.blobs())
        .await;
    let config = config_path(cell.blobs(), DIGEST);
    assert_eq!(
        failed_text(refused),
        format!(
            "{}: longer than {CONFIG_LIMIT_BYTES} bytes",
            config.display()
        )
    );
}

/// A program that cannot be started is a failure that names it.
#[tokio::test]
async fn a_program_that_cannot_start_is_a_failure() {
    let cell = Cell::new("fetch-no-program");
    let missing = cell.record("no-such-program");
    let source = cell.source(FetchCommand::new(missing.clone(), vec![]));
    let refused = source.fetch(&pinned(), cell.blobs()).await;
    assert_eq!(
        failed_text(refused),
        format!(
            "starting {}: No such file or directory (os error 2)",
            missing.display()
        )
    );
}

/// A verb that prints more than the source keeps is read to its end (it never blocks on a
/// full pipe), and only the start of its reason is kept.
#[tokio::test]
async fn output_past_the_limits_is_read_and_dropped() {
    let cell = Cell::new("fetch-loud");
    let body = "head -c 1048576 /dev/zero; head -c 1048576 /dev/zero | tr '\\0' 'e' >&2; exit 1";
    let refused = cell
        .source(cell.standin(body))
        .fetch(&pinned(), cell.blobs())
        .await;
    let why = failed_text(refused);
    let prefix = "the fetch as the job user exit status: 1: ";
    assert_eq!(why, format!("{prefix}{}", "e".repeat(4096)));
}

thread_local! {
    /// What [`recording`] was asked: the inode given, and to whom.
    static GIVEN: RefCell<Vec<(u64, u32, u32)>> = const { RefCell::new(Vec::new()) };
}

/// A chown that records and gives nothing.
fn recording(fd: &OwnedFd, uid: u32, gid: u32) -> std::io::Result<()> {
    let ino = rustix::fs::fstat(fd)?.st_ino;
    GIVEN.with(|given| given.borrow_mut().push((ino, uid, gid)));
    Ok(())
}

fn ino(path: &Path) -> u64 {
    std::fs::symlink_metadata(path).expect("stat").ino()
}

/// For a root daemon the blobs directory is the job user's while the verb runs and the
/// daemon's again before anything in it is read; then each layer and the config are given
/// to the daemon. Catches a hand-over left undone (the job user could still change the
/// layers the root process goes on to use) and a file read before the directory is back.
#[tokio::test]
async fn a_root_daemon_gives_the_blobs_to_the_job_user_and_takes_them_back() {
    GIVEN.with(|given| given.borrow_mut().clear());
    let cell = Cell::new("fetch-hand-over");
    let source = cell
        .source(cell.standin(&pulled_body()))
        .as_job_user(None, (7001, 7002), (0, 0))
        .with_chown(recording);
    assert_eq!(source.job_user(), Some((7001, 7002)));
    source
        .fetch(&pinned(), cell.blobs())
        .await
        .expect("fetched");
    let blobs = ino(cell.blobs());
    let given = GIVEN.with(|given| given.borrow().clone());
    assert_eq!(
        given,
        [
            (blobs, 7001, 7002),
            (blobs, 0, 0),
            (ino(&cell.blobs().join("0.tar")), 0, 0),
            (ino(&cell.blobs().join("1.tar.gz")), 0, 0),
            (ino(&config_path(cell.blobs(), DIGEST)), 0, 0),
        ]
    );
}

/// A chown that refuses whatever it is asked.
fn refusing(_: &OwnedFd, _: u32, _: u32) -> std::io::Result<()> {
    Err(std::io::Error::from_raw_os_error(1))
}

/// A chown that refuses to give anything back to the daemon (uid 0).
fn refusing_root(fd: &OwnedFd, uid: u32, gid: u32) -> std::io::Result<()> {
    if uid == 0 {
        return Err(std::io::Error::from_raw_os_error(1));
    }
    recording(fd, uid, gid)
}

/// A chown that refuses to give a regular file.
fn refusing_files(fd: &OwnedFd, uid: u32, gid: u32) -> std::io::Result<()> {
    let regular = rustix::fs::fstat(fd)?.st_mode & 0o170_000 == 0o100_000;
    if regular {
        return Err(std::io::Error::from_raw_os_error(1));
    }
    recording(fd, uid, gid)
}

/// A hand-over that fails fails the fetch: before the verb runs (it is not started), when
/// the directory cannot be taken back (nothing in it is used), and when a layer cannot.
#[tokio::test]
async fn a_hand_over_that_fails_fails_the_fetch() {
    let eperm = "Operation not permitted (os error 1)";
    let cell = Cell::new("fetch-give-fails");
    let refused = cell
        .source(cell.standin(&pulled_body()))
        .as_job_user(None, (7001, 7002), (0, 0))
        .with_chown(refusing)
        .fetch(&pinned(), cell.blobs())
        .await;
    let blobs = cell.blobs().display();
    assert_eq!(
        failed_text(refused),
        format!("giving {blobs} to 7001:7002: {eperm}")
    );
    assert!(!cell.record("request").exists(), "the verb ran");

    let cell = Cell::new("fetch-back-fails");
    let refused = cell
        .source(cell.standin(&pulled_body()))
        .as_job_user(None, (7001, 7002), (0, 0))
        .with_chown(refusing_root)
        .fetch(&pinned(), cell.blobs())
        .await;
    let blobs = cell.blobs().display();
    assert_eq!(
        failed_text(refused),
        format!("giving {blobs} to 0:0: {eperm}")
    );

    let cell = Cell::new("fetch-file-fails");
    let refused = cell
        .source(cell.standin(&pulled_body()))
        .as_job_user(None, (7001, 7002), (1, 1))
        .with_chown(refusing_files)
        .fetch(&pinned(), cell.blobs())
        .await;
    let layer = cell.blobs().join("0.tar");
    assert_eq!(
        failed_text(refused),
        format!("{}: {eperm}", layer.display())
    );
}

/// The drop is applied to the verb: a process that is not root cannot drop its groups, so
/// the start fails and the verb never runs. Catches a source that starts the verb without
/// the drop it holds.
#[tokio::test]
async fn the_verb_starts_with_the_drop() {
    let (uid, gid) = (
        rustix::process::getuid().as_raw(),
        rustix::process::getgid().as_raw(),
    );
    assert_ne!(
        uid, 0,
        "this test needs a user that may not drop its groups"
    );
    let drop = JobDrop::new(Some((uid, gid)), None, 0).expect("a drop");
    let cell = Cell::new("fetch-drop");
    let refused = cell
        .source(cell.standin(&pulled_body()))
        .as_job_user(Some(drop), (uid, gid), (uid, gid))
        .fetch(&pinned(), cell.blobs())
        .await;
    assert_eq!(
        failed_text(refused),
        "starting /bin/sh: Operation not permitted (os error 1)"
    );
    assert!(!cell.record("request").exists(), "the verb ran");
}

/// A daemon fetches as the job user only when it is root and has one; a source given a
/// chown and no job user still has none.
#[test]
fn the_daemons_fetch_runs_as_the_job_user_only_for_a_root_daemon() {
    let config = OciConfig {
        job_user: Some((7001, 7002)),
        ..OciConfig::default()
    };
    let root = JobFetch::for_daemon(vec![], &config, (0, 0));
    assert_eq!(root.job_user(), Some((7001, 7002)));
    let user = JobFetch::for_daemon(vec![], &config, (1000, 1000));
    assert_eq!(user.job_user(), None);
    let none = JobFetch::for_daemon(vec![], &OciConfig::default(), (0, 0));
    assert_eq!(none.job_user(), None);
    assert_eq!(JobFetch::new(vec![]).with_chown(recording).job_user(), None);
    assert_eq!(
        FetchCommand::this_program(),
        FetchCommand::new(PathBuf::from("/proc/self/exe"), vec![VERB.into()])
    );
}

/// This package's `js-agent` answers the verb on its standard input: an image the
/// allow-list does not admit fails in the verb, which asks no registry, and its reason
/// comes back.
#[tokio::test]
async fn the_verb_of_js_agent_answers_on_its_standard_input() {
    let cell = Cell::new("fetch-js-agent");
    let command = FetchCommand::new(
        PathBuf::from(env!("CARGO_BIN_EXE_js-agent")),
        vec![VERB.into()],
    );
    let source = JobFetch::new(vec![Allow::parse("registry.example/other").expect("entry")])
        .with_command(command);
    assert_eq!(
        failed_text(source.fetch(&pinned(), cell.blobs()).await),
        "the fetch as the job user exit status: 1: registry.example:443/team/app is not \
         on the registry allow-list"
    );
}

/// The verb in this process, with `client` making the fixture's client.
struct Verb {
    code: ExitCode,
    out: String,
    err: String,
}

fn verb(fx: &Fixture, input: &mut dyn std::io::Read) -> Verb {
    let client = |allow: Vec<Allow>| -> Client {
        fx.client_with(allow.into_iter().map(|e| e.private().loopback()).collect())
    };
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let code = tokio::task::block_in_place(|| run(input, &mut out, &mut err, &client));
    Verb {
        code,
        out: String::from_utf8(out).expect("utf-8"),
        err: String::from_utf8(err).expect("utf-8"),
    }
}

fn request(fx: &Fixture, digest: &str, blobs: &Path) -> Vec<u8> {
    let allow = Allow::parse(&format!("{}/team", fx.at(REGISTRY))).expect("entry");
    serde_json::to_vec(&serde_json::json!({
        "reference": format!("{}/team/app@{digest}", fx.at(REGISTRY)),
        "digest": digest,
        "blobs": blobs,
        "allow": [allow],
    }))
    .expect("json")
}

/// The verb pulls the image into the blobs directory, keeps its config there, and prints
/// one layer name a line.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_verb_pulls_into_the_blobs_directory_and_prints_the_layer_names() {
    let fx = Fixture::start().await;
    let layers = vec![b"layer zero ".repeat(30), b"layer one ".repeat(30)];
    let config = host_config_json("{}", layers.len());
    let artifact = Artifact::image(layers.clone(), &config);
    fx.publish(&artifact);
    let blobs = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "verb-pull");
    let digest = artifact.digest.to_string();
    let ran = verb(&fx, &mut &request(&fx, &digest, blobs.path())[..]);
    assert_eq!(
        format!("{:?}", ran.code),
        format!("{:?}", ExitCode::SUCCESS),
        "{}",
        ran.err
    );
    assert_eq!(ran.out, "0.tar.gz\n1.tar.gz\n");
    assert_eq!(ran.err, "");
    assert_eq!(
        std::fs::read(blobs.join("0.tar.gz")).expect("layer"),
        layers[0]
    );
    assert_eq!(
        std::fs::read(blobs.join("1.tar.gz")).expect("layer"),
        layers[1]
    );
    assert_eq!(
        std::fs::read(config_path(blobs.path(), &digest)).expect("config"),
        config.as_bytes()
    );
}

/// A digest that names an index ends the verb with [`INDEX`]; a layer that is not what
/// the manifest names ends it with 1, its reason on standard error.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_verb_says_an_index_and_a_failed_pull_with_their_own_status() {
    let fx = Fixture::start().await;
    let index = br#"{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}"#;
    let digest = Digest::of(index);
    fx.publish_manifest_as(&digest, index);
    let blobs = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "verb-index");
    let ran = verb(
        &fx,
        &mut &request(&fx, &digest.to_string(), blobs.path())[..],
    );
    assert_eq!(
        format!("{:?}", ran.code),
        format!("{:?}", ExitCode::from(INDEX))
    );
    assert_eq!(ran.out, "");
    assert_eq!(
        ran.err,
        format!(
            "js-agent {VERB}: {}/team/app@{digest} names an image index\n",
            fx.at(REGISTRY)
        )
    );

    let layers = vec![b"the layer ".repeat(30)];
    let artifact = Artifact::image(layers.clone(), &config_json("{}", 1));
    fx.publish(&artifact);
    fx.publish_blob_as(&Digest::of(&layers[0]), b"not the layer");
    let blobs = TestDir::under(env!("CARGO_TARGET_TMPDIR"), "verb-failed");
    let ran = verb(
        &fx,
        &mut &request(&fx, &artifact.digest.to_string(), blobs.path())[..],
    );
    assert_eq!(
        format!("{:?}", ran.code),
        format!("{:?}", ExitCode::from(1))
    );
    assert_eq!(ran.out, "");
    assert!(
        ran.err.starts_with(&format!("js-agent {VERB}: ")),
        "{}",
        ran.err
    );
    assert_eq!(std::fs::read_dir(blobs.path()).expect("blobs").count(), 0);
}

/// A reader that fails.
struct Broken;

impl std::io::Read for Broken {
    fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
        Err(std::io::Error::from_raw_os_error(5))
    }
}

/// A request the verb cannot read is a usage error (2) that quotes none of it: not JSON,
/// a field of the wrong type (holding credentials), longer than the limit, or unreadable.
/// Catches a reason that echoes credentials to standard error.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_request_the_verb_cannot_read_is_a_usage_error_that_quotes_none_of_it() {
    let fx = Fixture::start().await;
    let secret = r#"{"reference":"r","digest":"d","blobs":"/b","allow":"Basic c2VjcmV0"}"#;
    let long = vec![b' '; (1 << 20) + 1];
    let cases: [(&[u8], &str); 3] = [
        (
            b"not json",
            "the request is not one this program reads (line 1, column 2)",
        ),
        (
            secret.as_bytes(),
            "the request is not one this program reads (line 1, column 67)",
        ),
        (&long, "the request is longer than 1048576 bytes"),
    ];
    for (input, want) in cases {
        let ran = verb(&fx, &mut &input[..]);
        assert_eq!(
            format!("{:?}", ran.code),
            format!("{:?}", ExitCode::from(2))
        );
        assert_eq!(ran.err, format!("js-agent {VERB}: {want}\n"));
        assert_eq!(ran.out, "");
    }
    let ran = verb(&fx, &mut Broken);
    assert_eq!(
        format!("{:?}", ran.code),
        format!("{:?}", ExitCode::from(2))
    );
    assert_eq!(
        ran.err,
        format!("js-agent {VERB}: reading the request: Input/output error (os error 5)\n")
    );
}
