//! What the downloads suite judges by and builds from: the Buck2 target
//! `//crates/js-blackbox:job_downloads`, a buildrules `blackbox_test` that books a VM of the
//! farm's (`vm_image`), puts the released js-agent, buildrules and tierstore onto the guest's
//! root, and runs the driver tests/bin/job_downloads.rs there as the guest's root user. The driver
//! gives the agent, through this repository's job service, jobs of the class `target` that run
//! buildrules' `job-build` of a target with one download, behind the agent's nftables allow-list,
//! with tierstore's S3 front as their store. What the driver decides is here, so that its own
//! tests (tests/downloads.rs) run everywhere:
//!
//! - the shapes it fills in: the pool of its agent ([`POOL`]), the job runtime part of its agent's
//!   flags file ([`AGENT_JOB_FLAGS`]) and the store's configuration ([`STORE_CONFIG`]);
//! - the tree a job builds ([`tree`], of a [`Download`]), its command ([`command`]) and its body
//!   ([`job_body`]);
//! - the readers: of the key `job-build` names ([`key`]), of the store's address
//!   ([`store_listens`]) and listing ([`listing`]), and of the firewall's table ([`Firewall`]);
//! - the judges of a job's end ([`built`], [`refused`], [`mispinned`]), of what the store holds
//!   after it ([`landed`]), and of what it changed around it ([`changed`]).
//!
//! # The pass conditions
//!
//! The first two jobs run over an empty store; the last two after the agent was started again with
//! the store as the one endpoint its allow-list admits.
//!
//! | case | passes when |
//! |---|---|
//! | a host the allow-list refuses | the job ends exit 1 and its standard error is the one line naming the download, [`REFUSED`] and the URL; the store still lists nothing; the host, which serves the pinned bytes, took no connection; the firewall's `default-reject` count grew |
//! | a pin the bytes do not have | the job ends exit 1 and its standard error names `PinMismatch`, the URL, the SHA-256 the bytes have and the pinned one, and that nothing was stored; the store still lists nothing; the host took one connection |
//! | a download that is admitted and matches | the job ends exit 0, having run its two actions; the store holds the blob under its SHA-256 with the host's bytes, an action's record that names the blob, and the target's record under the job's key; the host took one connection |
//! | the same download again, every download host refused | a target with another key and the same pinned file ends exit 0 having run its other action alone; no host took a connection, and no refusing rule of the firewall counted a packet |
//! | a download not in the store, every download host refused | the job ends as the first case's does, on the host the third case downloaded from: the phase does refuse that host, and its count does grow when a job tries it |

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;

use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use crate::vm;

/// The pool of the suite's agent, its name the placeholder `{pool}`.
pub const POOL: &str = include_str!("../downloads/pool.toml");

/// The job runtime part of the suite's agent flags file, its placeholder `{registry}` (the
/// driver's registry, `127.0.0.1:<port>/<prefix>`).
pub const AGENT_JOB_FLAGS: &str = include_str!("../downloads/js-agent.flags");

/// The store's configuration, its placeholders `{address}`, `{bucket}`, `{access_key}`, `{hot}`
/// and `{cold}`.
pub const STORE_CONFIG: &str = include_str!("../downloads/tierstore.toml");

/// The bucket the store serves and the jobs name.
pub const BUCKET: &str = "farm";

/// The program each job runs, as the buildrules package installs it and the image holds it.
pub const JOB_BUILD: &str = "/usr/bin/buildrules";

/// The error `job-build` names for a connection the allow-list refused: the firewall answers with
/// an ICMP `admin-prohibited`, which the kernel gives the connecting program as `EHOSTUNREACH`, and
/// Zig's standard library names that so.
pub const REFUSED: &str = "NetworkUnreachable";

/// The key a run is given to be told the target's own: no target has it.
const NO_KEY: &str = "0000000000000000000000000000000000000000000000000000000000000000";

/// What every line of `job-build` begins with.
const SAYS: &str = "buildrules: job-build: ";

/// The output of a target built and written, before and after its result's hash.
const BUILT: (&str, &str) = ("built ", " shared written ran ");

