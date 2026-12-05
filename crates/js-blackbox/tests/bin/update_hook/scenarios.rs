//! The update hook's scenarios, run in order on one server and one agent of the package, each
//! from the same start: the agent in a session, no record, the release link on the previous
//! release, the unit active. Each says `PASS` or `FAIL` (`NOT RUN` when the start was not
//! reached); the driver exits 1 when any did not pass.

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Duration;

use js_blackbox::{HostSeen, LIVE, SESSION_WITHIN, Seen, host as host_of};
use js_client::Client;
use js_testkit::dir::TestDir;

use crate::agent::{self, Agent, HOST_ID, NAMED_SERVER};
use crate::hook::{self, DEFER_RETRY_SECS, DRAIN_WAIT_SECS, Ran, UNIT, Update, flag};
use crate::host::watch;
use crate::namespace::Hosts;
use crate::pki::{ca, host_identity, server_identity};
use crate::server::{Files, Server};
use crate::stub::Hanging;
use crate::unit::Unit;

/// The update's own drain bound (`UPDATE_DRAIN_SECS` of the hook), the most an update that drains
/// under it may ask the agent it stops to drain for.
const UPDATE_DRAIN_SECS: u64 = 300;

/// The start of the detail of a `prepare` that hands the runs over by stopping the unit and
/// starting it, as the hook writes it.
const HANDOVER_NOTE: &str =
    "the cutover hands the running jobs over to the new agent: no cordon and no drain";

/// What every scenario works on.
pub struct Rig {
    agent: Agent,
    _server: Server,
    client: Client,
    unit: Unit,
    update: Update,
    /// The package's program, which runs the hook.
    hook: PathBuf,
    /// The package's unit, as the previous release carries it.
    unit_text: String,
    /// The agent's flags file, as the agent reads it: the host's flags.
    agent_flags: String,
    /// The server's agents' port, which the host's flags name.
    agent_port: u16,
    /// The port whose every call hangs.
    hang: Hanging,
}

/// A scenario: what it found wrong, if anything.
type Scenario = fn(&mut Rig) -> Result<(), String>;

/// The scenarios, in the order they run.
const SCENARIOS: [(&str, Scenario); 4] = [
    ("mount-root-missing", mount_root_missing),
    ("memory-only-unit-change", memory_only_unit_change),
    ("server-call-hangs", server_call_hangs),
    (
        "exec-start-change-drains-under-the-update-bound",
        exec_start_change,
    ),
];

/// Runs the scenarios against the package put under `root`; `program` is the driver's own.
pub fn run(root: &Path, program: &Path) -> ExitCode {
    // The hosts file is bound once, for every rig: its file must outlive them.
    let named = TestDir::under(std::env::temp_dir(), "js-blackbox-update-hosts");
    let _hosts = Hosts::bind(&named, NAMED_SERVER);
    let mut failed = 0u32;
    for (name, scenario) in SCENARIOS {
        // Each scenario has a rig of its own (server, agent, unit and update), so one that fails
        // leaves nothing (a record, a cordon) for the next to start from.
        let scratch = TestDir::under(std::env::temp_dir(), &format!("js-blackbox-update-{name}"));
        let mut rig = Rig::start(root, program, &scratch, name);
        let outcome = rig.start_of(name).and_then(|()| scenario(&mut rig));
        match outcome {
            Ok(()) => println!("PASS {name}"),
            Err(why) => {
                println!("FAIL {name}: {why}\n{}", rig.agent.log());
                failed += 1;
            }
        }
    }
    if failed == 0 {
        ExitCode::SUCCESS
    } else {
        println!("{failed} scenario(s) failed");
        ExitCode::FAILURE
    }
}

impl Rig {
    fn start(root: &Path, program: &Path, scratch: &Path, name: &str) -> Rig {
        let (agent_program, version) = agent::program(root);
        let ca = ca();
        let identity = host_identity(&ca);
        let server_id = server_identity();
        let files = Files::write(scratch, &ca.pem(), (&server_id.pem, &server_id.key_pem));
        let server = Server::start(&files);
        let client = Client::connect(
            &format!("https://127.0.0.1:{}", files.job_port),
            &files.client_token,
            Some(files.pem.as_path()),
            Duration::from_secs(10),
        )
        .expect("the job service's client");
        let agent = agent::start(
            &agent_program,
            version.clone(),
            scratch,
            &server_id.pem,
            (&identity.0, &identity.1),
            files.agent_port,
        );
        let agent_flags =
            std::fs::read_to_string(agent::flags_file(scratch)).expect("the agent's flags file");
        let unit_path = root.join("usr/lib/systemd/system").join(UNIT);
        let unit_text = std::fs::read_to_string(&unit_path)
            .unwrap_or_else(|e| panic!("the package's unit {}: {e}", unit_path.display()));
        let update = Update::lay_out(root, &agent_program, &unit_text, &version, name);
        let unit = Unit::install(program, &update.state_root);
        println!(
            "driver: js-agent {version}, an update to it laid out in {}",
            update.work.display()
        );
        Rig {
            agent,
            _server: server,
            client,
            unit,
            update,
            hook: agent_program,
            unit_text,
            agent_flags,
            agent_port: files.agent_port,
            hang: Hanging::start(),
        }
    }

