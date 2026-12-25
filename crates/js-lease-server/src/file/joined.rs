//! The `joined` kind of `[[pool]]`: a fixed set of machines that run `js-agent` and join
//! by hand. The pool launches nothing, so it has no provider, no scaler, no spend caps and
//! no network mode; it books one shape for every host, and the hosts register with their
//! host certificates.
//!
//! ```toml
//! [[pool]]
//! kind  = "joined"
//! name  = "nodes"
//! class = "whole-node"
//! exec  = "container"                    # optional; absent or "none": no host contract
//! max_machines = 6                       # required; from 1 to 262144
//! join_token_file = "/etc/js/join-token" # optional; accepted, not read, noted at start
//! share_class = "share"                  # optional; leases that share a host, js-sched only
//! heartbeat_interval = "10s"             # optional
//! grace              = "1m"              # optional
//! lost_retention     = "24h"             # optional
//! prepare_timeout    = "20m"             # optional; class whole-node only; default 10m
//! shape = { cpu_millis = 16000, memory_bytes = 68719476736 }
//! capabilities = { os = "linux", arch = "x86_64" }   # optional; what every host offers
//! ```
//!
//! A lease request is matched against the pool's shape, `capabilities` included (the
//! registry books every host as that shape), and a host is admitted only if its hello
//! reports every capability of the pool with the same value. A request that requires
//! `os=linux` therefore finds a place on a joined pool only if the pool names `os`.
//!
//! Without `exec` (or with `exec = "none"`) the pool holds its hosts to no host contract: a
//! hello is admitted whatever runtime it reports, or none, and the hosts are booked with the
//! shape as it is given. A request that requires `exec` then finds no host in the pool,
//! unless `capabilities` names `exec`, which every hello must then report with that value.
//! With `exec` set, each hello must report a runtime of that mode (and the GPU toolkit when
//! the shape and the host both have GPUs), and the hosts are booked with `exec` among their
//! capabilities.
//!
//! `prepare_timeout` is how long a whole-node lease of the pool may take to become ready,
//! counted from its commit: the registry's `WholeNodeConfig::prepare_timeout_ms`, ten
//! minutes unless set. Only a pool of class `whole-node` prepares a host, so a pool of any
//! other class refuses the key. The pool's other whole-node settings are the dedicated
//! defaults and have no keys here.
//!
//! # Building one without the server's configuration file
//!
//! A program that embeds the server and keeps its own configuration builds the pool in
//! two steps, neither of which starts anything:
//!
//! 1. Fill a [`JoinedPool`] from its own settings (every field is public), or read one from
//!    a TOML table with [`JoinedPool::from_table`].
//! 2. Call [`JoinedPool::validate`], which checks every field and returns the registry's
//!    [`PoolConfig`] for the pool.
//!
//! `join_token_file` is accepted and not read: a host is admitted by its certificate only, and
//! a pool that names it starts with a line saying it is ignored.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

use js_agent_wire::{DEFAULT_GRACE_MS, DEFAULT_HEARTBEAT_INTERVAL_MS, limits};
use js_registry::{DEFAULT_LOST_RETENTION_MS, PoolConfig, WholeNodeConfig};
use js_types::{
    ClassId, ExecMode, MEMORY_PERCENT_KEY, MemoryPercent, ProviderId, Resources, Shape,
};

use super::platform::PATH_GRACE;
use super::{Pool, Read, Registering, Section, registry_pool};
use crate::agent_pool::{MAX_MACHINES, capabilities_fit, share_class, shipped_class};
use crate::config::retired;
use crate::error::StartupError;

pub(super) const KEYS: &[&str] = &[
    "kind",
    "name",
    "class",
    "shape",
    "capabilities",
    "exec",
    "max_machines",
    MEMORY_PERCENT_KEY,
    "heartbeat_interval",
    "grace",
    "lost_retention",
    "join_token_file",
    "share_class",
    "prepare_timeout",
];

