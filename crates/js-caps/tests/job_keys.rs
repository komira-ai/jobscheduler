//! The capability keys a job request can require of a host: `disk-gib`, `exec`,
//! `os_version`, `unix-sockets` and `local-mounts`.

use js_caps::{
    Consumable, DETECTED_KEYS, DISK_GIB, EXEC, FLAG_SET, FUSE_DEVICE, FUSE_JOBS, FUSE_URING,
    LAYERED_ROOTFS, LOCAL_MOUNTS, NodeCaps, OS_VERSION, ReportError, Request, RequestError,
    UNIX_SOCKETS, Unmet, VM_MOUNTS, XCODE,
};

fn req(props: &[(&str, &str)]) -> Result<Request, RequestError> {
    Request::parse(props.iter().copied())
}

/// A node reporting `entries` beside an arch.
fn node(entries: &[(&str, &str)]) -> Result<NodeCaps, ReportError> {
    let arch = [("arch", "x86_64")];
    NodeCaps::from_report(arch.iter().chain(entries).copied())
}

/// Asserts that the keys are the ones the design names, and that an operator cannot set
/// either (both are detected).
#[test]
fn the_keys_are_named_and_detected() {
    assert_eq!((DISK_GIB, EXEC), ("disk-gib", "exec"));
    assert!(DETECTED_KEYS.contains(&DISK_GIB));
    assert!(DETECTED_KEYS.contains(&EXEC));
    assert_eq!(Consumable::DiskGib.to_string(), "disk-gib");
}

/// Asserts that a request naming disk and mode is parsed, and that it reads back as the
/// same pairs.
#[test]
fn disk_and_exec_parse_and_round_trip() {
    let pairs = [("disk-gib", "200"), ("exec", "sandbox-exec")];
    let request = req(&pairs).unwrap();
    let back = request.properties();
    let again: Vec<(&str, &str)> = back.iter().map(|(k, v)| (*k, v.as_str())).collect();
    assert_eq!(Request::parse(again.iter().copied()).unwrap(), request);
    assert_eq!(request.exact("exec"), Some("sandbox-exec"));
    assert!(again.contains(&("disk-gib", "200")));
}

/// Asserts that a disk that is not a whole number, a mode that is not named, and a key
/// given twice are refused, each naming the key.
#[test]
fn bad_values_and_repeats_are_refused() {
    for value in ["", "-1", "1.5", "ten"] {
        let bad = RequestError::BadValue {
            key: "disk-gib".into(),
            value: value.into(),
        };
        assert_eq!(req(&[("disk-gib", value)]), Err(bad));
    }
    for value in ["", "Container", "vm"] {
        let bad = RequestError::BadValue {
            key: "exec".into(),
            value: value.into(),
        };
        assert_eq!(req(&[("exec", value)]), Err(bad));
    }
    let twice = req(&[("disk-gib", "1"), ("disk-gib", "2")]);
    assert_eq!(twice, Err(RequestError::Repeated("disk-gib".into())));
    let twice = req(&[("exec", "container"), ("exec", "container")]);
    assert_eq!(twice, Err(RequestError::Repeated("exec".into())));
}

/// Asserts that disk is a minimum with the exact edge accepted, that a node reporting no
/// disk has none, and that the miss is named like any other.
#[test]
fn disk_is_a_minimum_and_a_miss_is_named() {
    let have = node(&[("disk-gib", "100")]).unwrap();
    assert!(req(&[("disk-gib", "99")]).unwrap().matches(&have));
    assert!(req(&[("disk-gib", "100")]).unwrap().matches(&have));
    let more = req(&[("disk-gib", "101")]).unwrap();
    assert_eq!(
        more.unmet(&have),
        [Unmet::Consumable {
            what: Consumable::DiskGib,
            want: 101,
            have: 100
        }]
    );
    assert_eq!(more.unmet(&have)[0].to_string(), "disk-gib>=101 (has 100)");
    let bare = node(&[]).unwrap();
    assert!(!req(&[("disk-gib", "1")]).unwrap().matches(&bare));
    assert!(req(&[("disk-gib", "0")]).unwrap().matches(&bare));
}

