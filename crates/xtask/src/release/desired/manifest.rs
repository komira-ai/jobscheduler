//! The targets `release desired` hands to hostkeeper's `set-desired`: for each platform one
//! entry of the installer `apt`, naming the host's repository entry of the stable suite, the
//! package version, the SHA-256 of the `.deb` and the hook manifest of js-agent.
//!
//! hostkeeper's native entries carry the manifest in the call, not in the package. The entry is
//! the proto3 canonical JSON of hostkeeper's `Target` (lowerCamel names, 64-bit integers as JSON
//! strings), the form its coordinator and its own `cargo xtask release targets` write.

use serde_json::{Map, Value, json};

use super::super::deb::Platform;
use crate::channels::apt::state::VM_PAYLOAD;

/// The name of the host's repository entry of the stable suite: the file stem of
/// `/etc/hostkeeper/repositories/komira-stable.sources`.
pub const REPOSITORY: &str = "komira-stable";

/// The oldest hostkeeper that reads the entry: the first release whose daemon runs a native
/// entry's `hook.command` from the sealed tree of the package.
pub const MIN_HOSTKEEPER: &str = "0.1.225";

/// The program of the hook, an absolute path of the package, and its arguments.
pub const HOOK_COMMAND: [&str; 2] = ["/usr/bin/js-agent", "update-hook"];

/// The word of the hook's `drain` step in the manifest (`hook.drain`): hostkeeper's maintenance
/// runs call the hook with it to cordon the host and wait until it is idle. A test holds it equal
/// to the name of `js_agent::update_hook::MaintenanceStep::Drain`.
pub const HOOK_DRAIN: &str = "drain";

/// The word of the hook's `resume` step in the manifest (`hook.resume`): the call that ends a
/// maintenance run and puts the host back. A test holds it equal to the name of
/// `js_agent::update_hook::MaintenanceStep::Resume`.
pub const HOOK_RESUME: &str = "resume";

/// The unit hostkeeper starts, stops and observes.
pub const RUN_UNIT: &str = "js-agent-crun.service";

/// The manifest's `healthUrl` of the Linux entries: the route the agent answers on at the
/// address the packaged unit gives its `--health-listen`
/// (`packaging/js-agent/deb/js-agent-crun.service`; a test holds the two equal). hostkeeper
/// probes it once per round, plain HTTP to the loopback, and reports the service unhealthy
/// unless it answers `2xx`: a host the agent or the lease server holds a taint on answers
/// `503`, so it is shown as unhealthy and holds a rollout's bake. The Mac package's agent is
/// started without the flag, so its entry names none.
pub const HEALTH_URL: &str = "http://127.0.0.1:7311/healthz";

/// The bound of `prepare`, in seconds: staging and checking the new release, with the wait for
/// the agent's running jobs to be cordoned and drained (up to 3600 s) and a margin.
pub const PREPARE_SECS: u64 = 3900;

/// The bound of `cutover`: the stop of the agent (a drain of up to 3600 s and 120 s to stop
/// jobs), the wait for the unit's cgroup to empty, and the start.
pub const CUTOVER_SECS: u64 = 4320;

/// The bound of `verify`: the new agent runs and is registered.
pub const VERIFY_SECS: u64 = 615;

/// The bound of `rollback`: the stop and start back to the previous release.
pub const ROLLBACK_SECS: u64 = 8220;

/// The bound of `cleanup`: removing what the update left behind.
pub const CLEANUP_SECS: u64 = 120;

/// The time from the end of `cutover` to the end of the verdict: at least `verify` plus
/// `rollback`, so a failed verify can still be rolled back.
pub const VERIFY_DEADLINE_SECS: u64 = 9000;

/// How many times hostkeeper retries a failed `cleanup`.
pub const CLEANUP_RETRIES: u64 = 3;

/// The bounds of the installer's steps, in seconds: staging the package, activating it and
/// removing it.
pub const INSTALLER_BOUNDS: [(&str, u64); 3] = [
    ("stageSecs", 600),
    ("activateSecs", 300),
    ("removeSecs", 300),
];

/// One value of the hook's `params`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Param {
    /// A text, sent as `{"text": ...}`.
    Text(&'static str),
    /// A whole number, sent as `{"integer": "<n>"}`.
    Integer(u64),
}