pub(super) const SHAPE_KEYS: &[&str] = &["cpu_millis", "memory_bytes", "gpus", "gpu_class"];

/// The keys of a pool that launches, which a joined pool refuses.
const LAUNCHING: &[&str] = &[
    "launch",
    "provider",
    "network",
    "max_instances",
    "max_spend_per_hour",
    "max_spend_per_day",
    "idle",
    "max_age",
    "min_host_lifetime",
    "boot_timeout",
    "boot_fail_cooldown_max",
    "boot_fail_trip_after",
    "boot_fail_reset_after",
];

const LAUNCHES_NOTHING: &str =
    "a joined pool launches nothing: its machines are started by hand and join with js-agent";

const ID_RULE: &str = "must be 1 to 63 characters of [a-z0-9._-]";

const PREPARES_NOTHING: &str =
    "needs class whole-node: a pool of any other class prepares no host for a lease";

/// A pool of hand-joined agents, as the configuration describes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinedPool {
    /// The pool's name: what a host names as `pool` in its hello.
    pub name: String,
    /// The pool's class, such as `whole-node`.
    pub class: String,
    /// The most machines the pool admits.
    pub max_machines: usize,
    /// The CPU every host books, in thousandths of a core.
    pub cpu_millis: u64,
    /// The memory every host books, in bytes, before `memory_percent` cuts it.
    pub memory_bytes: u64,
    /// The share of `memory_bytes` the pool books (`memory_schedulable_percent`); 100 unless
    /// set ([`MemoryPercent::POOL_DEFAULT`]).
    pub memory_percent: MemoryPercent,
    /// The GPUs every host books.
    pub gpus: u64,
    /// The class of those GPUs; present exactly when `gpus` is above zero.
    pub gpu_class: Option<String>,
    /// What every host offers besides its size: the capabilities a lease request is
    /// matched against, which each host's hello must report with the same values.
    pub capabilities: BTreeMap<String, String>,
    /// The execution mode the hosts must report, or `None` for no host contract.
    pub exec: Option<ExecMode>,
    /// How often a host heartbeats.
    pub heartbeat_interval: Duration,
    /// How long a silent host stays registered before it is lost.
    pub grace: Duration,
    /// How long a lost host that holds no lease is remembered.
    pub lost_retention: Duration,
    /// The retired file of a shared pool token: accepted and not read.
    pub join_token_file: Option<PathBuf>,
    /// A class that books part of a host, served beside `class` so that its leases share a
    /// host with room, when the pool has one.
    pub share_class: Option<String>,
    /// How long a whole-node lease may take to become ready, counted from its commit, when
    /// the pool sets it; `None` is the registry's default of ten minutes. Only a pool of
    /// class `whole-node` takes it.
    pub prepare_timeout: Option<Duration>,
}

