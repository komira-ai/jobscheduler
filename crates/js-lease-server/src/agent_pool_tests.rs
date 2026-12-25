//! The tests of the pool file of `--agent-pool-config` ([`super`]).

use super::*;

const MINIMAL: &str = "name = \"mac\"\nclass = \"mac-host\"\nmax_machines = 4\n\
                       [shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n";

fn with(extra: &str) -> String {
    // Top-level keys go before the first table, so splice them in front.
    format!("{extra}\n{MINIMAL}")
}

/// The smallest pool file parses with the wire's default timing, and a full one
/// carries each setting through: the class, the shape with its GPU class and
/// capabilities, and the three durations. It catches a setting that is read and
/// dropped (a pool that ignores the operator's grace) and a default that drifts from
/// the wire's.
#[test]
fn a_pool_file_parses_with_defaults_and_with_every_setting() {
    let minimal = parse(MINIMAL).unwrap();
    let full = parse(
        "name = \"gpus\"\nclass = \"gpu-host\"\nmax_machines = 8\n\
         heartbeat_interval = \"10s\"\ngrace = \"1m\"\nlost_retention = \"2h\"\n\
         [shape]\ncpu_millis = 8000\nmemory_bytes = 1024\ngpus = 2\ngpu_class = \"nvidia-a100\"\n\
         [capabilities]\nisa = \"x86-64-v3\"\n",
    )
    .unwrap();
    let timing = minimal
        .clone()
        .with_timing(DEFAULT_HEARTBEAT_INTERVAL_MS, DEFAULT_GRACE_MS);
    assert_eq!(timing.unwrap(), minimal);
    let kept = minimal
        .clone()
        .with_lost_retention(DEFAULT_LOST_RETENTION_MS);
    assert_eq!(kept.unwrap(), minimal);
    assert_ne!(full, minimal);
    let retained = full.clone().with_lost_retention(7_200_000).unwrap();
    assert_eq!(retained, full);
    let timed = full.clone().with_timing(10_000, 60_000).unwrap();
    assert_eq!(timed, full);
}

/// The `exec` key sets the mode the pool's hosts run jobs in, and a file without it
/// leaves the pool requiring nothing of the host contract. It catches an `exec` that is
/// read and dropped, and a default that would refuse every agent that predates the
/// capabilities.
#[test]
fn exec_sets_the_host_contract_and_its_absence_leaves_none() {
    assert_eq!(parse(MINIMAL).unwrap().exec(), None);
    let container = parse(&with("exec = \"container\"")).unwrap();
    assert_eq!(container.exec(), Some(ExecMode::Container));
    let mac = parse(&with("exec = \"sandbox-exec\"")).unwrap();
    assert_eq!(mac.exec(), Some(ExecMode::SandboxExec));
}

/// Asserts that a pool whose capabilities name `scratch-quota` is refused at load when
/// its shape books no disk, whether `disk_bytes` is left out or written as zero, with
/// a reason naming both the key and the capability; and that the same file loads once
/// `disk_bytes` is above zero, with that disk in the pool's shape. It catches a loader
/// that accepts a quota pool with no disk, which would admit hosts and then refuse
/// every run for want of room.
#[test]
fn quota_pool_zero_disk_refused_at_load() {
    let quota = "[capabilities]\nscratch-quota = \"project\"\n";
    let absent = parse(&format!("{MINIMAL}{quota}")).unwrap_err();
    let zero = parse(&format!("{MINIMAL}disk_bytes = 0\n{quota}")).unwrap_err();
    for reason in [absent, zero] {
        assert!(reason.contains("shape.disk_bytes"), "{reason}");
        assert!(reason.contains("scratch-quota"), "{reason}");
    }
    let loaded = parse(&format!("{MINIMAL}disk_bytes = 1073741824\n{quota}")).unwrap();
    let resources = Resources::new(4000, 8_589_934_592, 0, None).unwrap();
    let shape = Shape::new(
        resources.with_disk_bytes(1 << 30),
        BTreeMap::from([("scratch-quota".to_owned(), "project".to_owned())]),
    );
    let name = ProviderId::new("mac").unwrap();
    let built = PoolConfig::new(name, class("mac-host").unwrap(), shape, 4)
        .with_memory_percent(MemoryPercent::POOL_DEFAULT);
    assert_eq!(loaded, built);
}

