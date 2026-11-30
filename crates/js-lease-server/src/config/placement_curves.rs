//! `--placement-curves` and `server.placement_curves`: whether the placement engine learns
//! a CPU and a memory profile for each job class from the series its runs recorded, and
//! whether it books by them. `off` learns nothing; `shadow` learns and logs one line per run
//! it checks, and places as `off` does; `on` learns and logs as `shadow` does and books a
//! class that has kept a CPU run by its CPU curve, on the hosts `--curve-hosts` or
//! `server.curve_hosts` names (or every host), however long a job waits for its curve to fit.
//! The mode is read by [`js_sched_placer::sizes::Curves::parse`]; this is where its refusal is
//! worded, where the host list is read and refused, for the flag and the key alike, and where
//! the removed wait bound (`--curve-max-wait-seconds`, `server.curve_max_wait_seconds`) is
//! refused.

use std::collections::BTreeSet;

use clap::Args;
use js_sched_placer::curves::{CurveHosts, CurveSettings};
use js_sched_placer::sizes::{Curves, KindCurves};
use js_types::HostId;

use crate::config::{Cli, Config};
use crate::error::StartupError;

/// The curve mode of the placement engine: its `mode` (`--placement-curves`, or
/// `server.placement_curves`) and the `settings` that book under `on` and that `shadow` judges
/// by (`--curve-hosts`, or `server.curve_hosts`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct CurveSetting {
    /// `off` unless given.
    pub(crate) mode: Curves,
    /// The hosts that book by curve, read in every mode.
    pub(crate) settings: CurveSettings,
}

/// The flag of the live curve mode's canary, the flag of `server.curve_hosts`, read in every mode
/// and booking only under `--placement-curves on` (under `shadow`, `--curve-hosts` names the
/// hosts its log line judges by curve); it needs `--agent-pool-config`. Beside it, the removed
/// `--curve-max-wait-seconds`, kept only to be refused at start.
#[derive(Debug, Clone, Default, Args)]
pub struct CurveFlags {
    /// The hosts that book by curve under `--placement-curves on`, as host ids separated by
    /// commas (or the flag given again), such as `mac-1,mac-2`: a job placed on any other host
    /// is booked flat. Without the flag, `on` books by curve on every host. An empty name, a
    /// name twice and a name that is not a host id (1 to 63 characters of `a-z`, `0-9`, `.`,
    /// `_` and `-`) are refused at start, naming it. Needs `--agent-pool-config`.
    #[arg(long, value_name = "HOST,...", value_delimiter = ',')]
    pub curve_hosts: Option<Vec<String>>,
    /// What a job whose class has no CPU curve (no CPU run kept) does with its kind's curve (the
    /// class its size-fallback label names): `off` teaches kinds nothing and reads no kind curve;
    /// `shadow` (the default) also teaches each run to its kind and records with each placement
    /// the kind curve the job would have booked, booking flat; `on` books that kind curve as a
    /// class curve is booked. Nothing is read under `--placement-curves off`. Needs
    /// `--agent-pool-config`.
    #[arg(long, default_value = "shadow", value_parser = kind_curves)]
    pub placement_kind_curves: KindCurves,
    /// Removed: a job whose class books by its curve waits until its curve fits, however long.
    /// Given with any value, the server refuses to start ([`WAIT_BOUND_REMOVED`]).
    #[arg(long, hide = true, value_name = "SECONDS")]
    pub curve_max_wait_seconds: Option<String>,
}

/// Why `--curve-max-wait-seconds` and `server.curve_max_wait_seconds` are refused: the wait
/// bound is gone, and nothing takes its place.
pub(crate) const WAIT_BOUND_REMOVED: &str = "the curve wait bound was removed: a job whose class books by its curve now waits until its curve fits a host, and is never booked by its flat number instead (drop the setting)";

impl Config {
    /// The hosts that book by curve (`--curve-hosts`, or `server.curve_hosts`): every host
    /// unless the flag or the file names some. They book only when
    /// [`Config::placement_curves`] is `on`; under `shadow` the hosts are the ones its log line
    /// judges by curve.
    #[must_use]
    pub fn curve_settings(&self) -> CurveSettings {
        self.agents.curves.settings.clone()
    }
}

/// `text` as the mode it names, or the refusal naming the three values that are accepted.
pub(crate) fn parse(text: &str) -> Result<Curves, String> {
    Curves::parse(text)
        .ok_or_else(|| format!("placement_curves must be off, shadow or on; got {text:?}"))
}