/// The hook's `params`: exactly the keys of `js_agent::update_hook::params::KEYS`, which the hook
/// requires, plus the retired `token_file`: this release's hook ignores it, and the hook of an
/// earlier release, which may read these params during the update, still requires it (a test
/// holds the sets equal and has the hook's reader accept the table). The bounds mirror the ones
/// of `hook.timeoutSecs`.
pub const PARAMS: [(&str, Param); 17] = [
    ("unit", Param::Text(RUN_UNIT)),
    ("state_dir", Param::Text("/var/lib/js-agent-update")),
    (
        "release_link",
        Param::Text("/var/lib/hostkeeper/packages/js-agent/current"),
    ),
    ("flags_file", Param::Text("/etc/js-agent/flags")),
    ("token_file", Param::Text("/etc/js-agent/token")),
    ("state_root", Param::Text("/var/lib/js-agent/state")),
    ("runtime", Param::Text("crun")),
    ("cordon_lease_secs", Param::Integer(300)),
    ("cordon_max_secs", Param::Integer(17355)),
    ("drain_wait_secs", Param::Integer(3600)),
    ("defer_retry_secs", Param::Integer(300)),
    ("prepare_timeout_secs", Param::Integer(PREPARE_SECS)),
    ("cutover_timeout_secs", Param::Integer(CUTOVER_SECS)),
    ("verify_timeout_secs", Param::Integer(VERIFY_SECS)),
    ("rollback_timeout_secs", Param::Integer(ROLLBACK_SECS)),
    ("cleanup_timeout_secs", Param::Integer(CLEANUP_SECS)),
    ("verify_deadline_secs", Param::Integer(VERIFY_DEADLINE_SECS)),
];

/// The bound of the VM payload's `prepare`, in seconds. The package has no hook program, so
/// hostkeeper's own step runs: it does nothing here, because the package is staged by the
/// installer and no running service of the package is cordoned.
pub const VM_PAYLOAD_PREPARE_SECS: u64 = 300;

/// The bound of the VM payload's `cutover`. The built-in step waits for the manifest's run set
/// to be running, and the set is empty, so it ends at once; the bound is a margin.
pub const VM_PAYLOAD_CUTOVER_SECS: u64 = 300;

/// The bound of the VM payload's `verify`. The built-in step waits for the (empty) run set to be
/// healthy; the bound is a margin.
pub const VM_PAYLOAD_VERIFY_SECS: u64 = 300;

/// The bound of the VM payload's `rollback`: hostkeeper's own step puts the previous package
/// back through the installer.
pub const VM_PAYLOAD_ROLLBACK_SECS: u64 = 300;

/// The bound of the VM payload's `cleanup`: removing what the update left behind.
pub const VM_PAYLOAD_CLEANUP_SECS: u64 = 120;

/// The time from the end of `cutover` to the end of the verdict of the VM payload. hostkeeper
/// refuses a deadline below `verify` plus `rollback` (a failed verify must be able to roll
/// back), so it is their sum.
pub const VM_PAYLOAD_VERIFY_DEADLINE_SECS: u64 = VM_PAYLOAD_VERIFY_SECS + VM_PAYLOAD_ROLLBACK_SECS;

/// The package identifier of the Mac installer package (`crates/xtask/src/macpkg.rs`).
pub const MAC_PACKAGE: &str = "com.komira.js-agent";

/// The platform of the Mac entry.
pub const MAC_PLATFORM: &str = "macos-arm64";

/// The installer of the Mac entry.
pub const MAC_INSTALLER: &str = "macos-pkg";

/// The program of the Mac hook, an absolute path the package installs, and its arguments.
pub const MAC_HOOK_COMMAND: [&str; 2] = [
    "/Library/Application Support/js-agent/bin/js-agent",
    "update-hook",
];

/// The launchd labels hostkeeper runs on a Mac: the agent (first, so that hostkeeper's observer
/// reports the agent's version) and the daemon that keeps the pool's pf anchor loaded.
pub const MAC_RUN: [&str; 2] = ["js-agent", "js-agent.pf-pool"];

