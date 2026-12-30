//! `--placement` and `server.placement`, kept for one release so that a command line or
//! file that names `js-sched` still starts: `js-sched` is the only placement, the value
//! is a no-op that leaves a warning, and `registry` is refused. Also the check of the pool
//! the engine places on, and the placer the registry is given.

use std::sync::Arc;

use clap::ValueEnum;
use js_registry::PoolConfig;
use js_sched::MemoryPercent;
use js_sched_placer::sizes::{ColdCpuOn, ColdMemoryOn, ColdSize, Curves, ProfileBudget};

use super::backfill::BackfillSetting;
use super::{Config, CpuSlack, CurveSetting, PackLimit, Tunings};
use crate::clock::SharedClock;
use crate::error::StartupError;
use crate::file::{AgentKeys, Registering};
use crate::sched::engine::Settings;
use crate::sched::map;
use crate::sched::place::SchedPlacer;

/// The values `--placement` and `server.placement` still parse. Neither chooses anything:
/// `js-sched` places every lease on a registered host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum Placement {
    /// Removed: the registry's own first-free placement. Refused at start, naming the
    /// flag or key. Parsed only so that the refusal says why.
    #[value(hide = true)]
    Registry,
    /// The placement engine, the only one: accepted and ignored, with a warning that the
    /// flag or key is deprecated.
    JsSched,
}

impl Placement {
    /// What a `given` value of `place` (`--placement`, or the key `server.placement`)
    /// leaves: nothing when it is absent, the warning that `js-sched` is deprecated, or
    /// the refusal of `registry`. Each names the flag or the key to drop.
    pub(crate) fn given(given: Option<Self>, place: &str) -> Result<Option<String>, StartupError> {
        let drop = if place.starts_with("--") {
            "flag"
        } else {
            "key"
        };
        match given {
            None => Ok(None),
            Some(Self::JsSched) => Ok(Some(format!(
                "{place} is deprecated and does nothing: js-sched is the only placement (drop the {drop})"
            ))),
            Some(Self::Registry) => Err(StartupError::at(
                place,
                format!(
                    "the registry placement mode was removed; js-sched is the only placement (drop the {drop})"
                ),
            )),
        }
    }
}

/// Refuses a pool whose shape the placement engine cannot take as a node (a shape with no
/// `arch`): no lease could be placed on it. A pool that places each host by what its hello
/// reported ([`PoolConfig::placing_by_hello`], an elastic pool) is not refused for its
/// shape: its hosts are nodes by the `arch` they report. `place` names the pool's flag or
/// file.
pub(crate) fn check_pool(pool: &PoolConfig, place: &str) -> Result<(), StartupError> {
    if pool.places_by_hello() {
        return Ok(());
    }
    map::host(pool.shape()).map(|_| ()).map_err(|err| {
        let reason = format!(
            "the pool's shape cannot be taken as a node by the scheduler ({err}); \
             give the pool capabilities with an arch"
        );
        StartupError::at(place, reason)
    })
}

/// `pool` as the registry books it, and the share of each host's memory the placement
/// engine books: the registry books each host's whole memory
/// ([`PoolConfig::booking_whole_memory`]; the percent still decides what fits the pool,
/// and the hosts still report it), and the engine is given the pool's percent. The pool
/// holds a percent from 1 to 100 only (its parse refuses any other), so every percent the
/// engine is given is one js-sched takes.
pub(crate) fn split(pool: PoolConfig) -> (PoolConfig, MemoryPercent) {
    let percent = MemoryPercent::clamped(u32::from(pool.memory_percent().get()));
    (pool.booking_whole_memory(), percent)
}

/// The operator's load settings of the placement engine: how far above a host's cores it
/// may be charged, how full a host is packed before the least full one is chosen, and the
/// scoring settings of [`Tunings`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct LoadSetting {
    /// `--cpu-slack`.
    pub(crate) cpu_slack: CpuSlack,
    /// `--pack-limit`.
    pub(crate) pack_limit: PackLimit,
    /// `--score-balance`, `--score-slack-tolerance-ppm` and `--key-share-percent`, each as
    /// given or `None`.
    pub(crate) tunings: Tunings,
}