/// `text` as the kind-curve mode it names, or the refusal naming the three values accepted:
/// the value parser of `--placement-kind-curves`.
fn kind_curves(text: &str) -> Result<KindCurves, String> {
    KindCurves::parse(text)
        .ok_or_else(|| format!("placement_kind_curves must be off, shadow or on; got {text:?}"))
}

/// The mode of `server.placement_kind_curves` (`text`, read as the flag reads it): `shadow`
/// when the key is absent (`None`).
pub(crate) fn kinds_of(text: Option<&str>) -> Result<KindCurves, String> {
    text.map_or_else(|| Ok(KindCurves::default()), kind_curves)
}

/// The hosts `names` names, the list of `--curve-hosts` or `server.curve_hosts`: every host
/// when the list is not given (`None`). Refused, in this order for each name, is an empty name,
/// a name given twice and a name that is not a host id, the refusal naming it; then a list that
/// names none.
pub(crate) fn hosts(names: Option<&[String]>) -> Result<CurveHosts, String> {
    let Some(names) = names else {
        return Ok(CurveHosts::default());
    };
    let mut named = BTreeSet::new();
    for name in names {
        if name.is_empty() {
            return Err("holds an empty name".to_owned());
        }
        let id = HostId::new(name).map_err(|err| err.to_string())?;
        if !named.insert(id) {
            return Err(format!("names {name:?} twice"));
        }
    }
    match named.is_empty() {
        true => Err("must name at least one".to_owned()),
        false => Ok(CurveHosts::new(named)),
    }
}

/// Refuses the removed `--curve-max-wait-seconds` when `cli` gives it, whatever its value and
/// whatever else is given, `--config` among them: an old command line fails loudly at start.
pub(crate) fn refuse_wait_bound(cli: &Cli) -> Result<(), StartupError> {
    match cli.curve.curve_max_wait_seconds {
        Some(_) => Err(StartupError::new(
            "--curve-max-wait-seconds",
            WAIT_BOUND_REMOVED,
        )),
        None => Ok(()),
    }
}

/// The curve mode the flags of `cli` give (`--placement-curves` and `--curve-hosts`), or the
/// refusal naming the flag.
pub(crate) fn of_flags(cli: &Cli) -> Result<CurveSetting, StartupError> {
    let flags = &cli.curve;
    let hosts = hosts(flags.curve_hosts.as_deref())
        .map_err(|said| StartupError::new("--curve-hosts", said))?;
    Ok(CurveSetting {
        mode: cli.placement_curves,
        settings: CurveSettings {
            hosts,
            kinds: flags.placement_kind_curves,
        },
    })
}

