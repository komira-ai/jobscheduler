//! The live list's [`LiveFilter`]: the rows it rules out by their labels or client are passed
//! over without being decoded, the rows it keeps are judged as before, and the pages and their
//! tokens are those of the unfiltered list.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;

use js_state::fake::{FakeBackend, Flaw};
use js_state::{Cond, Store, Txn};
use js_types::Labels;

use super::LiveFilter;
use crate::codec::peek::decodes;
use crate::codec::{DecodeError, LATER_FORMAT, encode_job, job_tag, set_field};
use crate::error::JobStoreError;
use crate::ids::ClientName;
use crate::suite::{Rig, full_spec, job_id, rig};
use crate::{JobPage, JobSpec, NewJob, keys};

fn limit(n: usize) -> NonZeroUsize {
    NonZeroUsize::new(n).expect("a limit above zero")
}

fn client(name: &str) -> ClientName {
    ClientName::parse(name).expect("a client name")
}

/// The full spec with the caller's labels `labels` in place of its own.
fn labelled(labels: &[(&str, &str)]) -> JobSpec {
    let caller: BTreeMap<String, String> = labels
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    JobSpec {
        labels: Labels::from_caller(&caller).expect("labels"),
        ..full_spec()
    }
}

/// Records the queued job `text` of `by` (none: recorded with no client) with `labels`.
fn submit(rig: &Rig<js_state::fake::Fake>, text: &str, by: Option<&str>, labels: &[(&str, &str)]) {
    let inserted = rig
        .jobs
        .insert_queued(NewJob {
            id: Some(job_id(text)),
            spec: labelled(labels),
            priority: 0,
            client: by.map(client),
        })
        .expect("a fresh job is recorded");
    assert!(inserted.created, "a fresh job is created");
}

/// The filter of the label `kbf-instance` = `instance`, and the client `by` when one is named.
fn instance(instance: &str, by: Option<&str>) -> LiveFilter {
    LiveFilter {
        labels: BTreeMap::from([("kbf-instance".to_owned(), instance.to_owned())]),
        client: by.map(client),
    }
}

/// The ids of a page's jobs.
fn ids(page: &JobPage) -> Vec<String> {
    page.jobs.iter().map(|job| job.id.to_string()).collect()
}

/// A page of the live list from the start under `filter`, with how many job rows it decoded.
fn listed(
    rig: &Rig<js_state::fake::Fake>,
    filter: &LiveFilter,
) -> (Result<JobPage, JobStoreError>, usize) {
    let before = decodes();
    let page = rig.jobs.list_live_jobs(None, limit(100), filter);
    (page, decodes() - before)
}

/// Six queued jobs of two clients and one with no client, two processes' instance labels
/// between them:
///
/// | id | client | `kbf-instance` |
/// |---|---|---|
/// | a-1 | ci | fe-1 |
/// | b-1 | ops | fe-1 |
/// | c-2 | ci | fe-2 |
/// | d-1 | ci | fe-1 |
/// | e-2 | ops | fe-2 |
/// | f-1 | none | fe-1 |
fn six() -> Rig<js_state::fake::Fake> {
    let rig = rig(&FakeBackend::new(Flaw::None));
    for (text, by, instance) in [
        ("a-1", Some("ci"), "fe-1"),
        ("b-1", Some("ops"), "fe-1"),
        ("c-2", Some("ci"), "fe-2"),
        ("d-1", Some("ci"), "fe-1"),
        ("e-2", Some("ops"), "fe-2"),
        ("f-1", None, "fe-1"),
    ] {
        submit(
            &rig,
            text,
            by,
            &[("kbf-instance", instance), ("team", "build")],
        );
    }
    rig
}

/// Asserts, over jobs of two clients ([`six`]), that the live list of one client's instance
/// label decodes exactly the rows of that client and label and lists them, while the unfiltered
/// list decodes and lists every live row; a label alone keeps every client's jobs of it, the one
/// with no client among them; a client alone keeps that client's; two labels keep the jobs that
/// carry both; and a label no job carries, or a client with no job, decodes nothing. Catches a
/// list that decodes every live row and filters after, whose cost grows with every client's
/// live jobs rather than with the ones asked for.
#[test]
fn a_filtered_live_list_decodes_only_the_rows_it_keeps() {
    let rig = six();
    let cases = [
        (
            LiveFilter::default(),
            vec!["a-1", "b-1", "c-2", "d-1", "e-2", "f-1"],
        ),
        (instance("fe-1", Some("ci")), vec!["a-1", "d-1"]),
        (instance("fe-2", Some("ops")), vec!["e-2"]),
        (instance("fe-1", None), vec!["a-1", "b-1", "d-1", "f-1"]),
        (
            LiveFilter {
                client: Some(client("ops")),
                ..LiveFilter::default()
            },
            vec!["b-1", "e-2"],
        ),
        (
            LiveFilter {
                labels: BTreeMap::from([
                    ("kbf-instance".to_owned(), "fe-2".to_owned()),
                    ("team".to_owned(), "build".to_owned()),
                ]),
                client: None,
            },
            vec!["c-2", "e-2"],
        ),
        (instance("fe-3", None), vec![]),
        (instance("fe-1", Some("nobody")), vec![]),
        (
            LiveFilter {
                labels: BTreeMap::from([("zone".to_owned(), "fe-1".to_owned())]),
                client: None,
            },
            vec![],
        ),
    ];
    for (filter, expected) in cases {
        let (page, decoded) = listed(&rig, &filter);
        let page = page.expect("a page");
        assert_eq!(ids(&page), expected, "{filter:?}");
        assert_eq!(decoded, expected.len(), "{filter:?}: rows decoded");
        assert_eq!(page.resume, None, "{filter:?}");
    }
}