    /// The host as the job service lists it, or why it cannot be read.
    fn host(&self) -> Result<HostSeen, String> {
        let reply = self
            .client
            .get("/v1/hosts")
            .map_err(|e| format!("GET /v1/hosts: {e}"))?;
        if reply.status != 200 {
            return Err(format!("GET /v1/hosts: {} {}", reply.status, reply.body));
        }
        host_of(&reply.body, HOST_ID).ok_or_else(|| format!("{HOST_ID} is not listed"))
    }

    fn session_now(&self) -> Seen {
        match (self.host(), self.agent.healthy()) {
            (Ok(h), Ok(())) if h.state == LIVE && h.agent_version == self.agent.version => {
                Seen::Yes
            }
            (h, health) => Seen::No(format!("host {h:?}, health {health:?}")),
        }
    }

    fn in_session(&self, limit: Duration) -> Result<Duration, String> {
        watch(|w| w.until(limit, &mut || self.session_now())).within(
            &format!("in a session with js-agent {}", self.agent.version),
            limit,
        )
    }

    /// The start of every scenario: the agent in a session, no record, no cordon, the link on
    /// the previous release, the host's flags the agent's.
    fn start_of(&mut self, name: &str) -> Result<(), String> {
        println!("driver: {name}");
        self.update.write_flags(&self.agent_flags);
        self.update.point_link(&self.update.previous.clone());
        self.update.stage_unit(&self.unit_text);
        self.in_session(SESSION_WITHIN)
            .map_err(|e| format!("not in a session to start from: {e}"))?;
        if let Some(record) = self.update.record()? {
            return Err(format!("a record is left from before: {record}"));
        }
        let host = self.host()?;
        if host.cordoned {
            return Err(format!("the host is cordoned to start from: {host:?}"));
        }
        Ok(())
    }

    /// Runs the hook's `step`, serving the stand-in of systemd while it runs.
    fn step(&mut self, step: &str) -> Ran {
        self.step_watching(step, &mut |_| {})
    }

    /// [`Rig::step`], calling `watch` at every look too.
    fn step_watching(&mut self, step: &str, on_look: &mut dyn FnMut(&Hanging)) -> Ran {
        let Rig {
            agent,
            unit,
            update,
            hook,
            hang,
            ..
        } = self;
        hook::run(hook, update, step, &mut || {
            unit.serve(agent, &update.link);
            on_look(hang);
        })
    }

    /// The host's flags, the agent's with `extra` lines after them.
    fn flags_with(&self, extra: &str) -> String {
        format!("{}{extra}", self.agent_flags)
    }

    /// Holds that the hook left no record and the server lists no cordon on the host.
    fn left_nothing(&self, after: &str) -> Result<(), String> {
        if let Some(record) = self.update.record()? {
            return Err(format!("{after}: a record is left: {record}"));
        }
        let host = self.host()?;
        match host.cordoned {
            false => Ok(()),
            true => Err(format!("{after}: the host is cordoned: {host:?}")),
        }
    }
}

/// `text` (a unit or a flags file) with `from` put to `to` on its one line that starts with `key`
/// (comments that name `from` are left alone), where `from` must stand once.
fn changed(text: &str, key: &str, from: &str, to: &str) -> Result<String, String> {
    let lines: Vec<&str> = text.split_inclusive('\n').collect();
    let at: Vec<usize> = (0..lines.len())
        .filter(|&i| lines[i].starts_with(key))
        .collect();
    let [at] = at.as_slice() else {
        return Err(format!("{} lines start with `{key}`, not one", at.len()));
    };
    match lines[*at].matches(from).count() {
        1 => Ok(lines
            .iter()
            .enumerate()
            .map(|(i, line)| match i == *at {
                true => line.replacen(from, to, 1),
                false => (*line).to_owned(),
            })
            .collect()),
        n => Err(format!(
            "the `{key}` line holds `{from}` {n} times, not once"
        )),
    }
}

/// The package's unit with only its memory keys changed: `MemoryMin=` and the
/// `--supervisor-memory-min` of its `ExecStart`, both from 512 MiB to 1 GiB.
fn memory_only(unit: &str) -> Result<String, String> {
    let unit = changed(unit, "MemoryMin=", "MemoryMin=512M", "MemoryMin=1G")?;
    changed(
        &unit,
        "ExecStart=",
        "--supervisor-memory-min 536870912",
        "--supervisor-memory-min 1073741824",
    )
}