/// A download as a target of the suite declares it, and a note the target writes beside it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Download {
    /// The file's URL.
    pub url: String,
    /// The SHA-256 the target pins, in hex.
    pub sha256: String,
    /// The size the target pins, in bytes.
    pub size: usize,
    /// The text of the target's second action, a written file: two targets that differ in it
    /// alone have two keys and one download.
    pub note: String,
}

impl Download {
    /// The download of `bytes` from `url`, pinned to what they are.
    #[must_use]
    pub fn of(url: &str, bytes: &[u8], note: &str) -> Download {
        Download {
            url: url.to_owned(),
            sha256: sha256(bytes),
            size: bytes.len(),
            note: note.to_owned(),
        }
    }
}

/// The SHA-256 of `bytes`, in hex.
#[must_use]
pub fn sha256(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

/// The files of the repository a job builds from, each a path and its text: a rule whose target
/// `//d:f` has the one download `download` and one written file, and the platforms it is built for
/// and on.
#[must_use]
pub fn tree(download: &Download) -> Vec<(&'static str, String)> {
    let Download {
        url,
        sha256,
        size,
        note,
    } = download;
    vec![
        (
            "RULES.toml",
            "execution_platforms = [\"exec\"]\n\
             globals = \"prelude/prelude.bzl\"\n\n\
             [cells]\n\
             root = \".\"\n\n\
             [platforms]\n\
             exec = \"root//cfg:exec\"\n\
             linux = \"root//cfg:linux\"\n"
                .to_owned(),
        ),
        (
            "cfg/RULES",
            "constraint_setting(name = \"os\")\n\
             constraint_value(name = \"linux_os\", constraint_setting = \":os\")\n\
             constraint_value(name = \"exec_os\", constraint_setting = \":os\")\n\
             platform(name = \"linux\", constraint_values = [\":linux_os\"])\n\
             platform(name = \"exec\", constraint_values = [\":exec_os\"])\n"
                .to_owned(),
        ),
        (
            "d/RULES",
            format!(
                "load(\"//d:defs.bzl\", \"dl\")\n\
                 dl(name = \"f\", url = \"{url}\", sha256 = \"{sha256}\", size = {size}, note = \"{note}\")\n"
            ),
        ),
        (
            "d/defs.bzl",
            "def _dl(ctx):\n\
             \x20   out = ctx.actions.download_file(\"file.bin\", ctx.attrs.url, sha256 = ctx.attrs.sha256, size_bytes = ctx.attrs.size)\n\
             \x20   ctx.actions.write(\"note.txt\", ctx.attrs.note)\n\
             \x20   return [DefaultInfo(default_output = out)]\n\n\
             dl = rule(impl = _dl, attrs = {\"url\": attrs.string(), \"sha256\": attrs.string(), \"size\": attrs.int(), \"note\": attrs.string()})\n"
                .to_owned(),
        ),
        (
            "prelude/prelude.bzl",
            "def _impl(ctx):\n\
             \x20   return [DefaultInfo()]\n\n\
             constraint_setting = rule(impl = _impl, is_configuration_rule = True, attrs = {})\n\
             constraint_value = rule(impl = _impl, is_configuration_rule = True, attrs = {\"constraint_setting\": attrs.dep(providers = [ConstraintSettingInfo])})\n\
             platform = rule(impl = _impl, is_configuration_rule = True, attrs = {\"constraint_values\": attrs.list(attrs.dep(providers = [ConfigurationInfo]), default = [])})\n"
                .to_owned(),
        ),
    ]
}

/// The store a `job-build` is given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Store<'a> {
    /// A directory (`--store`).
    Directory(&'a str),
    /// The bucket [`BUCKET`] of an S3 front (`--endpoint`), signed for with the key of a file.
    S3 {
        /// The front's address.
        at: SocketAddr,
        /// The file of the access key, where the program runs.
        credentials: &'a str,
    },
}

/// The command that builds the target of the tree at `tree` into `store`: [`JOB_BUILD`]'s
/// `job-build`, for a trusted principal, expecting the key `key`; with none, a key no target has,
/// so the program stops before it builds and names the target's own ([`key`] reads it).
#[must_use]
pub fn command(tree: &str, store: &Store<'_>, key: Option<&str>) -> Vec<String> {
    let mut out: Vec<String> = [JOB_BUILD, "job-build", "--tree", tree]
        .map(str::to_owned)
        .to_vec();
    match store {
        Store::Directory(dir) => out.extend(["--store", dir].map(str::to_owned)),
        Store::S3 { at, credentials } => {
            let endpoint = format!("http://{at}");
            let flags = ["--endpoint", &endpoint, "--bucket", BUCKET];
            out.extend(flags.map(str::to_owned));
            out.extend(["--credentials-file", credentials].map(str::to_owned));
        }
    }
    out.extend(
        [
            "--target",
            "//d:f",
            "--platform",
            "//cfg:linux",
            "--principal",
            "ci",
            "--class",
            "trusted",
            "--key",
            key.unwrap_or(NO_KEY),
        ]
        .map(str::to_owned),
    );
    out
}

/// The body of `POST /v1/jobs` for the job `job_id` that runs `command` in `image`: the VM
/// suite's ([`vm::job_body`]), at the network level `allow-list`.
#[must_use]
pub fn job_body(job_id: &str, image: &str, command: &[String]) -> Value {
    let script = format!("exec {}", command.join(" "));
    let mut body = vm::job_body(job_id, image, &script, None);
    body["spec"]["network"] = json!("NETWORK_LEVEL_ALLOW_LIST");
    body
}

/// A target as `job-build` names it, and its key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    /// Its label with its configuration, `root//d:f (root//cfg:linux#<hash>)`.
    pub label: String,
    /// Its key at its tree, in hex.
    pub key: String,
}