/// Asserts that the rows a filter passes over still move the pages on: a page of two entries,
/// both another client's, holds no job and resumes after the second entry, and the walk of the
/// client's jobs a page of two entries at a time lists each of them once with the tokens the
/// unfiltered walk gives. Catches a token taken from the jobs kept rather than the entries read,
/// which would read the same entries again or skip a kept one.
#[test]
fn the_rows_a_filter_passes_over_still_move_the_pages_on() {
    let rig = six();
    let ops = instance("fe-1", Some("ops"));
    let walk = |filter: &LiveFilter| {
        let mut pages = Vec::new();
        let mut token = None;
        loop {
            let page = rig
                .jobs
                .list_live_jobs(token.as_ref(), limit(2), filter)
                .expect("a page");
            token = page.resume.clone();
            pages.push((ids(&page), token.as_ref().map(|t| t.key().to_owned())));
            if token.is_none() {
                return pages;
            }
        }
    };
    let tokens = |pages: &[(Vec<String>, Option<String>)]| -> Vec<Option<String>> {
        pages.iter().map(|(_, token)| token.clone()).collect()
    };
    let filtered = walk(&ops);
    let every = walk(&LiveFilter::default());
    assert_eq!(tokens(&filtered), tokens(&every));
    assert_eq!(
        filtered,
        [
            (vec!["b-1".to_owned()], Some("job/b-1".to_owned())),
            (vec![], Some("job/d-1".to_owned())),
            (vec![], None),
        ]
    );
    let page = rig
        .jobs
        .list_live_jobs(None, limit(1), &instance("fe-2", Some("ops")))
        .expect("a page");
    assert_eq!(
        (ids(&page), page.resume.map(|t| t.key().to_owned())),
        (vec![], Some("job/a-1".to_owned()))
    );
}

/// Asserts that a live row of another client that does not decode (a bad job id) is passed over
/// by a filter that rules it out by its client or its label, while the unfiltered list and a
/// filter that keeps it fail as corrupt, naming its key; and that a row a later build wrote (its
/// format byte past this build's) is not ruled out by any filter, since its labels cannot be
/// read: it is skipped and named as before. Catches a filter that hides a broken row it would
/// keep, and one that reads a later build's row as this build's.
#[test]
fn a_row_the_filter_keeps_is_judged_and_one_it_rules_out_is_not() {
    let rig = six();
    let row = rig.raw("job/b-1").expect("stored").value;
    let broken = set_field(&row, job_tag::ID, b"not an id!").expect("a row");
    let put = Txn::new().put("job/b-1", broken, Cond::Any);
    rig.store
        .inner()
        .txn(put)
        .expect("reachable")
        .expect("commits");
    let corrupt = Err(JobStoreError::Corrupt {
        key: "job/b-1".to_owned(),
        why: DecodeError::BadValue { tag: job_tag::ID },
    });
    assert_eq!(listed(&rig, &LiveFilter::default()).0.map(drop), corrupt);
    assert_eq!(
        listed(&rig, &instance("fe-1", Some("ops"))).0.map(drop),
        corrupt
    );
    assert_eq!(listed(&rig, &instance("fe-1", None)).0.map(drop), corrupt);
    let (page, decoded) = listed(&rig, &instance("fe-1", Some("ci")));
    assert_eq!(ids(&page.expect("a page")), ["a-1", "d-1"]);
    assert_eq!(decoded, 2);
    let (page, _) = listed(&rig, &instance("fe-2", None));
    assert_eq!(ids(&page.expect("a page")), ["c-2", "e-2"]);

    rig.put_raw("job/b-1", vec![LATER_FORMAT]);
    let (page, decoded) = listed(&rig, &instance("fe-2", Some("ci")));
    let page = page.expect("a page");
    assert_eq!(
        (ids(&page), page.skipped),
        (vec!["c-2".to_owned()], vec!["job/b-1".to_owned()])
    );
    assert_eq!(decoded, 2, "the later build's row and c-2");
}

/// Asserts that a row that ended since its entry was read is still left out when the filter
/// keeps it: the filter decides only what is not decoded. Catches a filtered list that takes a
/// row it keeps as live without judging its state.
#[test]
fn a_kept_row_that_has_ended_is_left_out() {
    let rig = six();
    let id = job_id("d-1");
    let record = rig.jobs.get_job(&id).expect("reads").expect("kept");
    let ended = crate::JobRecord {
        state: crate::JobState::Cancelled,
        ..record
    };
    let put = Txn::new().put(
        keys::job(&id),
        encode_job(&ended).expect("encodes"),
        Cond::Any,
    );
    rig.store
        .inner()
        .txn(put)
        .expect("reachable")
        .expect("commits");
    let (page, decoded) = listed(&rig, &instance("fe-1", Some("ci")));
    assert_eq!(ids(&page.expect("a page")), ["a-1"]);
    assert_eq!(decoded, 2);
}