impl JoinedPool {
    /// Reads the pool from the table of one `[[pool]]`. It reads and checks the types of
    /// the keys and refuses the keys of a pool that launches, naming the key; the values
    /// themselves are checked by [`JoinedPool::validate`], which this calls.
    ///
    /// # Errors
    ///
    /// [`StartupError`] naming the pool and the field at fault.
    pub fn from_table(table: toml::Table) -> Result<Self, StartupError> {
        let head = match table.get("name").and_then(toml::Value::as_str) {
            Some(name) if ProviderId::new(name).is_ok() => format!("pool {name:?}: "),
            _ => "pool: ".to_owned(),
        };
        let mut s = Section::open(table, head);
        match s.string("kind")?.as_deref() {
            None | Some("joined") => {}
            Some(_) => {
                let reason =
                    "must be \"joined\"; a pool that launches names its kind under provider";
                return Err(s.fail("kind", reason));
            }
        }
        for key in LAUNCHING {
            if s.map.contains_key(*key) {
                return Err(s.fail(key, LAUNCHES_NOTHING));
            }
        }
        s.only(KEYS)?;
        let name = s.required_string("name")?;
        let class = s.required_string("class")?;
        let shape = match s.table("shape")? {
            Some(shape) => shape,
            None => return Err(s.fail("shape", "required")),
        };
        let mut sh = Section::open(shape, format!("{}shape.", s.head));
        sh.only(SHAPE_KEYS)?;
        let cpu_millis = needed(&mut sh, "cpu_millis")?;
        let memory_bytes = needed(&mut sh, "memory_bytes")?;
        let gpus = sh.integer("gpus")?.unwrap_or(0);
        let gpu_class = sh.string("gpu_class")?;
        let capabilities = capabilities_of(&mut s)?;
        let max_machines = match s.integer("max_machines")? {
            Some(most) => usize::try_from(most).unwrap_or(usize::MAX),
            None => return Err(s.fail("max_machines", "required")),
        };
        let memory_percent = s.memory_percent()?.unwrap_or_default();
        let exec = match s.string("exec")?.as_deref() {
            None | Some("none") => None,
            Some(other) => match other.parse::<ExecMode>() {
                Ok(mode) => Some(mode),
                Err(_) => return Err(s.fail("exec", "must be container, sandbox-exec or none")),
            },
        };
        let pool = Self {
            name,
            class,
            max_machines,
            cpu_millis,
            memory_bytes,
            memory_percent,
            gpus,
            gpu_class,
            capabilities,
            exec,
            heartbeat_interval: s.duration_or(
                "heartbeat_interval",
                Duration::from_millis(DEFAULT_HEARTBEAT_INTERVAL_MS),
            )?,
            grace: s.duration_or("grace", Duration::from_millis(DEFAULT_GRACE_MS))?,
            lost_retention: s.duration_or(
                "lost_retention",
                Duration::from_millis(DEFAULT_LOST_RETENTION_MS),
            )?,
            join_token_file: s.path("join_token_file")?,
            share_class: s.string("share_class")?,
            prepare_timeout: s.duration("prepare_timeout")?,
        };
        pool.validate()?;
        Ok(pool)
    }

    /// Checks every field and builds the registry's pool: the booked shape, the host
    /// contract, the timing, and the dedicated settings of a whole-node class with the
    /// pool's `prepare_timeout`. Nothing is read from disk.
    ///
    /// # Errors
    ///
    /// [`StartupError`] naming the pool and the field at fault.
    pub fn validate(&self) -> Result<PoolConfig, StartupError> {
        let place = Section::open(toml::Table::new(), format!("pool {:?}: ", self.name));
        let id = match ProviderId::new(&self.name) {
            Ok(id) => id,
            Err(_) => return Err(place.fail("name", ID_RULE)),
        };
        let class = match ClassId::new(&self.class) {
            Ok(class) => shipped_class(class),
            Err(_) => return Err(place.fail("class", ID_RULE)),
        };
        if !(1..=MAX_MACHINES).contains(&self.max_machines) {
            let reason = format!("must be from 1 to {MAX_MACHINES}");
            return Err(place.fail("max_machines", &reason));
        }
        let caps = [
            ("cpu_millis", self.cpu_millis, limits::MAX_CPU_MILLIS),
            ("memory_bytes", self.memory_bytes, limits::MAX_MEMORY_BYTES),
            ("gpus", self.gpus, limits::MAX_GPUS),
        ];
        for (field, value, max) in caps {
            if value > max {
                let reason = format!("is above the wire's cap of {max}");
                return Err(place.fail(&format!("shape.{field}"), &reason));
            }
        }
        let booked = Resources::new(
            self.cpu_millis,
            self.memory_bytes,
            self.gpus,
            self.gpu_class.clone(),
        );
        let booked = match booked {
            Ok(booked) => booked,
            Err(err) => return Err(place.fail("shape", &err.to_string())),
        };
        if let Err(reason) = capabilities_fit(&self.capabilities) {
            return Err(place.fail("capabilities", &reason));
        }
        let shape = Shape::new(booked, self.capabilities.clone());
        let pool = registry_pool(
            &place,
            (id, &class, shape, self.max_machines),
            self.exec,
            self.memory_percent,
            PATH_GRACE,
        )?;
        let pool = match &self.share_class {
            Some(name) => match share_class(name) {
                Ok(share) => pool.with_share_class(share).map_err(|err| err.to_string()),
                Err(err) => Err(err),
            },
            None => Ok(pool),
        };
        let pool = pool.map_err(|reason| place.fail("share_class", &reason))?;
        let pool = match self.prepare_timeout {
            Some(timeout) => with_prepare_timeout(pool, timeout)
                .map_err(|reason| place.fail("prepare_timeout", &reason))?,
            None => pool,
        };
        let pool = match pool.with_timing(millis(self.heartbeat_interval), millis(self.grace)) {
            Ok(pool) => pool,
            Err(err) => return Err(place.fail("grace", &format!("with heartbeat_interval: {err}"))),
        };
        match pool.with_lost_retention(millis(self.lost_retention)) {
            Ok(pool) => Ok(pool),
            Err(err) => Err(place.fail("lost_retention", &err.to_string())),
        }
    }
}

