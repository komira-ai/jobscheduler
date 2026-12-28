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
use js_sched_placer::curves::{CurveHosts, CurveSettings, MemoryCurveHosts};
use js_sched_placer::sizes::{Curves, KindCurves};
use js_types::HostId;

use crate::config::{Cli, Config};
use crate::error::StartupError;

/// The curve mode of the placement engine: its `mode` (`--placement-curves`, or
/// `server.placement_curves`) and the `settings` that book under `on` and that `shadow` judges
/// by (`--curve-hosts`, or `server.curve_hosts`), with the hosts that book memory by their jobs'
/// memory curves (`--memory-curve-hosts`, or `server.memory_curve_hosts`).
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
    /// What a job whose class and target class have no CPU curve (no CPU run kept) does with its
    /// kind's curve (the
    /// class its size-fallback label names): `off` teaches kinds nothing and reads no kind curve;
    /// `shadow` also teaches each run to its kind and records with each placement the kind curve
    /// the job would have booked, booking flat; `on` (the default) books that kind curve as a
    /// class curve is booked, and charges a job read by its class's or its target class's CPU
    /// curve its kind's from where that curve ends, when the kind's lasts longer. Nothing is read
    /// under `--placement-curves off`. Needs
    /// `--agent-pool-config`.
    #[arg(long, default_value = "on", value_parser = kind_curves)]
    pub placement_kind_curves: KindCurves,
    /// Removed: a job whose class books by its curve waits until its curve fits, however long.
    /// Given with any value, the server refuses to start ([`WAIT_BOUND_REMOVED`]).
    #[arg(long, hide = true, value_name = "SECONDS")]
    pub curve_max_wait_seconds: Option<String>,
    /// The hosts, among those `--curve-hosts` names (any, without it), that book memory by each
    /// job's memory curve at its age (the sum of their curves, point by point), under `--placement-curves on` (`docs/design/memory-over-time.md`),
    /// as host ids separated by commas (or the flag given again). Without the flag every host that
    /// books by curve does; a list narrows it.
    /// Refused at start are the names `--curve-hosts` refuses, and a host that a given
    /// `--curve-hosts` does not name. Read in every mode. Needs `--agent-pool-config`.
    #[arg(long, value_name = "HOST,...", value_delimiter = ',')]
    pub memory_curve_hosts: Option<Vec<String>>,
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

/// The mode of `server.placement_kind_curves` (`text`, read as the flag reads it): `on` when
/// the key is absent (`None`).
pub(crate) fn kinds_of(text: Option<&str>) -> Result<KindCurves, String> {
    text.map_or_else(|| Ok(KindCurves::default()), kind_curves)
}

/// The hosts `names` names, the list of `--curve-hosts` or `server.curve_hosts`: every host
/// when the list is not given (`None`). Refused, in this order for each name, is an empty name,
/// a name given twice and a name that is not a host id, the refusal naming it; then a list that
/// names none.
pub(crate) fn hosts(names: Option<&[String]>) -> Result<CurveHosts, String> {
    match names {
        None => Ok(CurveHosts::default()),
        Some(names) => named_hosts(names).map(CurveHosts::new),
    }
}

/// The hosts `names` names, refused as [`hosts`] refuses a list that is given.
fn named_hosts(names: &[String]) -> Result<BTreeSet<HostId>, String> {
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
        false => Ok(named),
    }
}

