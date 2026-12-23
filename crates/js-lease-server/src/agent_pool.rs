//! The pool file of `--agent-pool-config`: what an operator decides about the hosts that
//! register themselves.
//!
//! The whole-node keys are parsed, checked and carried on the loaded [`PoolConfig`], which
//! the agent registry is built from and reads the keys of (see `WholeNodeConfig`). An
//! operator's `prepare_timeout = "20m"` is how long a whole-node request waits, pending.
//! The keys are accepted only for class
//! `whole-node`; `gpu-host` books a whole host (`BookAll`) and refuses them.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use js_agent_wire::{DEFAULT_GRACE_MS, DEFAULT_HEARTBEAT_INTERVAL_MS, limits};
use js_registry::{DEFAULT_LOST_RETENTION_MS, PoolConfig, WholeNodeConfig};
use js_types::{
    Admission, ClassId, Dims, ExecMode, MemoryPercent, ProviderId, ResourceClass, Resources, Shape,
};
use serde::Deserialize;
use tracing::warn;

use crate::config::parse_duration;
use crate::error::StartupError;

/// The most machines a pool may allow. It is the count at which the sums of the wire's
/// CPU and memory caps over all hosts still fit a `u64` (see `js_agent_wire::limits`).
pub(crate) const MAX_MACHINES: usize = 1 << 18;

/// The file, as written. Unknown keys are refused, so a typo is not a default.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct RawPool {
    name: String,
    class: String,
    // The most hosts the pool holds, from 1 to `MAX_MACHINES`. Absent, the pool has no machine
    // cap: it is bounded by what its hosts report, and a host whose certificate the server
    // trusts is admitted whatever the number of hosts. A whole-node class needs it.
    max_machines: Option<usize>,
    shape: RawShape,
    // The share of `shape.memory_bytes` the pool books, from 1 to 100; absent, 100
    // (`MemoryPercent::POOL_DEFAULT`).
    memory_schedulable_percent: Option<u64>,
    #[serde(default)]
    capabilities: BTreeMap<String, String>,
    heartbeat_interval: Option<String>,
    grace: Option<String>,
    lost_retention: Option<String>,
    // `container` or `sandbox-exec`: the mode the pool's hosts run jobs in. Absent, the
    // pool requires no host contract, as before.
    exec: Option<String>,
    // The whole-node class (design whole-node.md, section 6). Every key is optional.
    max_whole_node: Option<usize>,
    max_draining: Option<usize>,
    max_whole_node_per_consumer: Option<usize>,
    keep_for_ordinary: Option<usize>,
    allow_last_capable: Option<bool>,
    drain_after: Option<String>,
    drain_deadline: Option<String>,
    reserve_backoff: Option<String>,
    max_reserve_attempts: Option<u32>,
    prepare_timeout: Option<String>,
    max_replace: Option<u32>,
    regain_grace: Option<String>,
    // A class that books part of a host, served beside `class`.
    share_class: Option<String>,
    // Accepted and not read: a host is admitted by its certificate only. A file that still
    // names it starts, and the start says the key is ignored.
    join_token_file: Option<PathBuf>,
}

impl RawPool {
    /// Whether the file sets any whole-node key.
    fn sets_whole_node_keys(&self) -> bool {
        let set = [
            self.max_whole_node.is_some(),
            self.max_draining.is_some(),
            self.max_whole_node_per_consumer.is_some(),
            self.keep_for_ordinary.is_some(),
            self.allow_last_capable.is_some(),
            self.drain_after.is_some(),
            self.drain_deadline.is_some(),
            self.reserve_backoff.is_some(),
            self.max_reserve_attempts.is_some(),
            self.prepare_timeout.is_some(),
            self.max_replace.is_some(),
            self.regain_grace.is_some(),
        ];
        set.into_iter().any(|key| key)
    }
}

/// Why a pool of a whole-node class that leaves `max_machines` out is refused at load: its
/// `max_whole_node` defaults to the machine count and is checked against it.
pub(crate) const WHOLE_NEEDS_MACHINES: &str =
    "max_machines: required for a whole-node class, whose max_whole_node is counted from it";

/// Why a mixed pool (a class admitted `Book`) is refused at load.
pub(crate) const MIXED_UNSERVED: &str =
    "a mixed pool (a class that books part of a host) is not served by this server yet";