/// The target and its key, from the standard error of a [`command`] given no key.
///
/// # Errors
///
/// A line with the output, when it does not name a key.
pub fn key(stderr: &str) -> Result<Target, String> {
    stderr
        .strip_prefix(SAYS)
        .and_then(|rest| rest.split_once(": its key at this tree is "))
        .and_then(|(label, rest)| Some((label, rest.split_once(',')?.0)))
        .filter(|(_, key)| is_sha256(key))
        .map(|(label, key)| Target {
            label: label.to_owned(),
            key: key.to_owned(),
        })
        .ok_or_else(|| format!("job-build named no key: {stderr:?}"))
}

/// Whether `text` is a SHA-256 in lowercase hex.
fn is_sha256(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// How a job's command ended, from its result.
struct Ended {
    code: Option<i64>,
    stdout: String,
    stderr: String,
}

/// The end of a job whose command ran to its exit.
fn ended(result: &Value) -> Result<Ended, String> {
    if result.get("reason").and_then(Value::as_str) != Some("RESULT_REASON_EXIT") {
        return Err(format!("the command did not run to its exit: {result}"));
    }
    Ok(Ended {
        code: result.get("exitCode").and_then(Value::as_i64),
        stdout: vm::tail(result, "stdoutTail")?,
        stderr: vm::tail(result, "stderrTail")?,
    })
}

/// Whether the job of `result` built its target and wrote the result to the store, having run
/// `ran` of its actions (the others' records were found there).
///
/// # Errors
///
/// A line with how the job ended, when it ended any other way.
pub fn built(result: &Value, ran: u32) -> Result<(), String> {
    let Ended {
        code,
        stdout,
        stderr,
    } = ended(result)?;
    let said = stdout
        .strip_prefix(BUILT.0)
        .and_then(|rest| rest.split_once(BUILT.1))
        .is_some_and(|(hash, count)| is_sha256(hash) && count == format!("{ran}\n"));
    if code == Some(0) && said {
        return Ok(());
    }
    Err(format!(
        "not a target built with {ran} actions run: exit {code:?}, standard output {stdout:?}, standard error {stderr:?}"
    ))
}

/// Whether the job of `result`, of `target`, failed because the network refused its download from
/// `url`, and said so.
///
/// # Errors
///
/// A line with how the job ended, when it ended any other way.
pub fn refused(result: &Value, target: &Target, url: &str) -> Result<(), String> {
    failed(result, &download_failed(target, REFUSED, url))
}

/// Whether the job of `result`, of `target`, failed because the bytes at `download`'s URL are not
/// the pinned ones (their SHA-256 is `got`), and said so.
///
/// # Errors
///
/// A line with how the job ended, when it ended any other way.
pub fn mispinned(
    result: &Value,
    target: &Target,
    download: &Download,
    got: &str,
) -> Result<(), String> {
    let Download { url, sha256, .. } = download;
    let said = download_failed(target, "PinMismatch", url);
    failed(
        result,
        &format!(
            "{said}{SAYS}the bytes at {url} have sha256 {got}; the pin says {sha256}. Nothing was stored\n"
        ),
    )
}

/// The line that says the download of `target` from `url` failed with `error`.
fn download_failed(target: &Target, error: &str, url: &str) -> String {
    format!(
        "{SAYS}{}: action `download_file file.bin`: {error} `{url}`\n",
        target.label
    )
}

/// Whether the command of `result` exited 1 with nothing on its standard output and exactly
/// `stderr` on its standard error.
fn failed(result: &Value, stderr: &str) -> Result<(), String> {
    let end = ended(result)?;
    if end.code == Some(1) && end.stdout.is_empty() && end.stderr == stderr {
        return Ok(());
    }
    Err(format!(
        "exit {:?}, standard output {:?}, standard error {:?}; expected exit 1, nothing, {stderr:?}",
        end.code, end.stdout, end.stderr
    ))
}

/// The address the store's S3 front is at, from the line of its output that names it
/// (`tierstore <version> listen=<address> ...`); `None` before it wrote it.
#[must_use]
pub fn store_listens(output: &str) -> Option<SocketAddr> {
    output
        .lines()
        .filter(|line| line.starts_with("tierstore "))
        .flat_map(str::split_whitespace)
        .find_map(|word| word.strip_prefix("listen="))
        .and_then(|addr| addr.parse().ok())
}

/// The keys of the objects of a `ListObjectsV2` answer.
///
/// # Errors
///
/// A line with the answer, when it is no listing, is not the whole of one, or does not hold as
/// many keys as it says.
pub fn listing(answer: &str) -> Result<BTreeSet<String>, String> {
    let field = |name: &str| {
        let (_, rest) = answer.split_once(&format!("<{name}>"))?;
        rest.split_once(&format!("</{name}>"))
            .map(|(value, _)| value)
    };
    let keys: BTreeSet<String> = answer
        .split("<Key>")
        .skip(1)
        .filter_map(|rest| rest.split_once("</Key>"))
        .map(|(key, _)| key.to_owned())
        .collect();
    if field("IsTruncated") != Some("false") {
        return Err(format!("not a whole listing: {answer}"));
    }
    if field("KeyCount") != Some(keys.len().to_string().as_str()) {
        return Err(format!("not as many keys as the listing says: {answer}"));
    }
    Ok(keys)
}

/// Whether the store's `objects` (each under its key) hold what the job of `target` downloads:
/// `bytes` as the blob of their SHA-256, the record of an action that names that blob, and the
/// target's record under its key.
///
/// # Errors
///
/// A line naming the first that is missing, with the keys there are.
pub fn landed(
    objects: &BTreeMap<String, Vec<u8>>,
    target: &Target,
    bytes: &[u8],
) -> Result<(), String> {
    let digest = Sha256::digest(bytes);
    let keys: Vec<&String> = objects.keys().collect();
    let blob = format!("cas/l/{}", hex::encode(digest));
    match objects.get(&blob) {
        None => return Err(format!("no blob {blob}: the store holds {keys:?}")),
        Some(held) if held != bytes => {
            return Err(format!("the blob {blob} does not hold the host's bytes"));
        }
        Some(_) => {}
    }
    let names_it = |record: &Vec<u8>| record.windows(digest.len()).any(|part| part == &digest[..]);
    if !objects
        .iter()
        .any(|(key, record)| key.starts_with("ns/shared/ac/") && names_it(record))
    {
        return Err(format!(
            "no action's record names the blob {blob}: the store holds {keys:?}"
        ));
    }
    let record = format!("ns/shared/tr/{}", target.key);
    if !objects.contains_key(&record) {
        return Err(format!("no record {record}: the store holds {keys:?}"));
    }
    Ok(())
}

/// The agent's firewall as the kernel holds it, read from
/// `nft -j list table inet js_crun_egress`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Firewall {
    /// The endpoints a job of the class `target` is admitted to, `<address>:<port>`.
    pub admits: BTreeSet<String>,
    /// The packets each rule that refuses (rejects or drops) has counted, by its comment.
    pub refusals: BTreeMap<String, u64>,
}