/// The hosts that book memory by their jobs' memory curves, the list of `--memory-curve-hosts` or
/// `server.memory_curve_hosts`: every curve host when the list is not given (`None`), as
/// [`MemoryCurveHosts::default`] books every host. A list given is
/// read and refused as [`hosts`] refuses it; then the first host it names that `curve` does not
/// book (a non-empty `--curve-hosts` list does not name it) is refused, naming it and
/// `curve_name`, the flag or the key of that list.
pub(crate) fn memory_hosts(
    names: Option<&[String]>,
    curve: &CurveHosts,
    curve_name: &str,
) -> Result<MemoryCurveHosts, String> {
    let Some(names) = names else {
        return Ok(MemoryCurveHosts::default());
    };
    let named = named_hosts(names)?;
    if let Some(outside) = named.iter().find(|host| !curve.books(host)) {
        return Err(format!(
            "names {:?}, which {curve_name} does not name",
            outside.as_str()
        ));
    }
    Ok(MemoryCurveHosts::new(named))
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
    let memory_hosts = memory_hosts(flags.memory_curve_hosts.as_deref(), &hosts, "--curve-hosts")
        .map_err(|said| StartupError::new("--memory-curve-hosts", said))?;
    Ok(CurveSetting {
        mode: cli.placement_curves,
        settings: CurveSettings {
            hosts,
            kinds: flags.placement_kind_curves,
            memory_hosts,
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
        assert_eq!(kinds_of(None), Ok(KindCurves::On));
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

    /// Asserts the memory host list's answers: no list is every host; a list is the hosts it names;
    /// with no curve list any name is accepted; with a curve list a name inside it is accepted
    /// and the first name outside it, in id order, is refused by its whole text naming the
    /// curve list as given; the same refusals as the curve list's (empty name, twice, not a
    /// host id, empty list) come first. Catches a memory list that books no host when
    /// absent, a check against the curve list that is skipped when there is none or reads the
    /// wrong host, and a refusal that does not name the curve list.
    #[test]
    fn the_memory_host_list_is_read_like_the_curve_list_and_must_sit_inside_it() {
        let h1 = HostId::new("h-1").unwrap();
        let any = CurveHosts::default();
        let none = memory_hosts(None, &any, "--curve-hosts").unwrap();
        assert_eq!(none, MemoryCurveHosts::default());
        assert!(none.books(&h1));
        assert_eq!(none.named().count(), 0);
        let named = memory_hosts(Some(list(&["h-9"]).as_slice()), &any, "--curve-hosts").unwrap();
        assert!(named.books(&HostId::new("h-9").unwrap()));
        assert!(!named.books(&h1));
        let curve = hosts(Some(list(&["h-1", "h-2"]).as_slice())).unwrap();
        let inside = memory_hosts(Some(list(&["h-2"]).as_slice()), &curve, "--curve-hosts");
        assert!(inside.unwrap().books(&HostId::new("h-2").unwrap()));
        let outside = list(&["h-3", "h-2", "h-4"]);
        for (name, said) in [
            (
                "--curve-hosts",
                "names \"h-3\", which --curve-hosts does not name",
            ),
            (
                "server.curve_hosts",
                "names \"h-3\", which server.curve_hosts does not name",
            ),
        ] {
            let got = memory_hosts(Some(outside.as_slice()), &curve, name);
            assert_eq!(got, Err(said.to_owned()), "{name}");
        }
        let cases = [
            (list(&["a", ""]), "holds an empty name"),
            (list(&["a", "a"]), "names \"a\" twice"),
            (
                list(&["Host"]),
                "host id \"Host\" must be 1 to 63 characters of [a-z0-9._-]",
            ),
            (Vec::new(), "must name at least one"),
        ];
        for (names, said) in cases {
            let got = memory_hosts(Some(names.as_slice()), &curve, "--curve-hosts");
            assert_eq!(got, Err(said.to_owned()), "{names:?}");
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
        assert_eq!(on.settings.kinds, KindCurves::On);
        assert_eq!(none, on);
        let given = of_line(&["--curve-hosts", "h-1"]).unwrap();
        let hosts = CurveHosts::new([HostId::new("h-1").unwrap()].into_iter().collect());
        let settings = CurveSettings {
            hosts,
            kinds: KindCurves::On,
            memory_hosts: MemoryCurveHosts::default(),
        };
        assert_eq!(given.settings, settings);
        let said = of_line(&["--curve-hosts", "h-1,h-1"]).unwrap_err();
        assert_eq!(said, "--curve-hosts: names \"h-1\" twice");
        let memory = of_line(&["--curve-hosts", "h-1,h-2", "--memory-curve-hosts", "h-2"]);
        let books = memory.unwrap().settings.memory_hosts;
        assert!(books.books(&HostId::new("h-2").unwrap()));
        assert!(!books.books(&HostId::new("h-1").unwrap()));
        let said = of_line(&["--memory-curve-hosts", "h-1,h-1"]).unwrap_err();
        assert_eq!(said, "--memory-curve-hosts: names \"h-1\" twice");
        let outside = [
            "--curve-hosts",
            "h-1",
            "--memory-curve-hosts",
            "h-3,h-2,h-1",
        ];
        let said = of_line(&outside).unwrap_err();
        assert_eq!(
            said,
            "--memory-curve-hosts: names \"h-2\", which --curve-hosts does not name"
        );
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