/// The Mac hook's `params`: the keys of [`PARAMS`], `pf_unit` and the part of the host setup
/// `prepare` makes (`scratch_root`, the agent plist's `--scratch-root`), with the Mac's paths and
/// the `native` runtime; the bounds are the Linux ones.
pub const MAC_PARAMS: [(&str, Param); 19] = [
    ("unit", Param::Text("js-agent")),
    ("pf_unit", Param::Text("js-agent.pf-pool")),
    ("scratch_root", Param::Text("/var/db/js-agent/scratch/runs")),
    (
        "state_dir",
        Param::Text("/Library/Application Support/js-agent/update"),
    ),
    (
        "release_link",
        Param::Text("/var/lib/hostkeeper/packages/js-agent/current"),
    ),
    ("flags_file", Param::Text("/etc/js-agent/flags")),
    ("token_file", Param::Text("/etc/js-agent/token")),
    ("state_root", Param::Text("/var/db/js-agent/state")),
    ("runtime", Param::Text("native")),
    ("cordon_lease_secs", Param::Integer(300)),
    ("cordon_max_secs", Param::Integer(17355)),
    ("drain_wait_secs", Param::Integer(3600)),
    ("defer_retry_secs", Param::Integer(300)),
    ("prepare_timeout_secs", Param::Integer(PREPARE_SECS)),
    ("cutover_timeout_secs", Param::Integer(CUTOVER_SECS)),
    ("verify_timeout_secs", Param::Integer(VERIFY_SECS)),
    ("rollback_timeout_secs", Param::Integer(ROLLBACK_SECS)),
    ("cleanup_timeout_secs", Param::Integer(CLEANUP_SECS)),
    ("verify_deadline_secs", Param::Integer(VERIFY_DEADLINE_SECS)),
];

/// A whole number as proto3 JSON writes a 64-bit one: a string.
fn int64(n: u64) -> Value {
    Value::String(n.to_string())
}

/// A `params` table from its entries.
fn table(entries: &[(&str, Param)]) -> Value {
    let table: Map<String, Value> = entries
        .iter()
        .map(|(key, param)| {
            let value = match param {
                Param::Text(text) => json!({ "text": text }),
                Param::Integer(n) => json!({ "integer": int64(*n) }),
            };
            ((*key).to_owned(), value)
        })
        .collect();
    Value::Object(table)
}

/// The `params` table of the manifest.
#[must_use]
pub fn params() -> Value {
    table(&PARAMS)
}

/// The hook manifest of the Mac package.
#[must_use]
pub fn mac_manifest() -> Value {
    manifest_of(
        MAC_PACKAGE,
        &MAC_HOOK_COMMAND,
        &MAC_RUN,
        (table(&MAC_PARAMS), None),
    )
}

/// The hook manifest of js-agent.
#[must_use]
pub fn manifest() -> Value {
    manifest_of(
        "js-agent",
        &HOOK_COMMAND,
        &[RUN_UNIT],
        (params(), Some(HEALTH_URL)),
    )
}

/// The hook manifest of the VM payload package (`js-vm-payload`).
///
/// The package holds files and no service, so the manifest is the smallest hostkeeper accepts:
///
/// - `hook` has no `command`, so the daemon runs its built-in steps: `prepare` and `cleanup` do
///   nothing, and `cutover` and `verify` wait for the manifest's run set, which is empty and
///   counts as live at once. hostkeeper's validator takes a `drain` or `resume` only with a
///   command, so neither is named.
/// - every bound but `prepare` is above 0, and `verifyDeadlineSecs` is at least `verify` plus
///   `rollback`, as the validator requires.
/// - there is no `run`, no `params` and no `healthUrl`: the package starts nothing.
/// - `minHostkeeper` and `installerBounds` are js-agent's: the same installer stages and
///   activates the package.
#[must_use]
pub fn vm_payload_manifest() -> Value {
    json!({
        "package": VM_PAYLOAD,
        "hook": {
            "timeoutSecs": {
                "prepare": int64(VM_PAYLOAD_PREPARE_SECS),
                "cutover": int64(VM_PAYLOAD_CUTOVER_SECS),
                "verify": int64(VM_PAYLOAD_VERIFY_SECS),
                "rollback": int64(VM_PAYLOAD_ROLLBACK_SECS),
                "cleanup": int64(VM_PAYLOAD_CLEANUP_SECS),
            },
            "verifyDeadlineSecs": int64(VM_PAYLOAD_VERIFY_DEADLINE_SECS),
            "cleanupRetries": CLEANUP_RETRIES,
        },
        "minHostkeeper": MIN_HOSTKEEPER,
        "installerBounds": installer_bounds(),
    })
}