impl Firewall {
    /// Reads the table.
    ///
    /// # Errors
    ///
    /// A line, when `json` is not what `nft -j` prints.
    pub fn read(json: &str) -> Result<Firewall, String> {
        let table: Value =
            serde_json::from_str(json).map_err(|e| format!("not nft's JSON: {e}: {json}"))?;
        let items = table
            .get("nftables")
            .and_then(Value::as_array)
            .ok_or_else(|| format!("nft's answer lists nothing: {json}"))?;
        let mut firewall = Firewall::default();
        for rule in items.iter().filter_map(|item| item.get("rule")) {
            firewall.take(rule);
        }
        Ok(firewall)
    }

    /// Takes in one rule: a target endpoint's acceptance, or a refusal. Any other is passed over.
    fn take(&mut self, rule: &Value) {
        let comment = rule["comment"].as_str().unwrap_or_default();
        let expr = rule["expr"].as_array().map_or(&[][..], Vec::as_slice);
        if comment.starts_with("target-allow-") {
            let of = |field: &str| {
                expr.iter()
                    .map(|part| &part["match"])
                    .find(|part| part["left"]["payload"]["field"] == field)
                    .map(|part| part["right"].clone())
            };
            if let (Some(Value::String(to)), Some(port)) = (of("daddr"), of("dport")) {
                self.admits.insert(format!("{to}:{port}"));
            }
        }
        let refuses = |part: &Value| part.get("reject").is_some() || part.get("drop").is_some();
        if expr.iter().any(refuses) {
            let packets = expr
                .iter()
                .filter_map(|part| part["counter"]["packets"].as_u64())
                .sum();
            self.refusals.insert(comment.to_owned(), packets);
        }
    }

