//! `--placement-curves` and `server.placement_curves`: whether the placement engine learns
//! per-class profiles in shadow or books by them, `--curve-hosts` or `server.curve_hosts`, and the
//! removed `--curve-max-wait-seconds` and `server.curve_max_wait_seconds`, which are refused at
//! start. These tests read the flags and the keys and their refusals; what the engine does with the mode is
//! tested in `js-sched-placer`, and what a server started on the flags places in
//! `js-lease-server`'s `config/placement_curves_canary_tests.rs`.

use std::ffi::OsString;

use js_lease_server::{Cli, Config};
use js_sched_placer::curves::{CurveHosts, CurveSettings};
use js_sched_placer::sizes::{Curves, KindCurves};
use js_types::HostId;

use crate::agents_support::JOIN;
use crate::config_support::{PoolText, file, load, refusal, server};
use crate::support::{Scratch, base_args, config};

/// A pool of up to two machines whose capabilities name an `arch`, as the scheduler needs.
const POOL: &str = r#"
name = "burst"
class = "burst-host"
max_machines = 2

[shape]
cpu_millis = 8000
memory_bytes = 17179869184

[capabilities]
arch = "x86_64"
"#;

/// The flags of a server with agent registration over [`POOL`], and `extra` after them.
fn args(scratch: &Scratch, extra: &[&str]) -> Vec<OsString> {
    let mut args = base_args(scratch);
    let tokens = scratch.write("agent-tokens", &format!("{JOIN}\n"), 0o600);
    scratch.write("agent-pool.toml", POOL, 0o644);
    args.push("--agent-token-file".into());
    args.push(tokens.into_os_string());
    args.extend(extra.iter().map(OsString::from));
    args
}

fn parsed(args: Vec<OsString>) -> Result<Config, String> {
    let cli = Cli::try_parse_from(args).map_err(|err| err.to_string())?;
    Config::from_cli(cli).map_err(|err| err.to_string())
}

/// Why the removed wait bound's flag and key are refused, after what names the flag or key.
const WAIT_BOUND_REMOVED: &str = "the curve wait bound was removed: a job whose class books by its curve now waits until its curve fits a host, and is never booked by its flat number instead (drop the setting)";

/// The refusal of `given` as a mode, after what names the flag or key.
fn refused_value(given: &str) -> String {
    format!("placement_curves must be off, shadow or on; got {given:?}")
}

/// Asserts the flag's parse: absent it is `off`, and `off`, `shadow` and `on` are read as given.
/// Catches a flag that is not read, a default other than `off` and an `on` that is refused.
#[test]
fn the_flag_is_read_and_defaults_to_off() {
    let scratch = Scratch::new("curves_flag");
    let none = config(args(&scratch, &[])).unwrap();
    assert_eq!(none.placement_curves(), Curves::Off);
    for (given, mode) in [
        ("off", Curves::Off),
        ("shadow", Curves::Shadow),
        ("on", Curves::On),
    ] {
        let read = config(args(&scratch, &["--placement-curves", given])).unwrap();
        assert_eq!(read.placement_curves(), mode, "{given}");
    }
}

/// Asserts that a capitalised value, a padded one and an empty one are refused by the flag with
/// the message naming `off`, `shadow` and `on` and quoting the value given, and that the flag
/// without `--agent-pool-config` is refused naming that one, with `shadow` and with `on` alike.
/// Catches a parse that ignores case or trims, and a flag accepted where nothing reads it.
#[test]
fn the_flag_refuses_any_other_value_and_a_start_with_no_pool() {
    let scratch = Scratch::new("curves_flag_refused");
    for bad in ["On", " on", "Shadow", ""] {
        let said = parsed(args(&scratch, &["--placement-curves", bad]))
            .err()
            .unwrap();
        assert!(
            said.contains("'--placement-curves <PLACEMENT_CURVES>'"),
            "{bad}: {said}"
        );
        assert!(said.contains(&refused_value(bad)), "{bad}: {said}");
    }
    for mode in ["shadow", "on"] {
        let mut bare = crate::support::without_agent_pool(&scratch);
        bare.extend(["--placement-curves", mode].map(OsString::from));
        let said = parsed(bare).err().unwrap();
        assert_eq!(
            said, "--placement-curves: requires --agent-pool-config",
            "{mode}"
        );
    }
}