/// Asserts that a mode is matched against the one the node reports, and that a node
/// reporting none matches no request for a mode while a request for none matches all.
#[test]
fn exec_is_matched_against_the_reported_mode() {
    let container = node(&[("exec", "container")]).unwrap();
    let mac = node(&[("exec", "sandbox-exec")]).unwrap();
    let bare = node(&[]).unwrap();
    let sandbox = req(&[("exec", "sandbox-exec")]).unwrap();
    assert!(sandbox.matches(&mac));
    assert!(!sandbox.matches(&container));
    assert!(!sandbox.matches(&bare));
    assert_eq!(
        sandbox.unmet(&container),
        [Unmet::Exact {
            key: "exec",
            want: "sandbox-exec"
        }]
    );
    assert!(Request::default().matches(&container));
}

/// Asserts that a report whose disk is not a whole number is refused, as every countable
/// entry is.
#[test]
fn a_report_with_a_bad_disk_is_refused() {
    assert!(node(&[("disk-gib", "lots")]).is_err());
}

/// Asserts that the detected keys are exactly these, and that a request may name only
/// `disk-gib`, `exec`, `layered-rootfs`, `vm-mounts`, `fuse-device`, `fuse-jobs`, `fuse-uring`, `os_version`, `xcode`,
/// `unix-sockets` and `local-mounts` of them (the layered root because the server asks for it
/// of a job with layers, mounts or host ports, `vm-mounts` of a VM job with mounts, the FUSE keys of a job that needs the FUSE
/// device, `os_version` of a job that asks for a least macOS, `xcode` of a job that names a
/// build, the last two of a native job that asks for Unix sockets or for a mount): each of the
/// others is refused as an unknown key, naming it. It catches a detected key
/// added without the agent detecting it, and a host
/// property a request could ask for though no agent reports it, so that a job naming it
/// could be placed nowhere.
#[test]
fn a_request_names_only_some_detected_keys() {
    let detected = [
        "runtime",
        "gpu-toolkit",
        "gpu-passthrough",
        "exec",
        "disk-gib",
        "memory-cap-bytes",
        "swap-bytes",
        "zswap",
        "compressor",
        "run-files",
        "scratch-quota",
        "scratch-default-gib",
        "bundle",
        "bundle-root",
        "layered-rootfs",
        "vm-mounts",
        "fuse-device",
        "fuse-jobs",
        "fuse-uring",
        "local-mounts",
        "unix-sockets",
        "os_version",
        "xcode",
        "full-disk-access",
        "open-files-budget",
        "open-files-default",
        "open-files-per-job",
    ];
    assert_eq!(DETECTED_KEYS, detected.as_slice());
    let nameable = [
        DISK_GIB,
        EXEC,
        LAYERED_ROOTFS,
        VM_MOUNTS,
        FUSE_DEVICE,
        FUSE_JOBS,
        FUSE_URING,
        OS_VERSION,
        XCODE,
        UNIX_SOCKETS,
        LOCAL_MOUNTS,
    ];
    for key in DETECTED_KEYS.iter().filter(|key| !nameable.contains(key)) {
        let refused = req(&[(key, "true")]);
        assert_eq!(refused, Err(RequestError::UnknownKey((*key).to_owned())));
    }
    let named = [
        (DISK_GIB, "1"),
        (EXEC, "container"),
        (LAYERED_ROOTFS, "true"),
        (VM_MOUNTS, "true"),
        (FUSE_DEVICE, "true"),
        (FUSE_JOBS, "true"),
        (FUSE_URING, "true"),
        (OS_VERSION, "26"),
        (XCODE, "16C5032a"),
        (UNIX_SOCKETS, "true"),
        (LOCAL_MOUNTS, "true"),
    ];
    assert!(req(&named).is_ok());
}