#[cfg(test)]
#[path = "placement_curves_canary_tests.rs"]
mod canary_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// Asserts that `off`, `shadow` and `on` are read as the mode they name, and that an
    /// upper-case spelling, a padded value and an empty one are refused with the whole
    /// message, which names the three accepted values and quotes the value given. Catches a
    /// parse that ignores case or trims, a refusal that does not name `on`, and an `on` that
    /// is refused.
    #[test]
    fn the_three_values_are_read_and_any_other_is_refused_in_full() {
        assert_eq!(parse("off"), Ok(Curves::Off));
        assert_eq!(parse("shadow"), Ok(Curves::Shadow));
        assert_eq!(parse("on"), Ok(Curves::On));
        for bad in ["On", " on", "Shadow", " off", ""] {
            assert_eq!(
                parse(bad),
                Err(format!(
                    "placement_curves must be off, shadow or on; got {bad:?}"
                )),
                "{bad:?}"
            );
        }
    }

    /// Asserts that `off`, `shadow` and `on` are read as the kind-curve mode they name by the
    /// flag's parser and that an upper-case spelling, a padded value and an empty one are
    /// refused with the whole message quoting the value given.
    #[test]
    fn the_three_kind_values_are_read_and_any_other_is_refused_in_full() {
        assert_eq!(kind_curves("off"), Ok(KindCurves::Off));
        assert_eq!(kind_curves("shadow"), Ok(KindCurves::Shadow));
        assert_eq!(kind_curves("on"), Ok(KindCurves::On));
        assert_eq!(kinds_of(None), Ok(KindCurves::Shadow));
        assert_eq!(kinds_of(Some("off")), Ok(KindCurves::Off));
        for bad in ["On", " on", "Shadow", ""] {
            assert_eq!(
                kind_curves(bad),
                Err(format!(
                    "placement_kind_curves must be off, shadow or on; got {bad:?}"
                )),
                "{bad:?}"
            );
        }
    }

    /// The names `names` as a list given.
    fn list(names: &[&str]) -> Vec<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    }

    /// Asserts the host list's answers, each refusal by its whole text: no list is every host;
    /// a list is the hosts it names; an empty name, a name twice (the second time it is
    /// written, though the first is valid), a name that is not a host id (a capital, 64
    /// characters) and an empty list are refused, the name quoted; the first bad name of a list
    /// is the one refused. Catches a check left out of the one path both the flag and the key
    /// take, and a refusal that names a name other than the bad one.
    #[test]
    fn the_host_list_is_read_and_refused_by_one_path() {
        let any = HostId::new("any").unwrap();
        assert!(hosts(None).unwrap().books(&any));
        let named = hosts(Some(list(&["h-1", "a.b_c-1"]).as_slice())).unwrap();
        let expected = [HostId::new("h-1").unwrap(), HostId::new("a.b_c-1").unwrap()];
        assert_eq!(named, CurveHosts::new(expected.into_iter().collect()));
        let long = "a".repeat(64);
        let not_id = "must be 1 to 63 characters of [a-z0-9._-]";
        let cases = [
            (list(&["a", ""]), "holds an empty name".to_owned()),
            (list(&["a", "b", "a"]), "names \"a\" twice".to_owned()),
            (list(&["a", "Host"]), format!("host id \"Host\" {not_id}")),
            (list(&[&long]), format!("host id \"{long}\" {not_id}")),
            (list(&["Bad", ""]), format!("host id \"Bad\" {not_id}")),
            (Vec::new(), "must name at least one".to_owned()),
        ];
        for (names, said) in cases {
            assert_eq!(hosts(Some(names.as_slice())), Err(said), "{names:?}");
        }
    }

    /// The curve setting of the command line `--placement-curves on` and `extra`, or the refusal.
    fn of_line(extra: &[&str]) -> Result<CurveSetting, String> {
        let mut line = vec![
            "js-lease-server",
            "--state-file",
            "state",
            "--boot",
            "resume",
        ];
        line.extend(["--token-file", "token", "--placement-curves", "on"]);
        line.extend_from_slice(extra);
        let cli = Cli::try_parse_from(line).unwrap();
        of_flags(&cli).map_err(|err| {
            let said = err.to_string();
            assert!(said.starts_with(&format!("{}: ", err.flag())), "{said}");
            said
        })
    }

    /// Asserts what the command line gives: the mode with every host without `--curve-hosts`,
    /// the hosts given with it, and its refusal naming the flag, as its text and as the
    /// refusal's flag. Catches a refusal naming the key, or the configuration file, not the flag.
    #[test]
    fn the_command_line_gives_the_mode_and_hosts_or_names_the_flag() {
        let none = of_line(&[]).unwrap();
        let on = CurveSetting {
            mode: Curves::On,
            settings: CurveSettings::default(),
        };
        assert_eq!(on.settings.kinds, KindCurves::Shadow);
        assert_eq!(none, on);
        let given = of_line(&["--curve-hosts", "h-1"]).unwrap();
        let hosts = CurveHosts::new([HostId::new("h-1").unwrap()].into_iter().collect());
        assert_eq!(
            given.settings,
            CurveSettings {
                hosts,
                kinds: KindCurves::Shadow
            }
        );
        let said = of_line(&["--curve-hosts", "h-1,h-1"]).unwrap_err();
        assert_eq!(said, "--curve-hosts: names \"h-1\" twice");
    }

    /// Asserts that the removed `--curve-max-wait-seconds` is refused with its whole text naming
    /// the flag, for every value it once took (0, 30, 300) and for values it never took (301, a
    /// word), and that a command line without it is not refused. Catches an
    /// old command line that starts with the flag ignored, and one refused by the command line's
    /// own parser with a message that does not say the flag is gone.
    #[test]
    fn the_removed_wait_bound_flag_is_refused_whatever_its_value() {
        let line = |extra: &[&str]| {
            let mut line = vec![
                "js-lease-server",
                "--state-file",
                "state",
                "--boot",
                "resume",
            ];
            line.extend(["--token-file", "token"]);
            line.extend_from_slice(extra);
            Cli::try_parse_from(line).unwrap()
        };
        assert!(refuse_wait_bound(&line(&[])).is_ok());
        for value in ["0", "30", "300", "301", "soon"] {
            let said = refuse_wait_bound(&line(&["--curve-max-wait-seconds", value])).unwrap_err();
            assert_eq!(said.flag(), "--curve-max-wait-seconds", "{value}");
            assert_eq!(
                said.to_string(),
                format!("--curve-max-wait-seconds: {WAIT_BOUND_REMOVED}"),
                "{value}"
            );
        }
    }
}