/// The `[shape]` table: what the pool books for a host that has not reported its own
/// capacity yet (every host that has is booked at what it reports), and the GPU class
/// every host's GPUs are held to.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct RawShape {
    cpu_millis: u64,
    memory_bytes: u64,
    #[serde(default)]
    gpus: u64,
    gpu_class: Option<String>,
    /// The scratch disk booked for a host that has not reported its own yet; a host that has
    /// is booked the disk it reports, and no hello is refused for reporting less. Zero or
    /// absent means the pool books no disk per job. A pool that names `scratch-quota` in its
    /// capabilities must set it above zero ([`PoolConfig::checked`]).
    #[serde(default)]
    disk_bytes: u64,
}

/// A pool file as read: the pool, and whether the file names `join_token_file`, a key that is
/// accepted and not read.
#[derive(Debug)]
pub(crate) struct PoolFile {
    pub(crate) pool: PoolConfig,
    /// Whether the file names `join_token_file`.
    pub(crate) names_join_token_file: bool,
    /// One warning for each deprecated key the file sets ([`deprecated_keys`]): each still
    /// loads and does nothing.
    pub(crate) deprecated: Vec<String>,
}

/// Reads the pool file at `path`.
pub(crate) fn read(path: &Path) -> Result<PoolFile, StartupError> {
    let flag = "--agent-pool-config";
    let text = std::fs::read_to_string(path)
        .map_err(|err| StartupError::new(flag, format!("{}: {err}", path.display())))?;
    let file = parse_file(&text, class)
        .map_err(|reason| StartupError::new(flag, format!("{}: {reason}", path.display())))?;
    if let Some(note) = surplus_warning(&file.pool) {
        warn!("{}: {note}", path.display());
    }
    for note in &file.deprecated {
        warn!("{}: {note}", path.display());
    }
    Ok(file)
}

/// The warning for each key of the whole-node class `raw` sets that is deprecated: it is
/// still parsed and checked, so an older pool file loads, and it does nothing.
fn deprecated_keys(raw: &RawPool) -> Vec<String> {
    let keys = [
        (
            "drain_after",
            raw.drain_after.is_some(),
            "a whole-node request reserves a host at once",
        ),
        (
            "max_reserve_attempts",
            raw.max_reserve_attempts.is_some(),
            "a reservation is never given up",
        ),
    ];
    keys.into_iter()
        .filter(|(_, set, _)| *set)
        .map(|(key, _, why)| format!("{key} is deprecated and does nothing: {why} (drop the key)"))
        .collect()
}

/// What to tell the operator when a dedicated pool allows fewer whole hosts than
/// machines: the surplus hosts would serve nothing.
fn surplus_warning(pool: &PoolConfig) -> Option<String> {
    let surplus = pool.whole_surplus();
    (surplus > 0).then(|| {
        format!("max_whole_node is below max_machines, so {surplus} host(s) of the pool will serve nothing")
    })
}

/// The pool a file's text describes, or what is wrong with it.
#[cfg(test)]
pub(crate) fn parse(text: &str) -> Result<PoolConfig, String> {
    parse_with(text, class)
}

/// [`parse`] with the class names read by `classes`, so a test can offer a class no
/// file can name today.
#[cfg(test)]
fn parse_with(
    text: &str,
    classes: fn(&str) -> Result<ResourceClass, String>,
) -> Result<PoolConfig, String> {
    parse_file(text, classes).map(|file| file.pool)
}

/// The pool a file's text describes, and whether it names `join_token_file`, the class names
/// read by `classes`.
fn parse_file(
    text: &str,
    classes: fn(&str) -> Result<ResourceClass, String>,
) -> Result<PoolFile, String> {
    let raw: RawPool = toml::from_str(text).map_err(|err| err.to_string())?;
    let names_join_token_file = raw.join_token_file.is_some();
    let deprecated = deprecated_keys(&raw);
    let pool = pool_of(raw, classes)?;
    Ok(PoolFile {
        pool,
        names_join_token_file,
        deprecated,
    })
}