/// Asserts that `os_version` is a least version, by major: a node that reports 27 meets a
/// request for 26 and for 27 and not for 28, the miss named in full; a node that reports
/// `26.4` is the major 26, and a request for `26.6` is the major 26 too; a node that reports
/// none, or text that is no version, meets no request for one, and a request that names none
/// is met by every node, as is one for 0. Catches the key refused as unknown (a job asking
/// for a version would then be placed nowhere), a version compared as text (`27` would not
/// meet `26`), and a minor version compared (a node on 26.4 would not meet a request for
/// 26.6, though a hello reports the major alone and the job API takes a whole major only).
#[test]
fn os_version_is_a_least_major_version() {
    let on = |version: &str| node(&[(OS_VERSION, version)]).unwrap();
    let ask = |version: &str| req(&[(OS_VERSION, version)]).unwrap();
    assert_eq!(Consumable::OsVersion.to_string(), "os_version");
    assert!(ask("26").matches(&on("27")));
    assert!(ask("27").matches(&on("27")));
    let later = ask("28");
    let on_27 = on("27");
    assert_eq!(
        later.unmet(&on_27),
        [Unmet::Consumable {
            what: Consumable::OsVersion,
            want: 28,
            have: 27
        }]
    );
    assert_eq!(
        later.unmet(&on_27)[0].to_string(),
        "os_version>=28 (has 27)"
    );
    assert!(ask("26").matches(&on("26.4")));
    assert!(ask("26.6").matches(&on("26.4")));
    assert!(!ask("27").matches(&on("26.4")));
    for unread in [node(&[]).unwrap(), on("beta"), on("")] {
        assert!(!ask("26").matches(&unread));
        assert!(Request::default().matches(&unread));
        assert!(ask("0").matches(&unread));
    }
    let minor = ask("26.6");
    assert_eq!(minor.properties(), [(OS_VERSION, "26".to_owned())]);
}

/// Asserts that a request whose `os_version` is no version, or that names it twice, is
/// refused naming the key, and that a report that names it twice is refused, even when the
/// first value is no version. Catches a bad version read as 0, which every node meets (the
/// previous test asserts that a request for 0 is).
#[test]
fn a_bad_or_repeated_os_version_is_refused() {
    for value in ["", "beta", "-1", ".5"] {
        let bad = RequestError::BadValue {
            key: OS_VERSION.into(),
            value: value.into(),
        };
        assert_eq!(req(&[(OS_VERSION, value)]), Err(bad));
    }
    let twice = req(&[(OS_VERSION, "26"), (OS_VERSION, "27")]);
    assert_eq!(twice, Err(RequestError::Repeated(OS_VERSION.into())));
    for first in ["26", "beta"] {
        let twice = node(&[(OS_VERSION, first), (OS_VERSION, "27")]);
        assert_eq!(twice, Err(ReportError::Repeated(OS_VERSION.into())));
    }
}