fn millis(span: Duration) -> u64 {
    u64::try_from(span.as_millis()).unwrap_or(u64::MAX)
}

/// `pool` with its whole-node settings' prepare timeout set to `timeout`, which needs a
/// pool that has whole-node settings and a timeout of at least a millisecond.
fn with_prepare_timeout(pool: PoolConfig, timeout: Duration) -> Result<PoolConfig, String> {
    let Some(whole) = pool.whole_node().cloned() else {
        return Err(PREPARES_NOTHING.to_owned());
    };
    let whole = WholeNodeConfig {
        prepare_timeout_ms: millis(timeout),
        ..whole
    };
    pool.with_whole_node(whole).map_err(|err| err.to_string())
}

/// The `capabilities` table: text values, as the agent pool file's `[capabilities]`.
fn capabilities_of(s: &mut Section) -> Result<BTreeMap<String, String>, StartupError> {
    let Some(table) = s.table("capabilities")? else {
        return Ok(BTreeMap::new());
    };
    let mut found = BTreeMap::new();
    for (key, value) in table {
        match value {
            toml::Value::String(text) => {
                found.insert(key, text);
            }
            _ => return Err(s.fail(&format!("capabilities.{key}"), "must be a string")),
        }
    }
    Ok(found)
}

/// The integer `key` of the shape, which the shape must give.
fn needed(sh: &mut Section, key: &str) -> Result<u64, StartupError> {
    match sh.integer(key)? {
        Some(value) => Ok(value),
        None => Err(sh.fail(key, "required")),
    }
}