/// Asserts that a pool that does not name `scratch-quota` loads with `disk_bytes`
/// left out and equals the pool built with a shape of no disk (a pool that books no
/// disk), that `disk_bytes` set on it is carried into the shape, and that a value
/// above the wire's maximum is refused by name. It catches a disk key read and
/// dropped, and a floor no hello could meet.
#[test]
fn disk_bytes_is_optional_carried_and_bounded() {
    let none = parse(MINIMAL).unwrap();
    assert_eq!(none, parse(&format!("{MINIMAL}disk_bytes = 0\n")).unwrap());
    let sized = parse(&format!("{MINIMAL}disk_bytes = 4096\n")).unwrap();
    assert_ne!(sized, none);
    let resources = Resources::new(4000, 8_589_934_592, 0, None).unwrap();
    let shape = Shape::new(resources.with_disk_bytes(4096), BTreeMap::new());
    let name = ProviderId::new("mac").unwrap();
    assert_eq!(
        sized,
        PoolConfig::new(name, class("mac-host").unwrap(), shape, 4)
            .with_memory_percent(MemoryPercent::POOL_DEFAULT)
    );
    let max = limits::MAX_DISK_BYTES;
    assert!(parse(&format!("{MINIMAL}disk_bytes = {max}\n")).is_ok());
    let over = parse(&format!("{MINIMAL}disk_bytes = {}\n", max + 1)).unwrap_err();
    assert!(over.contains("shape.disk_bytes"), "{over}");
}

/// `memory_schedulable_percent` cuts the memory of `[shape]` the pool books, rounding
/// down, and leaves the memory of the shape itself whole; a file without it books 100 percent
/// of it ([`MemoryPercent::POOL_DEFAULT`]); 0, 101, -1, a word and 90.5 are refused naming
/// the key; the key placed after `[shape]` is a key of that table and refused. It catches a percent read and dropped, one that cuts the
/// shape instead of the booking, and one that rounds up.
#[test]
fn the_memory_percent_cuts_what_is_booked_and_not_the_shape() {
    let whole = parse(MINIMAL).unwrap().memory_headroom();
    assert_eq!(whole.percent(), MemoryPercent::POOL_DEFAULT);
    assert_eq!(whole.percent().get(), 100);
    assert_eq!(whole.bookable_bytes(), 8_589_934_592);
    let cut = parse(&with("memory_schedulable_percent = 80")).unwrap();
    assert_eq!(cut.memory_headroom().configured_bytes(), 8_589_934_592);
    assert_eq!(cut.memory_headroom().percent().get(), 80);
    assert_eq!(cut.memory_headroom().bookable_bytes(), 6_871_947_673);
    assert_eq!(cut.memory_percent().get(), 80);
    for bad in ["0", "101"] {
        let said = parse(&with(&format!("memory_schedulable_percent = {bad}"))).unwrap_err();
        assert_eq!(said, "memory_schedulable_percent must be from 1 to 100");
    }
    for bad in ["-1", "\"ninety\"", "90.5"] {
        let said = parse(&with(&format!("memory_schedulable_percent = {bad}"))).unwrap_err();
        assert!(said.contains("memory_schedulable_percent"), "{bad}: {said}");
    }
    let inside = format!("{MINIMAL}memory_schedulable_percent = 90\n");
    let said = parse(&inside).unwrap_err();
    assert!(said.contains("memory_schedulable_percent"), "{said}");
}

/// A file in the temp directory that is removed when the guard drops, so a failing
/// assertion does not leave it behind.
struct TempFile(std::path::PathBuf);