/// Asserts that the retired tree capability key, which no agent of any release reported, is
/// an unknown key to a request since its removal: a request naming it is refused with
/// `UnknownKey` naming it, and the message says so in full. It catches the key left among
/// the exact keys, where a job naming it would parse and then be placed nowhere.
#[test]
fn the_retired_tree_key_is_unknown_to_a_request() {
    let retired = "tierstore-trees";
    let refused = req(&[(retired, "true")]);
    assert_eq!(refused, Err(RequestError::UnknownKey(retired.to_owned())));
    let said = refused.unwrap_err().to_string();
    assert_eq!(said, r#"unknown capability key "tierstore-trees""#);
}

/// Asserts that each key carries the name the agent writes, that both are in `DETECTED_KEYS`,
/// the list the agent refuses an operator's `--capability` against, and that the two are
/// different keys. Catches a key left out of the list: a flag could then claim Unix sockets
/// or mounts on a host whose agent ignores them, and a job placed there would run without
/// what it asked for.
#[test]
fn a_flag_cannot_claim_unix_sockets_or_local_mounts() {
    assert_eq!(UNIX_SOCKETS, "unix-sockets");
    assert_eq!(LOCAL_MOUNTS, "local-mounts");
    assert_eq!(FLAG_SET, "true");
    assert!(DETECTED_KEYS.contains(&UNIX_SOCKETS));
    assert!(DETECTED_KEYS.contains(&LOCAL_MOUNTS));
}

/// Asserts that a request naming either key parses and reads back as the same pair, that a
/// request naming both keeps both, and that a request naming one twice is refused naming it.
/// Catches a key missing from the exact keys, where a request naming it is refused as an
/// unknown key and no job that asks for Unix sockets or a mount can be placed at all.
#[test]
fn a_request_for_either_key_parses() {
    let sockets = req(&[(UNIX_SOCKETS, FLAG_SET)]).unwrap();
    assert_eq!(sockets.exact(UNIX_SOCKETS), Some("true"));
    assert_eq!(sockets.properties(), [("unix-sockets", "true".to_owned())]);
    let mounts = req(&[(LOCAL_MOUNTS, FLAG_SET)]).unwrap();
    assert_eq!(mounts.exact(LOCAL_MOUNTS), Some("true"));
    assert_eq!(mounts.properties(), [("local-mounts", "true".to_owned())]);
    let both = req(&[(UNIX_SOCKETS, FLAG_SET), (LOCAL_MOUNTS, FLAG_SET)]).unwrap();
    assert_eq!(both.exact(UNIX_SOCKETS), Some("true"));
    assert_eq!(both.exact(LOCAL_MOUNTS), Some("true"));
    let twice = req(&[(UNIX_SOCKETS, "true"), (UNIX_SOCKETS, "true")]);
    assert_eq!(twice, Err(RequestError::Repeated("unix-sockets".into())));
    let twice = req(&[(LOCAL_MOUNTS, "true"), (LOCAL_MOUNTS, "true")]);
    assert_eq!(twice, Err(RequestError::Repeated("local-mounts".into())));
}

/// Asserts that a node that reports a key meets a request for it, and that a node that
/// reports no such key, or another value, does not, the miss named. A node that reports one
/// of the two does not meet a request for the other. Catches a host that lacks the key
/// treated as capable of the request, which would start a job on an agent that gives it
/// neither Unix sockets nor mounts, and a report reader that drops the key.
#[test]
fn a_host_without_the_key_is_not_capable_of_a_request_that_names_it() {
    for (key, text) in [
        (UNIX_SOCKETS, "unix-sockets=true"),
        (LOCAL_MOUNTS, "local-mounts=true"),
    ] {
        let wanted = req(&[(key, FLAG_SET)]).unwrap();
        let reporting = node(&[(key, FLAG_SET)]).unwrap();
        assert!(wanted.matches(&reporting), "{key}");
        let unmet = [Unmet::Exact { key, want: "true" }];
        let silent = node(&[]).unwrap();
        assert!(!wanted.matches(&silent), "{key}");
        assert_eq!(wanted.unmet(&silent), unmet);
        assert_eq!(wanted.unmet(&silent)[0].to_string(), text);
        let other = node(&[(key, "false")]).unwrap();
        assert_eq!(wanted.unmet(&other), unmet);
    }
    let sockets_only = node(&[(UNIX_SOCKETS, FLAG_SET)]).unwrap();
    let mounts = req(&[(LOCAL_MOUNTS, FLAG_SET)]).unwrap();
    assert!(!mounts.matches(&sockets_only));
    let mounts_only = node(&[(LOCAL_MOUNTS, FLAG_SET)]).unwrap();
    let sockets = req(&[(UNIX_SOCKETS, FLAG_SET)]).unwrap();
    assert!(!sockets.matches(&mounts_only));
    assert!(Request::default().matches(&node(&[]).unwrap()));
}

/// Asserts that a report naming either key twice is refused naming it, as every
/// single-valued entry is. Catches a report whose second entry silently replaces the first.
#[test]
fn a_report_with_either_key_twice_is_refused() {
    let twice = node(&[(UNIX_SOCKETS, "true"), (UNIX_SOCKETS, "true")]);
    assert_eq!(twice, Err(ReportError::Repeated("unix-sockets".into())));
    let twice = node(&[(LOCAL_MOUNTS, "true"), (LOCAL_MOUNTS, "true")]);
    assert_eq!(twice, Err(ReportError::Repeated("local-mounts".into())));
}
