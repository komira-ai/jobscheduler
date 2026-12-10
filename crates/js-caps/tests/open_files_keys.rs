//! The open-file keys a Mac agent reports: named, detected so an operator cannot claim them, not
//! keys a request can name, and read all three or none.

use std::collections::BTreeMap;

use js_caps::{
    DETECTED_KEYS, HostOpenFiles, OPEN_FILES_BUDGET, OPEN_FILES_DEFAULT, OPEN_FILES_PER_JOB,
    Request, RequestError,
};

/// The capabilities that report `budget`, `per_job` and `default` under the three keys.
fn reported(budget: &str, per_job: &str, default: &str) -> BTreeMap<String, String> {
    BTreeMap::from([
        (OPEN_FILES_BUDGET.to_owned(), budget.to_owned()),
        (OPEN_FILES_PER_JOB.to_owned(), per_job.to_owned()),
        (OPEN_FILES_DEFAULT.to_owned(), default.to_owned()),
    ])
}

/// Asserts the names the agent writes, that each is in `DETECTED_KEYS` (so a `--capability`
/// flag cannot claim a table the host does not have), and that a request naming one is refused
/// by name. It catches a key left out of the list, which would let an operator book a host's
/// jobs against a table of their choosing.
#[test]
fn a_flag_cannot_claim_an_open_file_table_and_a_request_cannot_name_one() {
    let keys = [OPEN_FILES_BUDGET, OPEN_FILES_PER_JOB, OPEN_FILES_DEFAULT];
    assert_eq!(
        keys,
        [
            "open-files-budget",
            "open-files-per-job",
            "open-files-default"
        ]
    );
    for key in keys {
        assert!(DETECTED_KEYS.contains(&key), "{key}");
        let refused = Request::parse([(key, "1024")]);
        assert_eq!(refused, Err(RequestError::UnknownKey(key.to_owned())));
    }
}

/// Asserts that a table written by `insert_into` reads back the same, with its three numbers,
/// and the charge of a job: its own ask, or the default for none; and that a job charged more
/// than the most one job may be is one the host never takes, one charged exactly that is.
#[test]
fn a_reported_table_reads_back_and_charges_a_job_its_ask_or_the_default() {
    let table = HostOpenFiles::new(245_760, 65_536, 2_457).expect("ordered");
    let mut capabilities = BTreeMap::from([("os".to_owned(), "macos".to_owned())]);
    table.insert_into(&mut capabilities);
    assert_eq!(capabilities, {
        let mut want = reported("245760", "65536", "2457");
        want.insert("os".to_owned(), "macos".to_owned());
        want
    });
    assert_eq!(HostOpenFiles::of(&capabilities), Some(table));
    assert_eq!(
        (table.budget(), table.per_job(), table.default()),
        (245_760, 65_536, 2_457)
    );
    assert_eq!(table.charge(0), 2_457);
    assert_eq!(table.charge(16_384), 16_384);
    assert!(table.takes(65_536));
    assert!(!table.takes(65_537));
}

/// Asserts every report that books no open files: none of the keys (a Linux host, an agent from
/// before them), one key missing, a value that is not a whole number, and numbers out of order
/// (a zero default, a default above the per-job most, a per-job most above the budget); and that
/// numbers equal at each bound are in order. It catches a host booked against a partial or
/// impossible table.
#[test]
fn a_partial_malformed_or_unordered_report_books_no_open_files() {
    assert_eq!(HostOpenFiles::of(&BTreeMap::new()), None);
    for missing in [OPEN_FILES_BUDGET, OPEN_FILES_PER_JOB, OPEN_FILES_DEFAULT] {
        let mut capabilities = reported("100", "50", "10");
        capabilities.remove(missing);
        assert_eq!(HostOpenFiles::of(&capabilities), None, "{missing}");
    }
    for bad in ["", "-1", "1.5", "ten", "18446744073709551616"] {
        assert_eq!(
            HostOpenFiles::of(&reported(bad, "50", "10")),
            None,
            "{bad:?}"
        );
        assert_eq!(
            HostOpenFiles::of(&reported("100", bad, "10")),
            None,
            "{bad:?}"
        );
        assert_eq!(
            HostOpenFiles::of(&reported("100", "50", bad)),
            None,
            "{bad:?}"
        );
    }
    assert_eq!(HostOpenFiles::new(100, 50, 0), None);
    assert_eq!(HostOpenFiles::new(100, 50, 51), None);
    assert_eq!(HostOpenFiles::new(100, 101, 10), None);
    let tight = HostOpenFiles::new(7, 7, 7).expect("equal is in order");
    assert_eq!(HostOpenFiles::of(&reported("7", "7", "7")), Some(tight));
}