/// Asserts the key's refusals, each by the whole message: `On`, `Shadow` and an empty value name
/// the three accepted values, and a value that is not a string is told so. Catches a key that
/// ignores case, and a number or boolean read as text.
#[test]
fn the_key_refuses_any_other_value() {
    let listeners = "listen = \"127.0.0.1:0\"\nagent_listen = \"127.0.0.2:0\"";
    let pool = PoolText::joined("burst");
    for (value, given) in [("\"On\"", "On"), ("\"Shadow\"", "Shadow"), ("\"\"", "")] {
        let scratch = Scratch::new("curves_key_value");
        let table = server(
            &scratch,
            &format!("{listeners}\nplacement_curves = {value}"),
        );
        let text = file(&table, &[&pool]);
        let expected = format!("server.placement_curves: {}", refused_value(given));
        assert_eq!(refusal(&scratch, &text), expected, "{value}");
    }
    for value in ["true", "1"] {
        let scratch = Scratch::new("curves_key_type");
        let table = server(
            &scratch,
            &format!("{listeners}\nplacement_curves = {value}"),
        );
        let text = file(&table, &[&pool]);
        let expected = "server.placement_curves: must be a string";
        assert_eq!(refusal(&scratch, &text), expected, "{value}");
    }
}

/// Asserts the file's key: absent it is `off`; `"off"`, `"shadow"` and `"on"` are read as given.
/// Catches a key that is not read and an `on` that is refused.
#[test]
fn the_key_is_read_from_the_file() {
    let listeners = "listen = \"127.0.0.1:0\"\nagent_listen = \"127.0.0.2:0\"";
    let pool = PoolText::joined("burst");
    for (name, extra, mode) in [
        ("curves_key_absent", "", Curves::Off),
        ("curves_key_off", "placement_curves = \"off\"", Curves::Off),
        (
            "curves_key_shadow",
            "placement_curves = \"shadow\"",
            Curves::Shadow,
        ),
        ("curves_key_on", "placement_curves = \"on\"", Curves::On),
    ] {
        let scratch = Scratch::new(name);
        let extra = format!("{listeners}\n{extra}");
        let text = file(&server(&scratch, &extra), &[&pool]);
        let config = load(&scratch, &text).unwrap();
        assert_eq!(config.placement_curves(), mode, "{name}");
    }
}

/// The listeners of a server in a file, as the other tests of this file write them.
const LISTENERS: &str = "listen = \"127.0.0.1:0\"\nagent_listen = \"127.0.0.2:0\"";

/// The settings the file gives with `extra` after the listeners, or the refusal.
fn curve_settings(name: &str, extra: &str) -> Result<CurveSettings, String> {
    let scratch = Scratch::new(name);
    let pool = PoolText::joined("burst");
    let text = file(
        &server(&scratch, &format!("{LISTENERS}\n{extra}")),
        &[&pool],
    );
    let read = load(&scratch, &text);
    read.map(|config| config.curve_settings())
        .map_err(|err| err.to_string())
}

/// The hosts `names` as the placer reads them.
fn hosts(names: &[&str]) -> CurveHosts {
    CurveHosts::new(
        names
            .iter()
            .map(|name| HostId::new(name).unwrap())
            .collect(),
    )
}

