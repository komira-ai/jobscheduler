//! The cases of the downloads suite, in order, each a line `PASS <name>` or `FAIL <name>: <why>`;
//! the run fails when one does. The pass conditions are the header of `js_blackbox::downloads`.
//!
//! The cases share one store and run in one order: the two whose job stores nothing run over an
//! empty store, then the download that lands, then, with the agent started again on an allow-list
//! of the store alone, the target that finds that download's record and the one that does not.

use std::collections::BTreeMap;
use std::fs;
use std::net::SocketAddr;
use std::path::Path;
use std::process::{Command, ExitCode};

use js_blackbox::downloads::{
    AGENT_JOB_FLAGS, Change, Download, Firewall, JOB_BUILD, Observed, POOL, Store as JobStore,
    Target, built, changed, command, job_body, key, landed, mispinned, refused, sha256, tree,
};
use js_blackbox::vm::{JOB_WITHIN, LIVE_WITHIN};
use js_blackbox::{Seen, render};
use serde_json::Value;

use crate::host::{directory, put, watch};
use crate::jobs::Jobs;
use crate::network::{self, ADMITTED, DownloadHost, UNLISTED};
use crate::pki::{ca, host_identity, server_identity};
use crate::registry::Registry;
use crate::server::{Files, Server};
use crate::store::Store;
use crate::system::{UNIT, run as command_of, start_agent};
use crate::{disk, farm_host, swap};

/// The file each download names, and its path on the hosts.
const FILE: (&str, &[u8]) = ("/file.bin", b"the file the suite's targets pin\n");

/// A second file on both hosts, which no job downloads before the last case.
const OTHER: (&str, &[u8]) = ("/other.bin", b"a file no earlier job downloaded\n");

/// The names the hosts are counted under.
const HOSTS: [&str; 2] = ["admitted", "unlisted"];

/// Where the trees of the cases are, in the guest below its root and in the jobs' image.
const TREES: &str = "var/lib/js-blackbox-downloads/trees";

/// The file of the store's access key in the jobs' image.
const CREDENTIALS: &str = "etc/job-store-key";

/// One case's target: the job that builds it, and what it downloads.
struct Case {
    /// The job's id, and the name of its tree.
    id: &'static str,
    download: Download,
    target: Target,
}

/// A case: what it saw when it passes, why it failed when not.
type Scenario = fn(&Rig) -> Result<String, String>;