/// The package's unit with its `ExecStart` changed in a flag a start does not take up with the
/// runs left where they are: `--stop-grace 120` made 60.
fn exec_start_changed(unit: &str) -> Result<String, String> {
    changed(unit, "ExecStart=", "--stop-grace 120", "--stop-grace 60")
}

/// The host's flags name a mount root that is not there (tierstore's mount, which the
/// agent's start checks), and the next release is staged: `prepare` defers (exit 75,
/// `host_setup_missing`, naming `--mount-root-ro trees`), and leaves no record and no cordon,
/// stops nothing (no request to systemd), and the running agent is still in a session; stopped
/// and started again, the old agent is in a session again within [`SESSION_WITHIN`]. Catches a
/// release whose `prepare` lets the cutover stop the running agent for one that refuses to start
/// on the host's flags.
fn mount_root_missing(rig: &mut Rig) -> Result<(), String> {
    let trees = rig.update.work.join("tierstore-fs");
    rig.update
        .write_flags(&rig.flags_with(&format!("--mount-root-ro=trees={}\n", trees.display())));
    let ran = rig.step("prepare");
    ran.ended("prepare", 75, Some("host_setup_missing"))?;
    if !ran.line.contains("--mount-root-ro trees") {
        return Err(format!(
            "prepare's report does not name --mount-root-ro trees: {}",
            ran.line
        ));
    }
    rig.left_nothing("prepare deferred")?;
    if !rig.unit.requests.is_empty() {
        return Err(format!("prepare asked systemd for {:?}", rig.unit.requests));
    }
    if let Seen::No(why) = rig.session_now() {
        return Err(format!(
            "the running agent is not in a session after prepare: {why}"
        ));
    }
    let how = rig.agent.stop();
    rig.agent.restart();
    let back = rig
        .in_session(SESSION_WITHIN)
        .map_err(|e| format!("the old agent, stopped ({how}) and started again: {e}"))?;
    println!(
        "mount-root-missing: deferred at prepare ({}); the old agent was in a session again {} ms after its start",
        ran.text("detail"),
        back.as_millis()
    );
    Ok(())
}

/// The staged unit differs from the installed one only in `MemoryMin=` and
/// `--supervisor-memory-min`: `prepare` succeeds with no cordon and no drain, and says the cutover
/// hands the runs over by stopping the unit and starting it on the new one (its record says
/// `handover`, places no cordon, and the server lists none); nothing is asked of systemd but its
/// version. `rollback` then ends the update with no record left. Catches a release that drains a
/// host for a change of the agent's memory protection alone.
fn memory_only_unit_change(rig: &mut Rig) -> Result<(), String> {
    rig.update.stage_unit(&memory_only(&rig.unit_text)?);
    let ran = rig.step("prepare");
    ran.ended("prepare", 0, None)?;
    let detail = ran.text("detail");
    if !detail.starts_with(HANDOVER_NOTE) || !detail.contains("Service.MemoryMin") {
        return Err(format!(
            "prepare's detail does not say a hand-over by stop and start for the memory keys: {detail:?}"
        ));
    }
    let record = rig.update.record()?.ok_or("prepare left no record")?;
    if !flag(&record, "/handover") || flag(&record, "/cordon/placed") || flag(&record, "/in_place")
    {
        return Err(format!(
            "the record is not a hand-over by stop and start with no cordon: {record}"
        ));
    }
    let host = rig.host()?;
    if host.cordoned {
        return Err(format!("the host is cordoned after prepare: {host:?}"));
    }
    if !rig.unit.requests.is_empty() {
        return Err(format!("prepare asked systemd for {:?}", rig.unit.requests));
    }
    let ran = rig.step("rollback");
    ran.ended("rollback", 0, None)?;
    rig.left_nothing("rollback")?;
    println!("memory-only-unit-change: {detail}");
    Ok(())
}