/// Asserts that without the key the file gives every host, and that the key is read in every
/// mode (`off`, `shadow` and `on` each keep the hosts they were given). Catches a default other
/// than every host, and a key read only under `on`.
#[test]
fn the_curve_hosts_key_defaults_to_every_host_and_is_read_in_every_mode() {
    let default = curve_settings("curves_default", "").unwrap();
    assert_eq!(default, CurveSettings::default());
    assert!(default.hosts.books(&HostId::new("any").unwrap()));
    for mode in ["off", "shadow", "on"] {
        let extra = format!("placement_curves = \"{mode}\"\ncurve_hosts = [\"h-1\", \"h-2\"]");
        let given = curve_settings("curves_given", &extra).unwrap();
        assert_eq!(given.hosts, hosts(&["h-1", "h-2"]), "{mode}");
    }
}

/// Asserts that the removed `server.curve_max_wait_seconds` key is refused with the whole message
/// naming the key and saying it is gone, in every mode and whatever its value: those it once took
/// (0, 30, 300), those it refused before (301, -1) and those of another type (`30.5`, `"30"`,
/// `true`). Catches an old file that starts with the key ignored, and one refused as an unknown
/// field or for its value, which would not say the wait bound is gone.
#[test]
fn the_removed_wait_bound_key_is_refused_whatever_its_value() {
    let expected = format!("server.curve_max_wait_seconds: {WAIT_BOUND_REMOVED}");
    for mode in ["off", "shadow", "on"] {
        for value in ["0", "30", "300", "301", "-1", "30.5", "\"30\"", "true"] {
            let extra = format!("placement_curves = \"{mode}\"\ncurve_max_wait_seconds = {value}");
            let said = curve_settings("curves_wait_gone", &extra);
            assert_eq!(said.unwrap_err(), expected, "{mode} {value}");
        }
    }
}

/// Asserts the host list's refusals, each by the whole message: an empty array, a name twice, an
/// empty name, a non-string item, a value that is not an array, and a name that is not a host
/// id (a capital, 64 characters), the last naming the key and the value. Catches a list that
/// accepts what no host can be called, and a refusal that does not name the key.
#[test]
fn the_host_list_refuses_what_names_no_host() {
    let long = "a".repeat(64);
    let not_id = "must be 1 to 63 characters of [a-z0-9._-]";
    let cases = [
        (
            "[]".to_owned(),
            "server.curve_hosts: must name at least one".to_owned(),
        ),
        (
            "[\"a\", \"a\"]".to_owned(),
            "server.curve_hosts: names \"a\" twice".to_owned(),
        ),
        (
            "[\"\"]".to_owned(),
            "server.curve_hosts: holds an empty name".to_owned(),
        ),
        (
            "[1]".to_owned(),
            "server.curve_hosts: must be an array of strings".to_owned(),
        ),
        (
            "\"a\"".to_owned(),
            "server.curve_hosts: must be an array of strings".to_owned(),
        ),
        (
            "[\"Host\"]".to_owned(),
            format!("server.curve_hosts: host id \"Host\" {not_id}"),
        ),
        (
            format!("[\"{long}\"]"),
            format!("server.curve_hosts: host id \"{long}\" {not_id}"),
        ),
    ];
    for (value, expected) in cases {
        let said = curve_settings("curves_hosts_bad", &format!("curve_hosts = {value}"));
        assert_eq!(said.unwrap_err(), expected, "{value}");
    }
    let longest = "a".repeat(63);
    let list = format!("curve_hosts = [\"{longest}\", \"a.b_c-1\"]");
    let ok = curve_settings("curves_hosts_ok", &list);
    assert_eq!(ok.unwrap().hosts, hosts(&[&longest, "a.b_c-1"]));
}

/// Asserts that the host list names the hosts that book by curve and no others: a named host
/// books and an unnamed one does not, and with no list every host books. Catches a list that
/// is read as the hosts that do not book.
#[test]
fn the_host_list_books_the_hosts_it_names_only() {
    let named = curve_settings("curves_named", "curve_hosts = [\"h-1\"]").unwrap();
    assert!(named.hosts.books(&HostId::new("h-1").unwrap()));
    assert!(!named.hosts.books(&HostId::new("h-2").unwrap()));
}