impl LoadSetting {
    /// The settings the `[server]` table gives, each absent one the engine's default.
    pub(crate) fn of_file(keys: &AgentKeys) -> Self {
        Self {
            cpu_slack: keys.cpu_slack().unwrap_or_default(),
            pack_limit: keys.pack_limit().unwrap_or_default(),
            tunings: keys.tunings(),
        }
    }

    /// js-sched's load settings with the values given and every other setting at its
    /// default.
    fn load_config(self) -> js_sched::LoadConfig {
        let load = self.pack_limit.apply(self.cpu_slack.load_config());
        self.tunings.apply(load)
    }
}

impl Config {
    /// The CPU slack of the placement engine (`--cpu-slack`, or `server.cpu_slack`): the
    /// value given, or the engine's default, 1.1x.
    pub fn cpu_slack(&self) -> CpuSlack {
        self.agents.load.cpu_slack
    }

    /// The pack limit of the placement engine (`--pack-limit`, or `server.pack_limit`): the
    /// value given, or the engine's default, 0.5.
    pub fn pack_limit(&self) -> PackLimit {
        self.agents.load.pack_limit
    }

    /// The scoring settings of the placement engine (`--score-balance`,
    /// `--score-slack-tolerance-ppm` and `--key-share-percent`, or their keys of `[server]`):
    /// each value given, `None` for each left to the engine's default.
    pub fn tunings(&self) -> Tunings {
        self.agents.load.tunings
    }
}

/// The placer the registry takes: its one engine is built with `load` (the CPU slack and
/// the pack limit), the share
/// `memory` of each host's memory, the `cold` size of a job class with no estimate (and
/// `cold_on`, the cold memory and the cold CPU of the jobs of each operating system the server
/// names), the `curves` mode (`--placement-curves`) and its hosts, the budget `profiles` of the
/// class profiles (a share of the server's memory limit, `crate::memory_limit`), and
/// `backfill`: whether work may backfill a host a whole-node request has set aside, up to
/// which wall time and with which margin ([`BackfillSetting::engine`]). `clock` is the
/// registry's.
pub(crate) fn placer(
    backfill: BackfillSetting,
    load: LoadSetting,
    (memory, cold, curves): (MemoryPercent, ColdSize, CurveSetting),
    (cold_on, profiles): (ColdOn, ProfileBudget),
    clock: &SharedClock,
) -> Arc<SchedPlacer> {
    let settings = settings_of(backfill, load, (memory, cold, curves.mode));
    let placer = SchedPlacer::new(settings, clock.clone());
    Arc::new(
        placer
            .with_cold_memory_on(cold_on.memory)
            .with_cold_cpu_on(cold_on.cpu)
            .with_curve_settings(curves.settings)
            .with_profile_budget(profiles),
    )
}

/// The cold memory and the cold CPU the server sets for the jobs of each operating system it
/// names, in place of its cold size's.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct ColdOn {
    /// `--cold-memory-bytes-on`, `server.cold_memory_bytes_on`.
    pub(crate) memory: ColdMemoryOn,
    /// `--cold-cpu-millis-on`, `server.cold_cpu_millis_on`.
    pub(crate) cpu: ColdCpuOn,
}

/// The engine's settings from the server's configuration, as [`placer`] takes them.
fn settings_of(
    backfill: BackfillSetting,
    load: LoadSetting,
    (memory, cold, curves): (MemoryPercent, ColdSize, Curves),
) -> Settings {
    Settings {
        backfill: backfill.engine(),
        load: load.load_config(),
        memory,
        cold,
        curves,
    }
}