/// The installer's bounds as the manifest writes them (64-bit integers, so strings).
fn installer_bounds() -> Map<String, Value> {
    INSTALLER_BOUNDS
        .iter()
        .map(|(name, secs)| ((*name).to_owned(), int64(*secs)))
        .collect()
}

/// The targets of the VM payload: the one platform `linux-x86_64` (the package is amd64 only),
/// with one entry of the installer `apt` for the `.deb` of `version` whose SHA-256 is `digest`.
#[must_use]
pub fn vm_payload_targets(version: &str, digest: &str) -> Value {
    let entry = json!({
        "installer": "apt",
        "repository": REPOSITORY,
        "packageVersion": version,
        "digest": digest,
        "manifest": vm_payload_manifest(),
    });
    json!({ Platform::LinuxX86_64.name(): { "entries": [entry] } })
}

/// A hook manifest of js-agent: its package, the hook's command, the units to run and the
/// `params` with the `healthUrl` (none when the platform's agent has no health route).
/// Everything else is the same on every platform.
fn manifest_of(
    package: &str,
    command: &[&str],
    run: &[&str],
    (params, health_url): (Value, Option<&str>),
) -> Value {
    let mut manifest = json!({
        "package": package,
        "hook": {
            "command": command,
            "drain": HOOK_DRAIN,
            "resume": HOOK_RESUME,
            "timeoutSecs": {
                "prepare": int64(PREPARE_SECS),
                "cutover": int64(CUTOVER_SECS),
                "verify": int64(VERIFY_SECS),
                "rollback": int64(ROLLBACK_SECS),
                "cleanup": int64(CLEANUP_SECS),
            },
            "verifyDeadlineSecs": int64(VERIFY_DEADLINE_SECS),
            "cleanupRetries": CLEANUP_RETRIES,
        },
        "run": run,
        "params": params,
        "minHostkeeper": MIN_HOSTKEEPER,
        "installerBounds": installer_bounds(),
    });
    if let Some(url) = health_url {
        manifest["healthUrl"] = json!(url);
    }
    manifest
}

/// The entry of the installer `apt` for the `.deb` of `version` whose SHA-256 is `digest`.
#[must_use]
pub fn entry(version: &str, digest: &str) -> Value {
    json!({
        "installer": "apt",
        "repository": REPOSITORY,
        "packageVersion": version,
        "digest": digest,
        "manifest": manifest(),
    })
}

/// The targets: an object keyed by platform, each with its one entry, for the `.deb` digests
/// `digests` (`(platform, sha256)`).
#[must_use]
pub fn targets(version: &str, digests: &[(Platform, String)]) -> Value {
    let by_platform: Map<String, Value> = digests
        .iter()
        .map(|(platform, digest)| {
            (
                platform.name().to_owned(),
                json!({ "entries": [entry(version, digest)] }),
            )
        })
        .collect();
    Value::Object(by_platform)
}

/// The entry of the installer `macos-pkg` for the signed package of `version` whose SHA-256 is
/// `digest` and whose size is `bytes` (a 64-bit integer, so a JSON string).
#[must_use]
pub fn mac_entry(version: &str, digest: &str, bytes: u64) -> Value {
    json!({
        "installer": MAC_INSTALLER,
        "repository": REPOSITORY,
        "packageVersion": version,
        "digest": digest,
        "bytes": int64(bytes),
        "manifest": mac_manifest(),
    })
}

/// `targets` (an object keyed by platform) with the `macos-arm64` platform added, holding the
/// one entry `entry`.
#[must_use]
pub fn with_mac(mut targets: Value, entry: Value) -> Value {
    targets[MAC_PLATFORM] = json!({ "entries": [entry] });
    targets
}