/// The curve settings the flags `extra` give a server over [`POOL`], or the refusal.
fn flag_settings(name: &str, extra: &[&str]) -> Result<CurveSettings, String> {
    let scratch = Scratch::new(name);
    parsed(args(&scratch, extra)).map(|config| config.curve_settings())
}

/// Asserts that the flag gives what the key gives for the same values, in every mode: neither
/// is every host; `--curve-hosts h-1,h-2` (and the flag given twice, once for each host) is
/// `curve_hosts = ["h-1", "h-2"]`; and the flag is read under `off` and `shadow` as under `on`. Catches a flag that is not read, a
/// list split on anything but a comma, a repeated flag that keeps only its last value, and a
/// flag read only under `on`.
#[test]
fn the_curve_flags_give_what_the_keys_give() {
    let none = flag_settings("curve_flags_none", &[]).unwrap();
    assert_eq!(none, curve_settings("curve_keys_none", "").unwrap());
    assert_eq!(none, CurveSettings::default());
    for mode in ["off", "shadow", "on"] {
        let key = format!("placement_curves = \"{mode}\"\ncurve_hosts = [\"h-1\", \"h-2\"]");
        let from_key = curve_settings("curve_keys_given", &key).unwrap();
        assert_eq!(from_key.hosts, hosts(&["h-1", "h-2"]), "{mode}");
        for hosts_given in [
            &["--curve-hosts", "h-1,h-2"][..],
            &["--curve-hosts", "h-1", "--curve-hosts", "h-2"],
        ] {
            let mut extra = vec!["--placement-curves", mode];
            extra.extend_from_slice(hosts_given);
            let from_flags = flag_settings("curve_flags_given", &extra).unwrap();
            assert_eq!(from_flags, from_key, "{mode} {hosts_given:?}");
        }
    }
}

/// Asserts that each value the keys refuse, the flags refuse with the same text after the flag's
/// name: a host named twice (in one value, and in the flag given twice), an empty name, a name
/// that is not a host id (a capital; 64 characters), each quoting the name. Catches a flag that
/// skips a check of the keys, and a refusal that does not name the flag or the bad name.
#[test]
fn the_curve_flags_refuse_what_the_keys_refuse_naming_the_flag() {
    let long = "a".repeat(64);
    let long_key = format!("curve_hosts = [\"{long}\"]");
    let host_cases: [(Vec<&str>, &str); 5] = [
        (vec!["--curve-hosts", "a,a"], "curve_hosts = [\"a\", \"a\"]"),
        (
            vec!["--curve-hosts", "a", "--curve-hosts", "a"],
            "curve_hosts = [\"a\", \"a\"]",
        ),
        (
            vec!["--curve-hosts", "a,,b"],
            "curve_hosts = [\"a\", \"\", \"b\"]",
        ),
        (
            vec!["--curve-hosts", "mac-1,Host"],
            "curve_hosts = [\"mac-1\", \"Host\"]",
        ),
        (vec!["--curve-hosts", &long], &long_key),
    ];
    for (flags, key) in host_cases {
        let by_key = curve_settings("curve_keys_bad", key).unwrap_err();
        let reason = by_key.strip_prefix("server.curve_hosts: ").unwrap();
        let by_flag = flag_settings("curve_flags_bad", &flags).unwrap_err();
        assert_eq!(by_flag, format!("--curve-hosts: {reason}"), "{flags:?}");
    }
    let named = flag_settings("curve_flags_named", &["--curve-hosts", "Host"]).unwrap_err();
    assert_eq!(
        named,
        "--curve-hosts: host id \"Host\" must be 1 to 63 characters of [a-z0-9._-]"
    );
}