/// Reads the `[[pool]]` table of a joined pool for the file: the pool, and a line for the start
/// when it names `join_token_file`, which is not read. The pool registers agents and launches
/// nothing.
pub(super) fn read(table: toml::Table) -> Result<Read, StartupError> {
    let joined = JoinedPool::from_table(table)?;
    let pool = joined.validate()?;
    let place = format!("pool {:?}: join_token_file", joined.name);
    let ignored = joined
        .join_token_file
        .iter()
        .map(|_| retired::ignored(&place));
    let registering = Registering {
        plan: None,
        pool,
        job_limits: crate::job_expiry::JobLimits::default(),
    };
    Ok(Read {
        ignored: ignored.collect(),
        name: joined.name,
        pool: Pool::Elastic(Box::new(registering)),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table(text: &str) -> toml::Table {
        text.parse().unwrap()
    }

    const MINIMAL: &str = "name = \"nodes\"\nclass = \"whole-node\"\n\
                           shape = { cpu_millis = 4000, memory_bytes = 8589934592 }\n";

    /// [`MINIMAL`] with `extra` before it, and a machine count unless `extra` gives one.
    fn with(extra: &str) -> toml::Table {
        let count = match extra.contains("max_machines") {
            true => "",
            false => "max_machines = 3\n",
        };
        table(&format!("{extra}\n{MINIMAL}{count}"))
    }

    fn refused(table: toml::Table) -> String {
        JoinedPool::from_table(table).unwrap_err().to_string()
    }

    /// The smallest joined pool parses with the wire's timing and no contract; a full one carries every field through to the registry's pool. It
    /// catches a key that is read and dropped and a default that drifts from the wire's.
    #[test]
    fn a_joined_pool_parses_with_defaults_and_with_every_field() {
        let small = JoinedPool::from_table(with("kind = \"joined\"")).unwrap();
        assert_eq!(small.max_machines, 3);
        assert_eq!(small.exec, None);
        assert!(small.capabilities.is_empty());
        assert_eq!(small.grace, Duration::from_millis(DEFAULT_GRACE_MS));
        assert_eq!(small.join_token_file, None);
        let full = JoinedPool::from_table(table(
            "name = \"gpus\"\nclass = \"gpu-host\"\nexec = \"container\"\nmax_machines = 6\n\
             heartbeat_interval = \"10s\"\ngrace = \"1m\"\nlost_retention = \"2h\"\n\
             join_token_file = \"/etc/js/token\"\n\
             capabilities = { os = \"linux\", arch = \"x86_64\" }\n\
             shape = { cpu_millis = 8000, memory_bytes = 1024, gpus = 2, gpu_class = \"nvidia-a100\" }\n",
        ))
        .unwrap();
        assert_eq!(full.max_machines, 6);
        assert_eq!(full.capabilities.len(), 2);
        assert_eq!(full.capabilities["os"], "linux");
        let mut bare = full.clone();
        bare.capabilities.clear();
        assert_ne!(full.validate().unwrap(), bare.validate().unwrap());
        assert_eq!(full.exec, Some(ExecMode::Container));
        assert_eq!(full.gpus, 2);
        assert_eq!(full.gpu_class.as_deref(), Some("nvidia-a100"));
        assert_eq!(full.heartbeat_interval, Duration::from_secs(10));
        assert_eq!(full.grace, Duration::from_secs(60));
        assert_eq!(full.lost_retention, Duration::from_secs(7200));
        assert_eq!(full.join_token_file, Some(PathBuf::from("/etc/js/token")));
        assert_ne!(full.validate().unwrap(), small.validate().unwrap());
        let none = JoinedPool::from_table(with("exec = \"none\"")).unwrap();
        assert_eq!(none.exec, None);
    }

    /// A joined pool of the file that names `join_token_file` is read whatever the path is (a
    /// path nothing could read is not looked at) and leaves one line for the start naming the
    /// pool and the key; one that does not name it leaves none.
    #[test]
    fn a_retired_join_token_file_is_noted_and_never_read() {
        let named = read(with(
            "kind = \"joined\"\njoin_token_file = \"/nowhere/at/all\"",
        ))
        .unwrap();
        assert_eq!(
            named.ignored,
            [
                "pool \"nodes\": join_token_file is ignored: agents are admitted by host certificate only (drop it)"
            ]
        );
        let plain = read(with("kind = \"joined\"")).unwrap();
        assert!(plain.ignored.is_empty());
    }

    /// The registry's pool that [`MINIMAL`] builds, as `PoolConfig`'s own builders make it:
    /// the shape, the whole-node class with the dedicated settings and the platform's path
    /// grace, the wire's timing and the default retention.
    fn minimal_registry_pool(whole: WholeNodeConfig) -> PoolConfig {
        let booked = Resources::new(4000, 8_589_934_592, 0, None).unwrap();
        let id = ProviderId::new("nodes").unwrap();
        let class = js_types::ResourceClass::whole_node();
        PoolConfig::new(id, class, Shape::new(booked, BTreeMap::new()), 3)
            .with_memory_percent(MemoryPercent::POOL_DEFAULT)
            .with_whole_node(whole)
            .unwrap()
            .with_timing(DEFAULT_HEARTBEAT_INTERVAL_MS, DEFAULT_GRACE_MS)
            .unwrap()
            .with_lost_retention(DEFAULT_LOST_RETENTION_MS)
            .unwrap()
    }

    /// The whole-node settings [`MINIMAL`]'s pool gets unless it sets `prepare_timeout`.
    fn dedicated() -> WholeNodeConfig {
        WholeNodeConfig {
            regain_grace_ms: millis(PATH_GRACE),
            ..WholeNodeConfig::dedicated(Some(3))
        }
    }

    /// Asserts the whole registry pool `validate()` builds for a joined whole-node pool, by
    /// equality: its whole-node settings (every host may be whole, none kept for ordinary
    /// work, the path grace, the ten-minute prepare timeout) and its timing (the wire's
    /// heartbeat and grace, the default retention). It catches a field of the registry's
    /// pool that drifts from what the table says while `validate()` still succeeds.
    #[test]
    fn validate_builds_the_whole_registry_pool_of_a_joined_pool() {
        let pool = JoinedPool::from_table(with("")).unwrap();
        assert_eq!(pool.prepare_timeout, None);
        let built = pool.validate().unwrap();
        assert_eq!(built, minimal_registry_pool(dedicated()));
        let whole = built.whole_node().unwrap();
        assert_eq!(whole.max_whole_node, Some(3));
        assert_eq!(whole.keep_for_ordinary, 0);
        assert_eq!(whole.prepare_timeout_ms, 600_000);
        assert_eq!(whole.regain_grace_ms, millis(PATH_GRACE));
        let timed = JoinedPool::from_table(with(
            "heartbeat_interval = \"10s\"\ngrace = \"1m\"\nlost_retention = \"2h\"",
        ))
        .unwrap();
        let expected = minimal_registry_pool(dedicated())
            .with_timing(10_000, 60_000)
            .unwrap()
            .with_lost_retention(7_200_000)
            .unwrap();
        assert_eq!(timed.validate().unwrap(), expected);
    }

    /// Asserts that `prepare_timeout` on a whole-node joined pool reaches the registry's
    /// whole-node settings and changes nothing else, by equality with the pool built by
    /// hand. It catches the key refused as unknown, read and dropped, or the ten minutes
    /// kept whatever the pool says.
    #[test]
    fn the_prepare_timeout_reaches_the_whole_node_settings() {
        let pool = JoinedPool::from_table(with("prepare_timeout = \"20m\"")).unwrap();
        assert_eq!(pool.prepare_timeout, Some(Duration::from_secs(1200)));
        let expected = minimal_registry_pool(WholeNodeConfig {
            prepare_timeout_ms: 1_200_000,
            ..dedicated()
        });
        assert_eq!(pool.validate().unwrap(), expected);
    }

    /// Asserts the refusals of `prepare_timeout`, each naming the pool and the key: on a
    /// class that prepares no host (`gpu-host`, and a class of the operator's own), a zero
    /// or a word in the table, and a timeout under a millisecond in a pool built by hand.
    /// It catches a key a pool takes but never uses, and a timeout that rounds to zero and
    /// so ends every prepare at once.
    #[test]
    fn a_prepare_timeout_is_refused_off_a_whole_node_class_or_below_a_millisecond() {
        for class in ["gpu-host", "box"] {
            let text = toml::to_string(&with("prepare_timeout = \"20m\""))
                .unwrap()
                .replace("whole-node", class);
            assert_eq!(
                refused(table(&text)),
                format!("pool \"nodes\": prepare_timeout: {PREPARES_NOTHING}"),
                "{class}"
            );
        }
        for value in ["\"0\"", "\"soon\""] {
            assert_eq!(
                refused(with(&format!("prepare_timeout = {value}"))),
                "pool \"nodes\": prepare_timeout: must be a positive duration such as 600s, 10m or 1h",
                "{value}"
            );
        }
        let mut pool = JoinedPool::from_table(with("")).unwrap();
        pool.prepare_timeout = Some(Duration::from_micros(999));
        assert_eq!(
            pool.validate().unwrap_err().to_string(),
            "pool \"nodes\": prepare_timeout: prepare_timeout must be at least 1"
        );
    }

    /// `memory_schedulable_percent` on a joined pool is read into `memory_percent` (100 when
    /// absent, [`MemoryPercent::POOL_DEFAULT`]) and reaches the registry's pool, and a value
    /// outside 1 to 100 is refused naming the key. It catches a key that is refused as
    /// unknown, one that is read and dropped, and a joined pool that books the default
    /// regardless.
    #[test]
    fn the_memory_percent_is_read_and_reaches_the_registry_pool() {
        let whole = JoinedPool::from_table(with("")).unwrap();
        assert_eq!(whole.memory_percent, MemoryPercent::POOL_DEFAULT);
        let booked = whole.validate().unwrap();
        assert_eq!(booked.memory_percent(), MemoryPercent::POOL_DEFAULT);
        let cut = JoinedPool::from_table(with("memory_schedulable_percent = 80")).unwrap();
        let eighty = MemoryPercent::new(80).unwrap();
        assert_eq!(cut.memory_percent, eighty);
        assert_eq!(cut.validate().unwrap().memory_percent(), eighty);
        for value in ["0", "101"] {
            let said = refused(with(&format!("memory_schedulable_percent = {value}")));
            assert_eq!(
                said,
                "pool \"nodes\": memory_schedulable_percent: must be from 1 to 100"
            );
        }
    }

    /// A caller that builds the struct from its own settings gets the same checks: the
    /// registry's pool for a good one, a refusal naming the field for a bad one. It
    /// catches a check that lives only in the table reader.
    #[test]
    fn a_pool_built_by_hand_is_validated() {
        let mut pool = JoinedPool::from_table(with("")).unwrap();
        assert!(pool.validate().is_ok());
        pool.max_machines = 0;
        let said = pool.validate().unwrap_err().to_string();
        assert_eq!(
            said,
            format!("pool \"nodes\": max_machines: must be from 1 to {MAX_MACHINES}")
        );
        pool.max_machines = 1;
        let long = "k".repeat(limits::MAX_CAPABILITY_KEY_LEN + 1);
        pool.capabilities.insert(long, "v".to_owned());
        let said = pool.validate().unwrap_err().to_string();
        assert!(said.starts_with("pool \"nodes\": capabilities: "), "{said}");
    }

    /// Each key of a pool that launches is refused by name with the reason that the pool
    /// launches nothing, and a kind other than joined is refused on `kind`. It catches a
    /// joined pool that accepts a spend cap or a network it would never use.
    #[test]
    fn the_keys_of_a_launching_pool_are_refused_by_name() {
        let launching = [
            ("launch", "\"plan\""),
            ("provider", "{ kind = \"static\" }"),
            ("network", "{ kind = \"default\" }"),
            ("max_instances", "4"),
            ("max_spend_per_hour", "\"1.00\""),
            ("max_spend_per_day", "\"2.00\""),
            ("idle", "\"10m\""),
            ("max_age", "\"6h\""),
            ("min_host_lifetime", "\"15m\""),
            ("boot_timeout", "\"5m\""),
            ("boot_fail_cooldown_max", "\"1h\""),
            ("boot_fail_trip_after", "3"),
            ("boot_fail_reset_after", "\"5m\""),
        ];
        for (key, value) in launching {
            let said = refused(with(&format!("{key} = {value}")));
            assert_eq!(said, format!("pool \"nodes\": {key}: {LAUNCHES_NOTHING}"));
        }
        let said = refused(with("kind = \"lambdalabs\""));
        assert!(
            said.starts_with("pool \"nodes\": kind: must be \"joined\""),
            "{said}"
        );
    }

    /// Every other mistake is refused naming the pool and the field, a missing
    /// `max_machines` among them. It catches a field that is checked by nobody, a count
    /// that defaults to the wire's cap, and a message that loses the pool.
    #[test]
    fn a_bad_field_is_refused_naming_it() {
        let cases = [
            ("bogus = 1\n", "pool \"nodes\": bogus: unknown field"),
            ("exec = \"vm\"\n", "pool \"nodes\": exec: must be"),
            (
                "max_machines = 0\n",
                "pool \"nodes\": max_machines: must be from 1",
            ),
            (
                "grace = \"15s\"\nheartbeat_interval = \"10s\"\n",
                "pool \"nodes\": grace: with heartbeat_interval",
            ),
            (
                "lost_retention = \"1s\"\n",
                "pool \"nodes\": lost_retention:",
            ),
            (
                "heartbeat_interval = \"soon\"\n",
                "pool \"nodes\": heartbeat_interval: must be a positive duration",
            ),
            ("kind = 3\n", "pool \"nodes\": kind: must be a string"),
            (
                "capabilities = { os = 1 }\n",
                "pool \"nodes\": capabilities.os: must be a string",
            ),
            (
                "capabilities = \"linux\"\n",
                "pool \"nodes\": capabilities: must be a table",
            ),
        ];
        for (extra, said) in cases {
            let got = refused(with(extra));
            assert!(got.starts_with(said), "{extra}: {got}");
        }
        let broken = [
            (
                "name = \"nodes\"\nclass = \"c\"\n",
                "shape = { cpu_millis = 1, memory_bytes = 1 }\n",
                "pool \"nodes\": max_machines: required",
            ),
            (
                "name = \"Nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 1 }\n",
                "pool \"Nodes\": name: must be 1 to 63",
            ),
            (
                "name = \"nodes\"\nclass = \"X\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 1 }\n",
                "pool \"nodes\": class: must be 1 to 63",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "",
                "pool \"nodes\": shape: required",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { memory_bytes = 1 }\n",
                "pool \"nodes\": shape.cpu_millis: required",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1 }\n",
                "pool \"nodes\": shape.memory_bytes: required",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 4294967297, memory_bytes = 1 }\n",
                "pool \"nodes\": shape.cpu_millis: is above",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 35184372088833 }\n",
                "pool \"nodes\": shape.memory_bytes: is above",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 1, gpus = 257, gpu_class = \"g\" }\n",
                "pool \"nodes\": shape.gpus: is above",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 1, gpus = 1 }\n",
                "pool \"nodes\": shape:",
            ),
            (
                "name = \"nodes\"\nclass = \"c\"\nmax_machines = 3\n",
                "shape = { cpu_millis = 1, memory_bytes = 1, cores = 1 }\n",
                "pool \"nodes\": shape.cores: unknown field",
            ),
        ];
        for (head, tail, said) in broken {
            let got = refused(table(&format!("{head}{tail}")));
            assert!(got.starts_with(said), "{head}{tail}: {got}");
        }
    }

    /// A joined pool's `share_class` is carried to the registry's pool as a class that
    /// books part of a host; one with the pool's own name is refused naming the pool and
    /// the key. It catches the key read and dropped on the way to the registry.
    #[test]
    fn a_joined_pools_share_class_reaches_the_registry() {
        let pool = JoinedPool::from_table(with("share_class = \"share\"")).unwrap();
        assert_eq!(pool.share_class.as_deref(), Some("share"));
        let built = pool.validate().unwrap();
        assert_eq!(built.share_class().unwrap().id().as_str(), "share");
        let own = with("share_class = \"box\"");
        let own = refused(table(
            &toml::to_string(&own).unwrap().replace("whole-node", "box"),
        ));
        assert_eq!(
            own,
            "pool \"nodes\": share_class: must name a class that books part of a host, other than the pool's class"
        );
        let bad = refused(with("share_class = \"Not An Id\""));
        assert!(bad.starts_with("pool \"nodes\": share_class: "), "{bad}");
        let gpu = refused(with("share_class = \"gpu-host\""));
        assert_eq!(
            gpu,
            "pool \"nodes\": share_class: \"gpu-host\" is a shipped class that books a whole host"
        );
    }
}