/// `head` (`pool "<name>"`), once the pool it names is one the engine can place on
/// ([`check_pool`]); the refusal names the pool.
pub(crate) fn checked(head: String, pool: &Registering) -> Result<String, StartupError> {
    check_pool(&pool.pool, &head).map(|()| head)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::time::Duration;

    use js_types::{ProviderId, ResourceClass, Resources, Shape};

    use super::*;

    /// A pool of `capabilities`, of a class that books whole hosts.
    fn pool(capabilities: &[(&str, &str)]) -> PoolConfig {
        let caps: BTreeMap<String, String> = capabilities
            .iter()
            .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
            .collect();
        let shape = Shape::new(Resources::new(4000, 8 << 30, 0, None).unwrap(), caps);
        let id = ProviderId::new("burst").unwrap();
        PoolConfig::new(id, ResourceClass::gpu_host(), shape, 2)
    }

    /// Asserts each answer of the check, by the whole message where it refuses: a pool
    /// whose shape names an `arch` is taken, one that names none is refused naming `arch`,
    /// and the same arch-less shape is taken when the pool places each host by its hello
    /// (an elastic pool, whose hosts report their `arch`). Catches an elastic pool refused
    /// for the floor its hosts are not placed by, and an agent or joined pool with no
    /// `arch` let through.
    #[test]
    fn the_check_takes_or_refuses_the_pools_it_should() {
        let place = "--agent-pool-config";
        assert!(check_pool(&pool(&[("arch", "x86_64")]), place).is_ok());
        let refused = check_pool(&pool(&[]), place).err().unwrap();
        assert_eq!(
            refused.to_string(),
            "--agent-pool-config: the pool's shape cannot be taken as a node by the scheduler \
             (shape does not describe a node: the node report has no \"arch\" entry); \
             give the pool capabilities with an arch"
        );
        assert!(check_pool(&pool(&[]).placing_by_hello(), place).is_ok());
    }

    /// Asserts that the settings the engine is built with carry the pack limit and the CPU
    /// slack given, each beside the other's value and js-sched's defaults for the rest.
    /// Catches a limit dropped on the way to the engine, one swapped for the default, and
    /// the slack lost when the limit is set.
    #[test]
    fn the_pack_limit_and_slack_reach_the_engine_settings() {
        let (memory, cold) = (MemoryPercent::clamped(100), ColdSize::default());
        let load = LoadSetting {
            cpu_slack: CpuSlack::parse("1.5").unwrap(),
            pack_limit: PackLimit::parse("0.65").unwrap(),
            tunings: Tunings::default(),
        };
        let made = settings_of(
            BackfillSetting::default(),
            load,
            (memory, cold, Curves::Off),
        );
        assert_eq!(made.load.pack_limit_permille, 650);
        assert_eq!(made.load.s_cpu_permille, 500);
        let default = js_sched::LoadConfig::default();
        assert_eq!(made.load.s_mem_permille, default.s_mem_permille);
        let plain = settings_of(
            BackfillSetting::default(),
            LoadSetting::default(),
            (memory, cold, Curves::Off),
        );
        assert_eq!(plain.load, default);
    }

    /// Asserts that the settings the engine is built with carry the backfill setting given:
    /// the switch, the margin and the ceiling. Catches the setting replaced by a fixed one on
    /// the way to the engine.
    #[test]
    fn the_backfill_setting_reaches_the_engine_settings() {
        let (memory, cold) = (MemoryPercent::clamped(100), ColdSize::default());
        let load = LoadSetting::default();
        let hour = Duration::from_secs(3_600);
        let margin = Duration::from_secs(90);
        let on = BackfillSetting::of((None, Some(margin)), hour);
        let made = settings_of(on, load, (memory, cold, Curves::Off));
        let enforced = js_sched::Backfill::enforced(hour).with_margin(margin);
        assert_eq!(made.backfill, enforced);
        let off = BackfillSetting::of((Some(false), None), hour);
        let made = settings_of(off, load, (memory, cold, Curves::Off));
        assert_eq!(made.backfill, js_sched::Backfill::default());
        let plain = settings_of(
            BackfillSetting::default(),
            load,
            (memory, cold, Curves::Off),
        );
        let default = crate::job_api::submit::DEFAULT_MAX_JOB_WALL;
        assert_eq!(plain.backfill, js_sched::Backfill::enforced(default));
    }

    /// Behaviour: the settings the engine is built with carry the score balance, the slack
    /// tolerance and the key share given, beside the CPU slack and the pack
    /// limit given, and js-sched's defaults for the rest. Catches a tuning read and then
    /// dropped before the engine, and one that resets the slack or the pack limit.
    #[test]
    fn the_tunings_reach_the_engine_settings() {
        let (memory, cold) = (MemoryPercent::clamped(100), ColdSize::default());
        let load = LoadSetting {
            cpu_slack: CpuSlack::parse("1.2").unwrap(),
            pack_limit: PackLimit::parse("0.8").unwrap(),
            tunings: Tunings {
                score_balance: Some(2),
                score_slack_tolerance_ppm: Some(5_000),
                key_share_percent: Some(50),
            },
        };
        let made = settings_of(
            BackfillSetting::default(),
            load,
            (memory, cold, Curves::Off),
        );
        let want = js_sched::LoadConfig {
            s_cpu_permille: 200,
            pack_limit_permille: 800,
            score_balance: 2,
            score_slack_tol_ppm: 5_000,
            key_share_percent: 50,
            ..js_sched::LoadConfig::default()
        };
        assert_eq!(made.load, want);
    }

    /// Asserts that the settings the engine is built with carry the `curves` mode given,
    /// `shadow` and `off` each, with the other settings as given. Catches a mode dropped
    /// on the way to the engine and one swapped for the default.
    #[test]
    fn the_curves_mode_reaches_the_engine_settings() {
        let slack = LoadSetting::default();
        let memory = MemoryPercent::clamped(100);
        let cold = ColdSize::default();
        for curves in [Curves::Shadow, Curves::Off] {
            let made = settings_of(BackfillSetting::default(), slack, (memory, cold, curves));
            assert_eq!(made.curves, curves);
            assert_eq!(made.cold, cold);
            assert_eq!(made.memory, memory);
        }
    }

    /// Asserts that the placer the server builds reports a curve view (as `/metrics` reads
    /// it) exactly when its mode is `shadow` or `on`, with the hosts given, and none under
    /// `off`, whatever hosts are given; and that its class profiles report the budget given
    /// under `shadow` and `on`, and none under `off`, which keeps no profiles. Catches a mode that
    /// does not reach the placer, curve settings that turn the mode on by themselves, and a
    /// budget that does not reach the profiles.
    #[test]
    fn the_placer_reports_a_curve_view_only_at_shadow_and_on() {
        let clock = SharedClock::new(js_types::ManualClock::new(
            js_types::Timestamp::from_millis(0),
        ));
        let (memory, cold) = (MemoryPercent::clamped(100), ColdSize::default());
        let named = js_sched_placer::curves::CurveSettings {
            hosts: js_sched_placer::curves::CurveHosts::new(
                [js_types::HostId::new("h-1").unwrap()].into(),
            ),
            kinds: Default::default(),
            memory_hosts: js_sched_placer::curves::MemoryCurveHosts::default(),
        };
        for (mode, viewed) in [
            (Curves::Off, false),
            (Curves::Shadow, true),
            (Curves::On, true),
        ] {
            let curves = CurveSetting {
                mode,
                settings: named.clone(),
            };
            let load = LoadSetting::default();
            let made = placer(
                BackfillSetting::default(),
                load,
                (memory, cold, curves),
                (
                    ColdOn::default(),
                    ProfileBudget::of_memory_limit(16 << 30, 90),
                ),
                &clock,
            );
            assert_eq!(made.curve_view().is_some(), viewed, "{mode:?}");
            let budget = made.telemetry().profiles.map(|held| held.budget_bytes);
            assert_eq!(budget, viewed.then_some(Some(4 << 30)), "{mode:?}");
        }
    }

    /// Asserts the three answers of a given value, each message in full: none leaves
    /// nothing, `js-sched` leaves the warning naming the flag or key to drop, and
    /// `registry` is refused naming the flag or key. Catches a warning or refusal that
    /// names the wrong thing to drop.
    #[test]
    fn a_given_value_leaves_nothing_a_warning_or_a_refusal() {
        assert_eq!(Placement::given(None, "--placement").unwrap(), None);
        assert_eq!(
            Placement::given(Some(Placement::JsSched), "server.placement").unwrap(),
            Some(
                "server.placement is deprecated and does nothing: js-sched is the only \
                 placement (drop the key)"
                    .to_owned()
            )
        );
        let refused = Placement::given(Some(Placement::Registry), "--placement");
        assert_eq!(
            refused.err().unwrap().to_string(),
            "--placement: the registry placement mode was removed; js-sched is the only \
             placement (drop the flag)"
        );
    }
}