/// Asserts that the removed `--curve-max-wait-seconds` stops a start with the whole message
/// naming the flag and saying it is gone, whatever its value (those it once took, 0, 30 and 300,
/// one it refused, 301, and ones that are no number, `30.5` and `x`), with the pool, without it
/// and beside `--config`, where every other flag is refused as one the file sets. Catches an old
/// command line that starts with the flag ignored, and a refusal by the command line's parser,
/// by the pool rule or by the `--config` rule, none of which says the wait bound is gone.
#[test]
fn the_removed_wait_bound_flag_is_refused_whatever_else_is_given() {
    let expected = format!("--curve-max-wait-seconds: {WAIT_BOUND_REMOVED}");
    for value in ["0", "30", "300", "301", "30.5", "x"] {
        let wait = ["--curve-max-wait-seconds", value];
        let said = flag_settings("curve_flags_wait_gone", &wait).unwrap_err();
        assert_eq!(said, expected, "{value}");
    }
    let scratch = Scratch::new("curve_flags_wait_gone_bare");
    let mut bare = crate::support::without_agent_pool(&scratch);
    bare.extend(["--curve-max-wait-seconds", "30"].map(OsString::from));
    assert_eq!(parsed(bare).err().unwrap(), expected);
    let missing = scratch.path("absent.toml");
    let beside: Vec<OsString> = vec![
        "js-lease-server".into(),
        "--config".into(),
        missing.into_os_string(),
        "--curve-max-wait-seconds".into(),
        "30".into(),
    ];
    assert_eq!(parsed(beside).err().unwrap(), expected);
}

/// Asserts that `--curve-hosts` without `--agent-pool-config` is refused naming it, as
/// `--placement-curves` is. Catches a flag accepted where nothing reads it.
#[test]
fn the_curve_flags_refuse_a_start_with_no_pool() {
    let scratch = Scratch::new("curve_flags_no_pool");
    let mut bare = crate::support::without_agent_pool(&scratch);
    bare.extend(["--curve-hosts", "h-1"].map(OsString::from));
    let said = parsed(bare).err().unwrap();
    assert_eq!(said, "--curve-hosts: requires --agent-pool-config");
}

/// The refusal of `given` as a kind-curve mode, after what names the flag or key.
fn refused_kind(given: &str) -> String {
    format!("placement_kind_curves must be off, shadow or on; got {given:?}")
}

/// Asserts the flag's parse: absent it is `shadow`, and `off`, `shadow` and `on` are read as
/// given. Catches a default other than `shadow` and a flag that is not read.
#[test]
fn the_kind_flag_is_read_and_defaults_to_shadow() {
    let none = flag_settings("kind_flag_none", &[]).unwrap();
    assert_eq!(none.kinds, KindCurves::Shadow);
    for (given, mode) in [
        ("off", KindCurves::Off),
        ("shadow", KindCurves::Shadow),
        ("on", KindCurves::On),
    ] {
        let read = flag_settings("kind_flag_given", &["--placement-kind-curves", given]).unwrap();
        assert_eq!(read.kinds, mode, "{given}");
    }
}

/// Asserts that a capitalised value, a padded one and an empty one are refused by the flag with
/// the whole message naming `off`, `shadow` and `on` and quoting the value given, and that the
/// flag without `--agent-pool-config` is refused naming that one.
#[test]
fn the_kind_flag_refuses_any_other_value_and_a_start_with_no_pool() {
    let scratch = Scratch::new("kind_flag_refused");
    for bad in ["On", " on", "Shadow", ""] {
        let said = parsed(args(&scratch, &["--placement-kind-curves", bad]))
            .err()
            .unwrap();
        assert!(
            said.contains("'--placement-kind-curves <PLACEMENT_KIND_CURVES>'"),
            "{bad}: {said}"
        );
        assert!(said.contains(&refused_kind(bad)), "{bad}: {said}");
    }
    let mut bare = crate::support::without_agent_pool(&scratch);
    bare.extend(["--placement-kind-curves", "on"].map(OsString::from));
    let said = parsed(bare).err().unwrap();
    assert_eq!(
        said,
        "--placement-kind-curves: requires --agent-pool-config"
    );
}