    /// The packets the rule that refuses what no other rule admits has counted.
    #[must_use]
    pub fn rejected(&self) -> u64 {
        self.refusals.get("default-reject").copied().unwrap_or(0)
    }
}

/// What the driver sees around a job: read before its submit and after its end.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Observed {
    /// The keys the store lists.
    pub stored: BTreeSet<String>,
    /// The connections each download host has taken, by its name.
    pub taken: BTreeMap<String, u64>,
    /// The agent's firewall.
    pub firewall: Firewall,
}

/// What a job must have changed of what the driver sees ([`changed`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Change<'a> {
    /// Whether the store lists more than it did; if not, it lists the same.
    pub stores: bool,
    /// The one host that took one connection; every other took none.
    pub connects: Option<&'a str>,
    /// Whether the firewall refused a connection to an endpoint it does not admit; if not, no
    /// refusing rule counted a packet.
    pub refuses: bool,
}

/// Whether a job changed what is `expected` and nothing else.
///
/// # Errors
///
/// A line naming each difference.
pub fn changed(before: &Observed, after: &Observed, expected: &Change<'_>) -> Result<(), String> {
    let mut wrong = Vec::new();
    let stored = match expected.stores {
        true => after.stored.is_superset(&before.stored) && after.stored != before.stored,
        false => after.stored == before.stored,
    };
    if !stored {
        wrong.push(format!(
            "the store lists {:?} after {:?}, and the job was to store {}",
            after.stored,
            before.stored,
            if expected.stores { "more" } else { "nothing" }
        ));
    }
    let mut taken = before.taken.clone();
    if let Some(host) = expected.connects {
        *taken.entry(host.to_owned()).or_default() += 1;
    }
    if after.taken != taken {
        wrong.push(format!(
            "the hosts have taken {:?} connections, not {taken:?}",
            after.taken
        ));
    }
    let (was, is) = (&before.firewall, &after.firewall);
    let refusals = match expected.refuses {
        true => is.rejected() > was.rejected(),
        false => is.refusals == was.refusals,
    };
    if !refusals {
        wrong.push(format!(
            "the firewall's refusals are {:?} after {:?}, and it was to refuse {}",
            is.refusals,
            was.refusals,
            if expected.refuses {
                "the download"
            } else {
                "nothing"
            }
        ));
    }
    if wrong.is_empty() {
        return Ok(());
    }
    Err(wrong.join("; "))
}