/// The pool `raw` describes, its class read by `classes`.
fn pool_of(
    raw: RawPool,
    classes: fn(&str) -> Result<ResourceClass, String>,
) -> Result<PoolConfig, String> {
    let name = ProviderId::new(&raw.name).map_err(|err| format!("name: {err}"))?;
    let class = classes(&raw.class)?;
    let admission = class.admission().clone();
    let whole = whole_node(&raw, &admission)?;
    let machines = 1..=MAX_MACHINES;
    if raw
        .max_machines
        .is_some_and(|most| !machines.contains(&most))
    {
        return Err(format!("max_machines must be from 1 to {MAX_MACHINES}"));
    }
    let shape = &raw.shape;
    within("shape.cpu_millis", shape.cpu_millis, limits::MAX_CPU_MILLIS)?;
    within(
        "shape.memory_bytes",
        shape.memory_bytes,
        limits::MAX_MEMORY_BYTES,
    )?;
    within("shape.gpus", shape.gpus, limits::MAX_GPUS)?;
    let disk_bytes = shape.disk_bytes;
    within("shape.disk_bytes", disk_bytes, limits::MAX_DISK_BYTES)?;
    let resources = Resources::new(
        shape.cpu_millis,
        shape.memory_bytes,
        shape.gpus,
        raw.shape.gpu_class,
    )
    .map_err(|err| format!("shape: {err}"))?
    .with_disk_bytes(disk_bytes);
    capabilities_fit(&raw.capabilities)?;
    let interval = millis(
        "heartbeat_interval",
        raw.heartbeat_interval,
        DEFAULT_HEARTBEAT_INTERVAL_MS,
    )?;
    let grace = millis("grace", raw.grace, DEFAULT_GRACE_MS)?;
    let percent = match raw.memory_schedulable_percent {
        Some(percent) => MemoryPercent::new(percent).map_err(|err| err.to_string())?,
        None => MemoryPercent::POOL_DEFAULT,
    };
    let shape = Shape::new(resources, raw.capabilities);
    let pool = match raw.max_machines {
        Some(most) => PoolConfig::new(name, class, shape, most),
        None => PoolConfig::uncapped(name, class, shape),
    };
    let pool = pool
        .checked()
        .map_err(|err| format!("shape.disk_bytes: {err}"))?
        .with_memory_percent(percent)
        .with_timing(interval, grace)
        .map_err(|err| format!("heartbeat_interval and grace: {err}"))?;
    let retention = millis(
        "lost_retention",
        raw.lost_retention,
        DEFAULT_LOST_RETENTION_MS,
    )?;
    let pool = pool
        .with_lost_retention(retention)
        .map_err(|err| format!("lost_retention: {err}"))?;
    let pool = match whole {
        Some(whole) => pool.with_whole_node(whole).map_err(|err| err.to_string())?,
        None => pool,
    };
    let exec = raw.exec.as_deref().map(str::parse::<ExecMode>);
    let pool = match exec.transpose().map_err(|err| format!("exec: {err}"))? {
        Some(exec) => pool.with_exec(exec),
        None => pool,
    };
    let pool = match raw.share_class.as_deref() {
        Some(name) => pool
            .with_share_class(share_class(name).map_err(|err| format!("share_class: {err}"))?)
            .map_err(|err| format!("share_class: {err}"))?,
        None => pool,
    };
    match admission {
        Admission::Book(_) => Err(MIXED_UNSERVED.to_string()),
        _ => Ok(pool),
    }
}

/// The whole-node settings a file asks for: a `Whole` class takes the dedicated
/// defaults with the file's keys over them; a `Book` class (a mixed pool) takes them
/// only when `max_whole_node` is set; any other class takes none and refuses the keys.
fn whole_node(raw: &RawPool, admission: &Admission) -> Result<Option<WholeNodeConfig>, String> {
    let base = match (admission, raw.max_whole_node) {
        (Admission::Whole, _) => match raw.max_machines {
            Some(most) => WholeNodeConfig::dedicated(most),
            None => return Err(WHOLE_NEEDS_MACHINES.to_string()),
        },
        (Admission::Book(_), Some(most)) => WholeNodeConfig::mixed(most),
        (Admission::Book(_), None) => return Ok(None),
        (Admission::BookAll, _) => {
            return match raw.sets_whole_node_keys() {
                true => Err("whole-node keys need a whole-node class".to_string()),
                false => Ok(None),
            };
        }
    };
    let deadline = raw.drain_deadline.clone();
    Ok(Some(WholeNodeConfig {
        max_whole_node: raw.max_whole_node.unwrap_or(base.max_whole_node),
        max_draining: raw.max_draining.unwrap_or(base.max_draining),
        max_whole_node_per_consumer: raw.max_whole_node_per_consumer,
        keep_for_ordinary: raw.keep_for_ordinary.unwrap_or(base.keep_for_ordinary),
        allow_last_capable: raw.allow_last_capable.unwrap_or(base.allow_last_capable),
        drain_after_ms: millis_or_zero("drain_after", &raw.drain_after, base.drain_after_ms)?,
        drain_deadline_ms: deadline
            .map(|text| millis("drain_deadline", Some(text), 0))
            .transpose()?,
        reserve_backoff_ms: millis(
            "reserve_backoff",
            raw.reserve_backoff.clone(),
            base.reserve_backoff_ms,
        )?,
        // `drain_after` and `max_reserve_attempts` are deprecated and ignored: each is still
        // parsed and checked (a bad duration, and zero attempts, are refused) so a pool file
        // that sets it loads, but a request reserves at once and a reservation is never
        // given up, so nothing waits and nothing counts attempts ([`deprecated_keys`]).
        max_reserve_attempts: raw
            .max_reserve_attempts
            .unwrap_or(base.max_reserve_attempts),
        prepare_timeout_ms: millis(
            "prepare_timeout",
            raw.prepare_timeout.clone(),
            base.prepare_timeout_ms,
        )?,
        max_replace: raw.max_replace.unwrap_or(base.max_replace),
        regain_grace_ms: millis(
            "regain_grace",
            raw.regain_grace.clone(),
            base.regain_grace_ms,
        )?,
    }))
}