/// Asserts the file's key: absent it is `shadow`; `"off"`, `"shadow"` and `"on"` are read as
/// given, in every curve mode, and the hosts beside it are kept. Catches a key that is not read.
#[test]
fn the_kind_key_is_read_from_the_file_and_defaults_to_shadow() {
    let absent = curve_settings("kind_key_absent", "").unwrap();
    assert_eq!(absent.kinds, KindCurves::Shadow);
    for (given, mode) in [
        ("off", KindCurves::Off),
        ("shadow", KindCurves::Shadow),
        ("on", KindCurves::On),
    ] {
        for curves in ["off", "shadow", "on"] {
            let extra = format!(
                "placement_curves = \"{curves}\"\nplacement_kind_curves = \"{given}\"\ncurve_hosts = [\"h-1\"]"
            );
            let read = curve_settings("kind_key_given", &extra).unwrap();
            assert_eq!(read.kinds, mode, "{curves} {given}");
            assert_eq!(read.hosts, hosts(&["h-1"]), "{curves} {given}");
        }
    }
}

/// Asserts that the flag gives what the key gives for the same value. Catches a flag and a key
/// that read a value differently.
#[test]
fn the_kind_flag_gives_what_the_key_gives() {
    for given in ["off", "shadow", "on"] {
        let key = format!("placement_kind_curves = \"{given}\"");
        let from_key = curve_settings("kind_keys_same", &key).unwrap();
        let from_flag =
            flag_settings("kind_flags_same", &["--placement-kind-curves", given]).unwrap();
        assert_eq!(from_flag, from_key, "{given}");
    }
}

/// Asserts the key's refusals, each by the whole message: `On`, `Shadow` and an empty value name
/// the three accepted values, and a value that is not a string is told so.
#[test]
fn the_kind_key_refuses_any_other_value() {
    for (value, given) in [("\"On\"", "On"), ("\"Shadow\"", "Shadow"), ("\"\"", "")] {
        let extra = format!("placement_kind_curves = {value}");
        let expected = format!("server.placement_kind_curves: {}", refused_kind(given));
        let said = curve_settings("kind_key_value", &extra);
        assert_eq!(said.unwrap_err(), expected, "{value}");
    }
    for value in ["true", "1"] {
        let extra = format!("placement_kind_curves = {value}");
        let expected = "server.placement_kind_curves: must be a string";
        let said = curve_settings("kind_key_type", &extra);
        assert_eq!(said.unwrap_err(), expected, "{value}");
    }
}

/// Asserts the memory host list through the file: absent is every host in every mode; a list
/// narrows the hosts that book memory by remaining maximum to those it names, in every mode, and
/// a named host with no `curve_hosts` is accepted (any host books by curve then); a name inside
/// a given `curve_hosts` is accepted. Catches a list read only under `on`, an absent list that
/// names no host, a list that does not narrow, and a check against `curve_hosts` that fires
/// when there is none.
#[test]
fn the_memory_host_list_names_the_hosts_that_book_memory_by_remaining_maximum() {
    let default = curve_settings("memory_hosts_default", "").unwrap();
    assert!(default.memory_hosts.books(&HostId::new("h-1").unwrap()));
    assert!(default.memory_hosts.books(&HostId::new("h-9").unwrap()));
    assert_eq!(default.memory_hosts.named().count(), 0);
    for mode in ["off", "shadow", "on"] {
        let extra = format!("placement_curves = \"{mode}\"\nmemory_curve_hosts = [\"h-9\"]");
        let alone = curve_settings("memory_hosts_alone", &extra).unwrap();
        assert!(
            alone.memory_hosts.books(&HostId::new("h-9").unwrap()),
            "{mode}"
        );
        assert!(
            !alone.memory_hosts.books(&HostId::new("h-1").unwrap()),
            "{mode}"
        );
        assert!(alone.hosts.books(&HostId::new("h-1").unwrap()), "{mode}");
        let extra = format!(
            "placement_curves = \"{mode}\"\ncurve_hosts = [\"h-1\", \"h-2\"]\nmemory_curve_hosts = [\"h-2\"]"
        );
        let inside = curve_settings("memory_hosts_inside", &extra).unwrap();
        assert!(
            inside.memory_hosts.books(&HostId::new("h-2").unwrap()),
            "{mode}"
        );
        assert!(
            !inside.memory_hosts.books(&HostId::new("h-1").unwrap()),
            "{mode}"
        );
    }
}