/// An agent's start with an allow-list, and the cases that run behind it.
struct Phase {
    name: &'static str,
    /// The endpoints the allow-list admits.
    admits: Vec<SocketAddr>,
    /// Each case's name and the case, in order.
    cases: Vec<(&'static str, Scenario)>,
}

/// The suite's fixed parts, running until the end of the run.
struct Rig {
    /// The operator's client, which lists the hosts.
    operator: Jobs,
    /// The client of the class `target`, which submits the jobs.
    targets: Jobs,
    registry: Registry,
    store: Store,
    admitted: DownloadHost,
    unlisted: DownloadHost,
    cases: BTreeMap<&'static str, Case>,
    /// The agent's flags without its allow-list.
    flags: String,
    // Dropped last: the agent's server.
    _server: Server,
}

/// Runs the cases against the packages under `root`.
pub fn run(root: &Path) -> ExitCode {
    let (program, version) = crate::agent::program(root);
    println!("the package's agent: {} {version}", program.display());
    let rig = match Rig::start(root) {
        Ok(rig) => rig,
        Err(why) => {
            println!("FAIL the suite's start: {why}");
            println!("{}", farm_host::unit_log());
            return ExitCode::FAILURE;
        }
    };
    let phases = [
        Phase {
            name: "the agent behind an allow-list of the store and one download host",
            admits: vec![rig.store.at, rig.admitted.at],
            cases: vec![
                ("a host the allow-list refuses", unlisted_host),
                ("a pin the bytes do not have", wrong_pin),
                ("a download that is admitted and matches", lands),
            ],
        },
        Phase {
            name: "the agent behind an allow-list of the store alone",
            admits: vec![rig.store.at],
            cases: vec![
                (
                    "the same download again, every download host refused",
                    found_again,
                ),
                (
                    "a download not in the store, every download host refused",
                    not_in_store,
                ),
            ],
        },
    ];
    let mut failed = false;
    for phase in phases {
        let started = rig.phase(&version, &phase.admits);
        let stopped = started.is_err();
        failed |= report(phase.name, started);
        if stopped {
            break;
        }
        for (name, scenario) in phase.cases {
            failed |= report(name, scenario(&rig));
        }
    }
    if failed {
        println!("{}", farm_host::unit_log());
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

/// Prints the case's line; whether it failed.
fn report(name: &str, outcome: Result<String, String>) -> bool {
    match outcome {
        Ok(said) => {
            println!("PASS {name} ({said})");
            false
        }
        Err(why) => {
            println!("FAIL {name}: {why}");
            true
        }
    }
}

impl Case {
    /// Writes the tree of the target that has `download` below the guest's `root`, and has
    /// `job-build` name the target's key at it. The key does not depend on where the tree lies, so
    /// it is the job's too.
    fn prepare(root: &Path, id: &'static str, download: Download) -> Result<Case, String> {
        let dir = root.join(TREES).join(id);
        for (path, text) in tree(&download) {
            put(&dir.join(path), text, 0o644);
        }
        let scratch = root.join("var/lib/js-blackbox-downloads/key-store");
        directory(&scratch, 0o700);
        let line = command(
            &dir.display().to_string(),
            &JobStore::Directory(&scratch.display().to_string()),
            None,
        );
        let out = Command::new(&line[0])
            .args(&line[1..])
            .output()
            .map_err(|e| format!("{}: {e}", line.join(" ")))?;
        let target = key(&String::from_utf8_lossy(&out.stderr))?;
        Ok(Case {
            id,
            download,
            target,
        })
    }
}

impl Rig {
    /// Makes the second namespace with its hosts and the store, the jobs' image, the job service,
    /// and the guest a farm host whose agent is not started yet.
    fn start(root: &Path) -> Result<Rig, String> {
        let dir = root.join("var/lib/js-blackbox-downloads");
        directory(&dir, 0o755);
        network::make()?;
        let files = BTreeMap::from([FILE, OTHER]);
        let admitted = DownloadHost::start(ADMITTED, files.clone())?;
        let unlisted = DownloadHost::start(UNLISTED, files)?;
        let store = Store::start(&dir.join("store"))?;

        let mut wrong = Download::of(&admitted.url(FILE.0), FILE.1, "a wrong pin");
        wrong.sha256 = sha256(OTHER.1);
        let cases = [
            (
                "unlisted-host",
                Download::of(&unlisted.url(FILE.0), FILE.1, "an unlisted host"),
            ),
            ("wrong-pin", wrong),
            (
                "lands",
                Download::of(&admitted.url(FILE.0), FILE.1, "a download"),
            ),
            (
                "found-again",
                Download::of(&admitted.url(FILE.0), FILE.1, "the same download"),
            ),
            (
                "not-in-store",
                Download::of(&admitted.url(OTHER.0), OTHER.1, "another download"),
            ),
        ]
        .into_iter()
        .map(|(id, download)| Ok((id, Case::prepare(root, id, download)?)))
        .collect::<Result<BTreeMap<_, _>, String>>()?;
        let registry = Registry::start(root, &image_files(root, &store, &cases)?)?;

        let ca = ca();
        let identity = host_identity(&ca);
        let server_id = server_identity();
        let server_dir = dir.join("server");
        let mut files = Files::write_with_pool(
            &server_dir,
            &ca.pem(),
            (&server_id.pem, &server_id.key_pem),
            POOL,
        );
        let token = files.target_client(&server_dir);
        let server = Server::start(&files);
        let operator = Jobs::connect(files.job_port, &files.client_token, &files.pem)?;
        let targets = Jobs::connect(files.job_port, &token, &files.pem)?;
        let connection = farm_host::prepare(
            root,
            &server_id.pem,
            (&identity.0, &identity.1),
            files.agent_port,
        )?;
        disk::scratch_disk()?;
        swap::swap(swap::SWAP_BYTES)?;
        let job_part = render(
            AGENT_JOB_FLAGS,
            &BTreeMap::from([("registry", registry.allow.clone())]),
        )?;
        Ok(Rig {
            operator,
            targets,
            registry,
            store,
            admitted,
            unlisted,
            cases,
            flags: format!("{connection}{job_part}"),
            _server: server,
        })
    }

    /// Starts the agent (stopped first when it runs) with an allow-list for targets' jobs of
    /// `admits` alone, and waits until the kernel holds that list and the host is listed live.
    fn phase(&self, version: &str, admits: &[SocketAddr]) -> Result<String, String> {
        command_of("systemctl", &["stop", UNIT])?;
        let mut flags: Vec<String> = self.flags.lines().map(str::to_owned).collect();
        flags.extend(
            admits
                .iter()
                .map(|at| format!("--egress-target-allow={at}")),
        );
        start_agent(&flags)?;
        let wanted = admits.iter().map(ToString::to_string).collect();
        watch(|w| {
            w.until(LIVE_WITHIN, &mut || match firewall() {
                Ok(held) if held.admits == wanted => Seen::Yes,
                Ok(held) => Seen::No(format!("it admits {:?}", held.admits)),
                Err(why) => Seen::No(why),
            })
        })
        .within(&format!("a firewall that admits {wanted:?}"), LIVE_WITHIN)?;
        self.operator.live(version)
    }

    /// What the store, the hosts and the firewall show now.
    fn observe(&self) -> Result<Observed, String> {
        let taken = [self.admitted.taken(), self.unlisted.taken()];
        Ok(Observed {
            stored: self.store.keys()?,
            taken: HOSTS.map(str::to_owned).into_iter().zip(taken).collect(),
            firewall: firewall()?,
        })
    }

    /// The case `id`.
    fn case(&self, id: &str) -> Result<&Case, String> {
        self.cases.get(id).ok_or_else(|| format!("no case {id}"))
    }

    /// Runs the job of `case` to its end, holds its result to `judge` and what it changed to
    /// `expected`, and says how long it took.
    fn run(
        &self,
        case: &Case,
        judge: &dyn Fn(&Value) -> Result<(), String>,
        expected: &Change<'_>,
    ) -> Result<String, String> {
        let before = self.observe()?;
        let line = command(
            &format!("/{TREES}/{}", case.id),
            &JobStore::S3 {
                at: self.store.at,
                credentials: &format!("/{CREDENTIALS}"),
            },
            Some(&case.target.key),
        );
        let body = job_body(case.id, &self.registry.image, &line);
        self.targets.post("/v1/jobs", &body)?;
        let (result, after) = self.targets.result(case.id, JOB_WITHIN)?;
        judge(&result)?;
        changed(&before, &self.observe()?, expected)?;
        Ok(format!("ended {} ms after its submit", after.as_millis()))
    }

    /// Holds the store to be empty, before a case whose job stores nothing.
    fn empty(&self) -> Result<(), String> {
        match self.store.keys()? {
            keys if keys.is_empty() => Ok(()),
            keys => Err(format!("the store holds {keys:?} before any job stored")),
        }
    }
}

/// The files of the jobs' image beside the guest's shell: the released buildrules, the store's
/// access key, and each case's tree.
fn image_files(
    root: &Path,
    store: &Store,
    cases: &BTreeMap<&'static str, Case>,
) -> Result<Vec<(String, Vec<u8>)>, String> {
    let program = JOB_BUILD.trim_start_matches('/');
    let bytes = fs::read(root.join(program)).map_err(|e| format!("read {JOB_BUILD}: {e}"))?;
    let mut files = vec![
        (program.to_owned(), bytes),
        (
            CREDENTIALS.to_owned(),
            store.credentials.clone().into_bytes(),
        ),
    ];
    for case in cases.values() {
        files.extend(
            tree(&case.download)
                .into_iter()
                .map(|(path, text)| (format!("{TREES}/{}/{path}", case.id), text.into_bytes())),
        );
    }
    Ok(files)
}

/// The agent's firewall, as the kernel holds it.
fn firewall() -> Result<Firewall, String> {
    let table = ["-j", "list", "table", "inet", "js_crun_egress"];
    Firewall::read(&command_of("/usr/sbin/nft", &table)?)
}

/// A download from a host that is not on the allow-list, and which serves the pinned bytes.
fn unlisted_host(rig: &Rig) -> Result<String, String> {
    rig.empty()?;
    let case = rig.case("unlisted-host")?;
    rig.run(
        case,
        &|result| refused(result, &case.target, &case.download.url),
        &Change {
            stores: false,
            connects: None,
            refuses: true,
        },
    )
}

/// A download from the admitted host, pinned to the SHA-256 of other bytes.
fn wrong_pin(rig: &Rig) -> Result<String, String> {
    rig.empty()?;
    let case = rig.case("wrong-pin")?;
    rig.run(
        case,
        &|result| mispinned(result, &case.target, &case.download, &sha256(FILE.1)),
        &Change {
            stores: false,
            connects: Some(HOSTS[0]),
            refuses: false,
        },
    )
}

/// A download from the admitted host whose bytes are the pinned ones: the target's two actions run.
fn lands(rig: &Rig) -> Result<String, String> {
    let case = rig.case("lands")?;
    let said = rig.run(
        case,
        &|result| built(result, 2),
        &Change {
            stores: true,
            connects: Some(HOSTS[0]),
            refuses: false,
        },
    )?;
    landed(&rig.store.objects()?, &case.target, FILE.1)?;
    Ok(said)
}

/// The same pinned file in a target with another key, with no download host admitted: the target's
/// own record is not in the store, its download's is, and only its written file's action runs.
fn found_again(rig: &Rig) -> Result<String, String> {
    let case = rig.case("found-again")?;
    let said = rig.run(
        case,
        &|result| built(result, 1),
        &Change {
            stores: true,
            connects: None,
            refuses: false,
        },
    )?;
    landed(&rig.store.objects()?, &case.target, FILE.1)?;
    Ok(said)
}

/// A download no job made before, from the host the third case downloaded from, which is no longer
/// admitted.
fn not_in_store(rig: &Rig) -> Result<String, String> {
    let case = rig.case("not-in-store")?;
    rig.run(
        case,
        &|result| refused(result, &case.target, &case.download.url),
        &Change {
            stores: false,
            connects: None,
            refuses: true,
        },
    )
}