/// Like [`millis`], but `0` is a value: the setting is "none".
fn millis_or_zero(field: &str, text: &Option<String>, default: u64) -> Result<u64, String> {
    let zero = |text: &String| matches!(text.as_str(), "0" | "0s" | "0m" | "0h");
    match text.as_ref().is_some_and(zero) {
        true => Ok(0),
        false => millis(field, text.clone(), default),
    }
}

/// The class a name stands for: a shipped class (`whole-node`, or `gpu-host`, kept as
/// an alias), or a class that books a whole host and asks nothing of the request
/// beyond what the pool's shape offers.
fn class(name: &str) -> Result<ResourceClass, String> {
    let id = ClassId::new(name).map_err(|err| format!("class: {err}"))?;
    Ok(shipped_class(id))
}

/// The class a pool's `share_class` names: one that books part of a host, gated on no
/// dimension beyond what the host's room holds. A shipped class (`whole-node`, `gpu-host`)
/// keeps its meaning and is refused: served as a sharing class, its leases would lose the
/// whole host, the quiet gate and the reservation they are shipped with.
pub(crate) fn share_class(name: &str) -> Result<ResourceClass, String> {
    let id = ClassId::new(name).map_err(|err| err.to_string())?;
    let shipped = [ResourceClass::whole_node(), ResourceClass::gpu_host()];
    if shipped.iter().any(|class| *class.id() == id) {
        return Err(format!(
            "{name:?} is a shipped class that books a whole host"
        ));
    }
    Ok(ResourceClass::new(id, Admission::Book(Dims::new()), 0))
}

/// The class `id` names: a shipped class, else one that books a whole host (see [`class`]).
pub(crate) fn shipped_class(id: ClassId) -> ResourceClass {
    let shipped = [ResourceClass::whole_node(), ResourceClass::gpu_host()];
    let found = shipped.into_iter().find(|class| *class.id() == id);
    found.unwrap_or_else(|| ResourceClass::new(id, Admission::BookAll, 0))
}

/// Refuses a `value` above `max`: a floor no hello could meet (the wire refuses a hello
/// above its caps), so the pool would admit nobody.
fn within(field: &str, value: u64, max: u64) -> Result<(), String> {
    match value <= max {
        true => Ok(()),
        false => Err(format!("{field} is above the wire's cap of {max}")),
    }
}

/// Refuses capabilities no hello could report: more than the wire allows, or a key or
/// value longer than it allows.
pub(crate) fn capabilities_fit(capabilities: &BTreeMap<String, String>) -> Result<(), String> {
    let few = capabilities.len() <= limits::MAX_CAPABILITIES;
    let short = capabilities.iter().all(|(key, value)| {
        let key_fits = key.len() <= limits::MAX_CAPABILITY_KEY_LEN;
        let value_fits = value.len() <= limits::capability_value_max(key);
        key_fits & value_fits
    });
    match few & short {
        true => Ok(()),
        false => Err("capabilities hold more or longer entries than the wire allows".to_string()),
    }
}

/// A duration setting in milliseconds: `text` read as the flags read durations, else
/// `default`.
fn millis(field: &str, text: Option<String>, default: u64) -> Result<u64, String> {
    let Some(text) = text else {
        return Ok(default);
    };
    let parsed = parse_duration(&text).map_err(|err| format!("{field}: {err}"))?;
    // A parsed duration is a `u64` count of milliseconds, so the conversion cannot fail.
    Ok(u64::try_from(parsed.as_millis()).unwrap_or(u64::MAX))
}

#[cfg(test)]
#[path = "agent_pool_tests.rs"]
mod tests;