impl TempFile {
    fn new(key: &str, text: &str) -> Self {
        let name = format!("js-pool-{key}-{}.toml", std::process::id());
        let path = std::env::temp_dir().join(name);
        std::fs::write(&path, text).unwrap();
        Self(path)
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// Asserts the class names: `whole-node` loads as the shipped whole-node class
/// (`Whole`) and `gpu-host` as the shipped GPU class (`BookAll`, one GPU minimum),
/// and any other id loads as `BookAll` with no minimum. It also asserts that a pool
/// file naming each class parses to a pool that leases exactly that class. A defect
/// that dropped a shipped name would load it as `BookAll` with no minimum, and one
/// that swapped the two would change the admission.
#[test]
fn class_names_load_the_shipped_classes() {
    let whole = class("whole-node").unwrap();
    assert_eq!(whole, ResourceClass::whole_node());
    assert_eq!(whole.admission(), &Admission::Whole);
    let gpu = class("gpu-host").unwrap();
    assert_eq!(gpu, ResourceClass::gpu_host());
    assert_eq!(gpu.admission(), &Admission::BookAll);
    assert_eq!(gpu.min_gpus(), 1);
    let other = class("mac-host").unwrap();
    assert_eq!(other.admission(), &Admission::BookAll);
    assert_eq!(other.min_gpus(), 0);
    for (name, expected) in [("whole-node", whole), ("gpu-host", gpu)] {
        let shape = Shape::new(
            Resources::new(4000, 8_589_934_592, 0, None).unwrap(),
            BTreeMap::new(),
        );
        let pool = PoolConfig::new(ProviderId::new("mac").unwrap(), expected, shape, 4)
            .with_memory_percent(MemoryPercent::POOL_DEFAULT);
        // A `Whole` class takes the dedicated defaults; a `BookAll` one takes none.
        let pool = match name {
            "whole-node" => pool
                .with_whole_node(WholeNodeConfig::dedicated(Some(4)))
                .unwrap(),
            _ => pool,
        };
        assert_eq!(parse(&MINIMAL.replace("mac-host", name)).unwrap(), pool);
    }
}

/// Every mistake is refused with a reason that names the setting: an unknown key, a
/// bad name or class, a machine count of zero or above the cap, a shape above the
/// wire's caps or with a GPU class that does not match, capabilities the wire could
/// not carry, and durations that do not parse or that break the wire's grace rule.
/// It catches a file that starts a pool no host could ever join.
#[test]
fn mistakes_are_refused_by_name() {
    let long = "x".repeat(limits::MAX_CAPABILITY_KEY_LEN + 1);
    let many = (0..=limits::MAX_CAPABILITIES)
        .map(|n| format!("k{n} = \"v\"\n"))
        .collect::<String>();
    let cases = [
        (with("speed = 1"), "speed"),
        (MINIMAL.replace("\"mac\"", "\"Mac Pool\""), "name"),
        (MINIMAL.replace("\"mac-host\"", "\"No Good\""), "class"),
        (
            MINIMAL.replace("max_machines = 4", "max_machines = 0"),
            "max_machines",
        ),
        (
            MINIMAL.replace("max_machines = 4", "max_machines = 999999"),
            "max_machines",
        ),
        (MINIMAL.replace("4000", "99999999999"), "shape.cpu_millis"),
        (
            MINIMAL.replace("8589934592", "99999999999999999"),
            "shape.memory_bytes",
        ),
        (
            format!("{MINIMAL}gpus = 999\ngpu_class = \"a\"\n"),
            "shape.gpus",
        ),
        (format!("{MINIMAL}gpus = 1\n"), "shape:"),
        (
            format!("{MINIMAL}[capabilities]\n{long} = \"v\"\n"),
            "capabilities",
        ),
        (format!("{MINIMAL}[capabilities]\n{many}"), "capabilities"),
        (with("grace = \"soon\""), "grace"),
        (with("heartbeat_interval = \"0s\""), "heartbeat_interval"),
        (with("grace = \"5s\""), "heartbeat_interval and grace"),
        (with("lost_retention = \"1s\""), "lost_retention"),
        (with("lost_retention = \"later\""), "lost_retention"),
        (with("exec = \"vm\""), "exec: unknown execution mode"),
        (with("exec = \"\""), "known: container, sandbox-exec"),
        (String::from("name = ["), "TOML"),
    ];
    for (text, names) in cases {
        let reason = parse(&text).unwrap_err();
        let named = reason.contains(names) | (names == "TOML");
        assert!(named, "{names}: {reason}");
    }
    let value_long = MINIMAL.to_string()
        + "[capabilities]\nk = \""
        + &"v".repeat(limits::MAX_CAPABILITY_VALUE_LEN + 1)
        + "\"\n";
    assert!(parse(&value_long).unwrap_err().contains("capabilities"));
}

/// A pool may name the `bundle` capability with a value up to the wire's longer cap for
/// that key and no further, and any other key stays at the common cap. It catches a
/// pool that could never be met by a hello, and a cap raised for every key.
#[test]
fn the_bundle_capability_has_its_own_value_cap() {
    let with = |key: &str, len: usize| {
        MINIMAL.to_string() + "[capabilities]\n" + key + " = \"" + &"v".repeat(len) + "\"\n"
    };
    let top = limits::MAX_BUNDLE_CAPABILITY_VALUE_LEN;
    assert!(parse(&with("bundle", top)).is_ok());
    assert!(parse(&with("bundle", top + 1)).is_err());
    assert!(parse(&with("other", limits::MAX_CAPABILITY_VALUE_LEN + 1)).is_err());
}

/// A duration too long to count in milliseconds is refused with the field's name
/// rather than wrapped.
#[test]
fn a_duration_that_overflows_milliseconds_is_refused() {
    let text = Some("18446744073709551615s".to_string());
    assert!(millis("grace", text, 0).unwrap_err().starts_with("grace:"));
}

/// Asserts that the heartbeat interval takes milliseconds down to the wire's 250 ms
/// minimum and no lower, naming the field below it, and that second-based values read
/// as before. It catches an `ms` suffix that is refused, a minimum that drifts from
/// the wire's, and a unit scaled wrongly (`1s` read as 1 ms, or `250ms` as 250 s).
#[test]
fn heartbeat_interval_takes_milliseconds_down_to_the_wire_minimum() {
    let base = parse(MINIMAL).unwrap();
    let cases = [
        ("250ms", 250),
        ("1500ms", 1500),
        ("10s", 10_000),
        ("10", 10_000),
    ];
    for (text, millis) in cases {
        let got = parse(&with(&format!(
            "heartbeat_interval = \"{text}\"\ngrace = \"1m\""
        )))
        .unwrap();
        let want = base.clone().with_timing(millis, 60_000).unwrap();
        assert_eq!(got, want, "{text}");
    }
    let low = "heartbeat_interval = \"249ms\"\ngrace = \"1m\"";
    let refused = parse(&with(low)).unwrap_err();
    assert!(refused.contains("heartbeat_interval"), "{refused}");
}

fn whole(extra: &str) -> String {
    with(extra).replace("mac-host", "whole-node")
}

fn book(_: &str) -> Result<ResourceClass, String> {
    let id = ClassId::new("mixed").unwrap();
    Ok(ResourceClass::new(
        id,
        Admission::Book(Default::default()),
        0,
    ))
}

/// A whole-node pool file with no whole-node key takes the dedicated defaults of the
/// design's table, key by key (so a changed default fails), and a file with every key
/// carries each one through. It catches a key read and dropped, a default that
/// drifts, and a unit slip (minutes read as seconds).
#[test]
fn a_whole_node_pool_takes_the_tables_defaults_and_every_key() {
    let pool = parse(&whole("")).unwrap();
    let w = pool.whole_node().unwrap();
    assert_eq!(*w, WholeNodeConfig::dedicated(Some(4)));
    assert_eq!(
        (w.max_whole_node, w.max_draining, w.keep_for_ordinary),
        (Some(4), 1, 0)
    );
    assert_eq!(
        (w.max_whole_node_per_consumer, w.allow_last_capable),
        (None, false)
    );
    assert_eq!((w.drain_after_ms, w.drain_deadline_ms), (0, None));
    assert_eq!((w.max_reserve_attempts, w.max_replace), (2, 3));
    assert_eq!(w.prepare_timeout_ms, 600_000);
    let all = parse(&whole(
        "max_whole_node = 3\nmax_draining = 2\nmax_whole_node_per_consumer = 1\n\
         keep_for_ordinary = 0\nallow_last_capable = true\ndrain_after = \"1m\"\n\
         drain_deadline = \"2h\"\nreserve_backoff = \"30s\"\nmax_reserve_attempts = 5\n\
         prepare_timeout = \"20m\"\nmax_replace = 7\nregain_grace = \"45\"",
    ))
    .unwrap();
    let expected = WholeNodeConfig {
        max_whole_node: Some(3),
        max_draining: 2,
        max_whole_node_per_consumer: Some(1),
        keep_for_ordinary: 0,
        allow_last_capable: true,
        drain_after_ms: 60_000,
        drain_deadline_ms: Some(7_200_000),
        reserve_backoff_ms: 30_000,
        max_reserve_attempts: 5,
        prepare_timeout_ms: 1_200_000,
        max_replace: 7,
        regain_grace_ms: 45_000,
    };
    assert_eq!(all.whole_node(), Some(&expected));
}

/// Asserts that `max_reserve_attempts`, deprecated and ignored, is still accepted: a
/// pool file that sets it to 5 loads and the value lands in the config, a file that
/// leaves it out gets the default, and zero is still refused by name. It catches a
/// build that refuses an older pool file for a key it no longer acts on.
#[test]
fn deprecated_max_reserve_attempts_still_parses_and_does_nothing() {
    let set = parse(&whole("max_reserve_attempts = 5")).unwrap();
    assert_eq!(set.whole_node().unwrap().max_reserve_attempts, 5);
    let unset = parse(&whole("")).unwrap();
    assert_eq!(unset.whole_node().unwrap().max_reserve_attempts, 2);
    let zero = parse(&whole("max_reserve_attempts = 0")).unwrap_err();
    assert!(zero.contains("max_reserve_attempts"), "{zero}");
}

/// Asserts that each deprecated whole-node key a pool file sets loads and is named in
/// one warning, by its exact text and in key order, whatever its value (zero too),
/// that a file setting neither has no warning, and that through `read` such a file
/// loads as it parses, with the same warnings, and logs each as one WARN line naming the
/// file, in key order, and no other warning. It catches a deprecated key refused, a
/// warning lost or given for a key the file leaves out, and `drain_after` read again.
#[test]
fn deprecated_whole_node_keys_load_with_one_warning_each() {
    let after = "drain_after is deprecated and does nothing: a whole-node request \
                 reserves a host at once (drop the key)";
    let attempts = "max_reserve_attempts is deprecated and does nothing: a reservation \
                    is never given up (drop the key)";
    let notes = |text: &str| parse_file(&whole(text), class).unwrap().deprecated;
    assert_eq!(notes(""), Vec::<String>::new());
    assert_eq!(notes("drain_after = \"1m\""), [after]);
    assert_eq!(notes("max_reserve_attempts = 5"), [attempts]);
    let both = "drain_after = \"0\"\nmax_reserve_attempts = 1";
    assert_eq!(notes(both), [after, attempts]);
    crate::api::rig::process_sink();
    let lines = crate::api::rig::Lines::default();
    let scope = tracing::subscriber::set_default(
        tracing_subscriber::fmt()
            .with_writer(lines.clone())
            .with_ansi(false)
            .finish(),
    );
    let text = whole("drain_after = \"30s\"\nmax_reserve_attempts = 3");
    let file = TempFile::new("deprecated-keys", &text);
    let loaded = read(&file.0).unwrap();
    drop(scope);
    assert_eq!(loaded.pool, parse(&text).unwrap());
    assert_eq!(loaded.deprecated, [after, attempts]);
    let logged = lines.take();
    let path = file.0.display();
    let warned: Vec<&str> = logged
        .lines()
        .filter(|line| line.contains(" WARN "))
        .collect();
    assert_eq!(warned.len(), 2, "{logged}");
    for (line, note) in warned.iter().zip([after, attempts]) {
        assert!(line.ends_with(&format!("{path}: {note}")), "{logged}");
    }
}

/// A pool file written before the whole-node keys loads unchanged in every old field:
/// a `gpu-host` file (class `BookAll`) equals the pool built from the old settings
/// alone, with no whole-node settings, exactly as merged; and it refuses whole-node
/// keys, which need the `whole-node` class.
#[test]
fn old_pool_files_load_unchanged() {
    let old = "name = \"gpus\"\nclass = \"gpu-host\"\nmax_machines = 8\n\
               [shape]\ncpu_millis = 8000\nmemory_bytes = 1024\ngpus = 1\ngpu_class = \"a\"\n";
    let loaded = parse(old).unwrap();
    let shape = Shape::new(
        Resources::new(8000, 1024, 1, Some("a".to_string())).unwrap(),
        BTreeMap::new(),
    );
    let name = ProviderId::new("gpus").unwrap();
    let built = PoolConfig::new(name, ResourceClass::gpu_host(), shape, 8)
        .with_memory_percent(MemoryPercent::POOL_DEFAULT);
    assert_eq!(loaded, built);
    assert_eq!(loaded.whole_node(), None);
    let keyed = parse(&format!("max_whole_node = 2\n{old}")).unwrap_err();
    assert!(keyed.contains("whole-node class"), "{keyed}");
    assert_eq!(parse(MINIMAL).unwrap().whole_node(), None);
}

/// A pool file that names `join_token_file` still loads, whatever the path is (a path that
/// does not exist, or that nothing could read, is not looked at), and says that it named
/// it; a file that does not name it says so too. It catches a read of the retired key that
/// refuses a file for a path it no longer uses, and one that loses the note for the start.
#[test]
fn a_retired_join_token_file_key_loads_unread_and_is_noted() {
    let named = with("join_token_file = \"/nowhere/at/all\"");
    let plain = parse_file(MINIMAL, class).unwrap();
    let kept = parse_file(&named, class).unwrap();
    assert!(!plain.names_join_token_file);
    assert!(kept.names_join_token_file);
    assert_eq!(kept.pool, plain.pool);
}

/// A dedicated pool that allows fewer whole hosts than machines loads, and the
/// surplus is reported as a warning text that counts the idle hosts; a pool with no
/// surplus reports nothing. Through `read` the same file still loads and the warning
/// is a log line, not an error.
#[test]
fn a_surplus_is_a_warning_not_an_error() {
    let pool = parse(&whole("max_whole_node = 1")).unwrap();
    let note = surplus_warning(&pool).unwrap();
    assert!(note.contains("3 host(s)"), "{note}");
    assert_eq!(surplus_warning(&parse(&whole("")).unwrap()), None);
    // A call with no subscriber skips evaluating its fields, so the warning would go
    // unrun; this one runs it and drops the line.
    let scope = tracing::subscriber::set_default(
        tracing_subscriber::fmt()
            .with_writer(std::io::sink)
            .finish(),
    );
    for (key, text) in [
        ("surplus", whole("max_whole_node = 1")),
        ("full", whole("")),
    ] {
        let file = TempFile::new(key, &text);
        assert_eq!(read(&file.0).unwrap().pool, parse(&text).unwrap());
    }
    drop(scope);
}

/// `read` names its flag and the path when the file is missing and when its text is
/// not a pool, so the operator learns which file and why. It catches a start-up
/// error that drops the path or the reason.
#[test]
fn a_file_that_cannot_be_read_or_parsed_is_refused_with_its_path() {
    let dir = std::env::temp_dir();
    let missing = dir.join(format!("js-pool-missing-{}.toml", std::process::id()));
    let err = read(&missing).unwrap_err();
    assert_eq!(err.flag(), "--agent-pool-config");
    assert!(
        err.to_string().contains(&*missing.to_string_lossy()),
        "{err}"
    );
    let bad = TempFile::new("bad", "speed = 1\n");
    let err = read(&bad.0).unwrap_err();
    let shown = err.to_string();
    assert!(shown.contains(&*bad.0.to_string_lossy()), "{shown}");
    assert!(shown.contains("speed"), "{shown}");
}

/// Every whole-node mistake is refused and names the key: a zero maximum or count, a
/// zero duration where zero means nothing, a kept host in a dedicated pool, whole-node
/// keys on a class that books all, the removed `max_draining_fraction`, and a bad
/// duration. `drain_after` accepts zero in each spelling, because zero reserves at
/// once.
#[test]
fn whole_node_mistakes_are_refused_by_name() {
    let cases = [
        (whole("max_whole_node = 0"), "max_whole_node"),
        (whole("max_draining = 0"), "max_draining"),
        (
            whole("max_whole_node_per_consumer = 0"),
            "max_whole_node_per_consumer",
        ),
        (whole("max_reserve_attempts = 0"), "max_reserve_attempts"),
        (whole("max_replace = 0"), "max_replace"),
        (whole("keep_for_ordinary = 1"), "keep_for_ordinary"),
        (whole("reserve_backoff = \"0s\""), "reserve_backoff"),
        (whole("prepare_timeout = \"0\""), "prepare_timeout"),
        (whole("regain_grace = \"0m\""), "regain_grace"),
        (whole("drain_deadline = \"0\""), "drain_deadline"),
        (whole("drain_deadline = \"soon\""), "drain_deadline"),
        (whole("drain_after = \"soon\""), "drain_after"),
        (whole("drain_after = \"0ms\""), "drain_after"),
        (whole("drain_after = \"0smh\""), "drain_after"),
        (
            whole("max_draining_fraction = 0.5"),
            "max_draining_fraction",
        ),
        (with("max_draining = 2"), "whole-node class"),
        (whole("max_whole_node = 5"), "max_whole_node"),
    ];
    for (text, names) in cases {
        let reason = parse(&text).unwrap_err();
        assert!(reason.contains(names), "{names}: {reason}");
    }
    let above = parse(&whole("max_whole_node = 5")).unwrap_err();
    assert!(above.contains("max_whole_node"), "{above}");
    assert!(above.contains("max_machines"), "{above}");
    assert!(parse(&whole("max_whole_node = 4")).is_ok());
    for zero in ["0", "0s", "0m", "0h"] {
        let pool = parse(&whole(&format!("drain_after = \"{zero}\""))).unwrap();
        assert_eq!(pool.whole_node().unwrap().drain_after_ms, 0);
    }
}

/// A mixed pool (class admitted `Book`) is validated and then refused with one exact
/// message: a file that fits, a file with no `max_whole_node`, and a file over the
/// ceiling (which is refused for the ceiling first). It catches a mixed pool that
/// loads and is silently served as something else.
#[test]
fn a_mixed_pool_is_validated_then_refused_as_not_served() {
    let mixed = |extra: &str| parse_with(&with(extra), book).unwrap_err();
    assert_eq!(mixed("max_whole_node = 3"), MIXED_UNSERVED);
    assert_eq!(mixed(""), MIXED_UNSERVED);
    assert!(mixed("max_whole_node = 4").contains("max_machines"));
    assert!(mixed("max_whole_node = 0").contains("max_whole_node"));
    assert_eq!(
        MIXED_UNSERVED,
        "a mixed pool (a class that books part of a host) is not served by this server yet"
    );
}

/// A pool's `share_class` is read as a class that books part of a host, served beside
/// the pool's class; one with the pool's own name, and one that is not a class id, are
/// refused naming the key. It catches the key dropped, or read as a whole-host class.
#[test]
fn a_share_class_is_read_beside_the_pools_class() {
    let pool = parse(&whole("share_class = \"share\"")).unwrap();
    let share = pool.share_class().unwrap();
    assert_eq!(share.id().as_str(), "share");
    assert!(matches!(share.admission(), Admission::Book(_)));
    assert!(parse(&whole("")).unwrap().share_class().is_none());
    assert_eq!(
        parse(&with("share_class = \"mac-host\"")).unwrap_err(),
        "share_class: must name a class that books part of a host, other than the pool's class"
    );
    let bad = parse(&whole("share_class = \"Not An Id\"")).unwrap_err();
    assert!(bad.starts_with("share_class: "), "{bad}");
}

/// A `share_class` that names a shipped class is refused naming the key, whatever the
/// pool's own class: `whole-node` and `gpu-host` keep their whole-host meaning. It
/// catches a shipped name served as a class that shares a host.
#[test]
fn a_share_class_may_not_name_a_shipped_class() {
    for (pool, shipped) in [
        ("mac-host", "whole-node"),
        ("mac-host", "gpu-host"),
        ("whole-node", "gpu-host"),
    ] {
        let text = with(&format!("share_class = \"{shipped}\"")).replace("mac-host", pool);
        let refused = parse(&text).unwrap_err();
        let want = format!("share_class: \"{shipped}\" is a shipped class that books a whole host");
        assert_eq!(refused, want, "class {pool}");
    }
}

/// [`MINIMAL`] without its `max_machines` line.
fn uncapped(text: &str) -> String {
    let file = text.replace("max_machines = 4\n", "");
    assert!(!file.contains("max_machines"), "{file}");
    file
}

/// Asserts that a pool file that leaves `max_machines` out loads as the pool with no machine
/// cap, every other setting as the file says, and that it differs from the same file with the
/// key. It catches an absent key refused (an older reading), defaulted to some count, or loaded
/// as a cap of zero.
#[test]
fn a_pool_file_without_max_machines_loads_with_no_machine_cap() {
    let loaded = parse(&uncapped(MINIMAL)).unwrap();
    let shape = Shape::new(
        Resources::new(4000, 8_589_934_592, 0, None).unwrap(),
        BTreeMap::new(),
    );
    let name = ProviderId::new("mac").unwrap();
    let built = PoolConfig::uncapped(name, class("mac-host").unwrap(), shape)
        .with_memory_percent(MemoryPercent::POOL_DEFAULT);
    assert_eq!(loaded, built);
    assert_ne!(loaded, parse(MINIMAL).unwrap());
    assert_eq!(loaded.whole_surplus(), 0);
    let gpus = "name = \"gpus\"\nclass = \"gpu-host\"\n\
                [shape]\ncpu_millis = 8000\nmemory_bytes = 1024\ngpus = 1\ngpu_class = \"a\"\n";
    assert!(parse(gpus).is_ok());
}

/// Asserts that a `max_machines` the file names is still held to 1 to [`MAX_MACHINES`]: both
/// ends load, and zero and one past the top are refused with the exact reason. It catches a
/// range check dropped with the key made optional.
#[test]
fn a_named_max_machines_is_still_held_to_its_range() {
    for most in [1, MAX_MACHINES] {
        let text = MINIMAL.replace("max_machines = 4", &format!("max_machines = {most}"));
        assert!(parse(&text).is_ok(), "{most}");
    }
    for most in [0, MAX_MACHINES + 1] {
        let text = MINIMAL.replace("max_machines = 4", &format!("max_machines = {most}"));
        let refused = parse(&text).unwrap_err();
        assert_eq!(refused, "max_machines must be from 1 to 262144", "{most}");
    }
}

/// Asserts that a pool file of class `whole-node` that leaves `max_machines` out loads: with no
/// whole-node key it takes the dedicated defaults with no `max_whole_node` (every host that
/// joined may be whole), with no surplus to warn of; `max_whole_node = 2` and
/// `prepare_timeout` are carried as set, a `max_whole_node` far above any machine count is not
/// held to one, and a zero `max_whole_node` or `keep_for_ordinary` on it is still refused by
/// name. A mixed pool with `max_whole_node` and no `max_machines` passes the whole-node checks
/// and is refused only as not served. It catches the old refusal for the missing key, an
/// uncapped pool given a count of its own, and a check dropped with the key.
#[test]
fn a_whole_node_pool_file_without_max_machines_loads() {
    let bare = parse(&uncapped(&whole(""))).unwrap();
    assert_eq!(
        *bare.whole_node().unwrap(),
        WholeNodeConfig::dedicated(None)
    );
    assert_eq!(bare.whole_node().unwrap().max_whole_node, None);
    assert_eq!(bare.whole_surplus(), 0);
    assert_eq!(surplus_warning(&bare), None);
    let two = parse(&uncapped(&whole("max_whole_node = 2"))).unwrap();
    assert_eq!(two.whole_node().unwrap().max_whole_node, Some(2));
    assert_eq!(two.whole_surplus(), 0);
    let slow = parse(&uncapped(&whole("prepare_timeout = \"20m\""))).unwrap();
    let slow = slow.whole_node().unwrap();
    assert_eq!(
        (slow.max_whole_node, slow.prepare_timeout_ms),
        (None, 1_200_000)
    );
    let many = parse(&uncapped(&whole("max_whole_node = 1000000"))).unwrap();
    assert_eq!(many.whole_node().unwrap().max_whole_node, Some(1_000_000));
    for (extra, names) in [
        ("max_whole_node = 0", "max_whole_node must be at least 1"),
        (
            "keep_for_ordinary = 1",
            "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
        ),
    ] {
        let refused = parse(&uncapped(&whole(extra))).unwrap_err();
        assert_eq!(refused, names, "{extra}");
    }
    let mixed = |extra: &str| parse_with(&uncapped(&with(extra)), book).unwrap_err();
    assert_eq!(mixed("max_whole_node = 2"), MIXED_UNSERVED);
    assert_eq!(mixed(""), MIXED_UNSERVED);
}