/// Asserts each refusal of the memory host list by its whole text, as the key and as the flag:
/// the curve list's refusals (twice, empty name, not a host id, an empty array, a value that is
/// not an array of strings) naming `server.memory_curve_hosts` or `--memory-curve-hosts`, and a
/// host a given curve list does not name, the first in id order, naming that list. Catches a
/// memory list that skips a check of the curve list and a refusal that names the wrong host or
/// the wrong key.
#[test]
fn the_memory_host_list_refuses_what_the_curve_list_refuses_and_a_host_outside_it() {
    let cases = [
        ("[\"a\", \"a\"]", "names \"a\" twice"),
        ("[\"a\", \"\"]", "holds an empty name"),
        ("[]", "must name at least one"),
        (
            "[\"Host\"]",
            "host id \"Host\" must be 1 to 63 characters of [a-z0-9._-]",
        ),
        ("\"h-1\"", "must be an array of strings"),
    ];
    for (value, said) in cases {
        let got = curve_settings("memory_hosts_bad", &format!("memory_curve_hosts = {value}"));
        assert_eq!(
            got.unwrap_err(),
            format!("server.memory_curve_hosts: {said}")
        );
    }
    let outside = "curve_hosts = [\"h-1\"]\nmemory_curve_hosts = [\"h-3\", \"h-1\", \"h-2\"]";
    let got = curve_settings("memory_hosts_outside", outside).unwrap_err();
    assert_eq!(
        got,
        "server.memory_curve_hosts: names \"h-2\", which server.curve_hosts does not name"
    );
    let by_flag = flag_settings(
        "memory_flags_outside",
        &[
            "--curve-hosts",
            "h-1",
            "--memory-curve-hosts",
            "h-3,h-1,h-2",
        ],
    );
    assert_eq!(
        by_flag.unwrap_err(),
        "--memory-curve-hosts: names \"h-2\", which --curve-hosts does not name"
    );
    let twice = flag_settings("memory_flags_twice", &["--memory-curve-hosts", "a,a"]);
    assert_eq!(
        twice.unwrap_err(),
        "--memory-curve-hosts: names \"a\" twice"
    );
}

/// Asserts that the flag gives what the key gives: `--memory-curve-hosts h-1,h-2` and the flag
/// given once for each host are `memory_curve_hosts = ["h-1", "h-2"]`, absent is every host, and
/// without `--agent-pool-config` the flag is refused naming it. Catches a flag that is not read,
/// a repeated flag that keeps only its last value, and a flag accepted where nothing reads it.
#[test]
fn the_memory_curve_flag_gives_what_the_key_gives() {
    let from_key = curve_settings("memory_keys", "memory_curve_hosts = [\"h-1\", \"h-2\"]");
    let from_key = from_key.unwrap();
    for given in [
        &["--memory-curve-hosts", "h-1,h-2"][..],
        &["--memory-curve-hosts", "h-1", "--memory-curve-hosts", "h-2"],
    ] {
        let from_flags = flag_settings("memory_flags", given).unwrap();
        assert_eq!(from_flags, from_key, "{given:?}");
    }
    let none = flag_settings("memory_flags_none", &[]).unwrap();
    assert_eq!(none.memory_hosts.named().count(), 0);
    assert!(none.memory_hosts.books(&HostId::new("h-1").unwrap()));
    let scratch = Scratch::new("memory_flag_no_pool");
    let mut bare = crate::support::without_agent_pool(&scratch);
    bare.extend(["--memory-curve-hosts", "h-1"].map(OsString::from));
    let said = parsed(bare).err().unwrap();
    assert_eq!(said, "--memory-curve-hosts: requires --agent-pool-config");
}