/// Every call to the lease server hangs (the host's flags name a port that takes the
/// connection and never answers, not even the TLS handshake), and the update drains (its
/// `ExecStart` changes): `prepare` does not wait on the call: it ends deferred (exit 75,
/// `lease_unreachable`, class `environment`), naming the params' retry bound
/// ([`DEFER_RETRY_SECS`]) for its next try, while a call it made was seen hanging; the server
/// lists no cordon. With the server's flags back, `rollback` ends the update with no record left.
/// Catches a release whose step fails (exit 1) when the lease server does not answer, which
/// hostkeeper does not try again.
fn server_call_hangs(rig: &mut Rig) -> Result<(), String> {
    rig.update.stage_unit(&exec_start_changed(&rig.unit_text)?);
    let (from, to) = (
        format!("{NAMED_SERVER}:{}\n", rig.agent_port),
        format!("{NAMED_SERVER}:{}\n", rig.hang.addr.port()),
    );
    let hanging = changed(&rig.agent_flags, "--server=", &from, &to)?;
    rig.update.write_flags(&hanging);
    let mut seen = 0u32;
    let ran = rig.step_watching("prepare", &mut |hang| seen = seen.max(hang.hanging()));
    rig.update.write_flags(&rig.agent_flags);
    ran.ended("prepare", 75, Some("lease_unreachable"))?;
    if ran.text("class") != "environment" {
        return Err(format!(
            "prepare's deferral is not of class environment: {}",
            ran.line
        ));
    }
    let retry = ran
        .report
        .get("retry_after_secs")
        .and_then(serde_json::Value::as_u64);
    if retry != Some(DEFER_RETRY_SECS) {
        return Err(format!(
            "prepare's deferral names {retry:?} for its next try, not the params' {DEFER_RETRY_SECS} s: {}",
            ran.line
        ));
    }
    if seen == 0 {
        return Err(format!(
            "no call of prepare's was seen hanging ({} connection(s) taken)",
            rig.hang.taken()
        ));
    }
    let host = rig.host()?;
    if host.cordoned {
        return Err(format!("the host is cordoned after prepare: {host:?}"));
    }
    let ran = rig.step("rollback");
    ran.ended("rollback", 0, None)?;
    rig.left_nothing("rollback")?;
    println!(
        "server-call-hangs: prepare deferred with {seen} call(s) hanging: {}",
        ran.line
    );
    Ok(())
}

/// The staged unit's `ExecStart` differs in a flag a start does not take up: `prepare`
/// drains (its detail says the unit changes, the record places the cordon and drains under the
/// update's own bound, and the server lists the cordon); the cutover asks the agent it stops to
/// end its drain at the update's bound, which the drain bound file holds at the stop: at most
/// [`UPDATE_DRAIN_SECS`] and more than 0, never the agent's own `drain_wait_secs`
/// ([`DRAIN_WAIT_SECS`]); the file is gone once the unit is down, and the new agent is started.
/// `verify` then sees it in a session and `cleanup` lifts the cordon and ends the update with no
/// record. Catches a release whose update drains for as long as the agent's own drain wait.
fn exec_start_change(rig: &mut Rig) -> Result<(), String> {
    rig.update.stage_unit(&exec_start_changed(&rig.unit_text)?);
    let ran = rig.step("prepare");
    ran.ended("prepare", 0, None)?;
    let detail = ran.text("detail").to_owned();
    if !detail.contains("the unit changes (Service.ExecStart)") {
        return Err(format!(
            "prepare's detail does not say the ExecStart changes: {detail:?}"
        ));
    }
    let record = rig.update.record()?.ok_or("prepare left no record")?;
    if flag(&record, "/handover") || !flag(&record, "/cordon/placed") {
        return Err(format!(
            "the record is not a drain with the update's cordon: {record}"
        ));
    }
    if !flag(&record, "/bounded_drain") {
        return Err(format!(
            "the record does not drain under the update's own bound of {UPDATE_DRAIN_SECS} s (no bounded_drain): {record}"
        ));
    }
    let host = rig.host()?;
    if !host.cordoned {
        return Err(format!(
            "the server lists no cordon after prepare: {host:?}"
        ));
    }
    rig.update.point_link(&rig.update.staged.clone());
    let ran = rig.step("cutover");
    ran.ended("cutover", 0, None)?;
    let bound = match rig.unit.stops.as_slice() {
        [Some(text)] => text
            .trim()
            .parse::<u64>()
            .map_err(|e| format!("the drain bound file read {text:?}: {e}"))?,
        stops => {
            return Err(format!(
                "wanted one stop with the drain bound file there; the stops found {stops:?}"
            ));
        }
    };
    if bound == 0 || bound > UPDATE_DRAIN_SECS || bound == DRAIN_WAIT_SECS {
        return Err(format!(
            "the stop asked the agent to drain for {bound} s, not at most the update's {UPDATE_DRAIN_SECS} s"
        ));
    }
    if rig.update.state_root.join("drain-bound").exists() {
        return Err("the drain bound file is left once the unit is down".to_owned());
    }
    if rig.unit.asked("start") != 1 {
        return Err(format!("the cutover's requests: {:?}", rig.unit.requests));
    }
    let ran = rig.step("verify");
    ran.ended("verify", 0, None)?;
    let ran = rig.step("cleanup");
    ran.ended("cleanup", 0, None)?;
    rig.left_nothing("cleanup")?;
    println!(
        "exec-start-change-drains-under-the-update-bound: {detail}; the stop asked for a drain of {bound} s"
    );
    Ok(())
}
