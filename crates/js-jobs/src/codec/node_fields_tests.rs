//! The node row codec: round trips with every field set and with none of the optional ones,
//! the layout byte for byte, the fields a later build adds, the defaults of a row that holds
//! only the required fields, and every way a node row can fail to parse.

use std::collections::BTreeMap;
use std::time::Duration;

use js_agent_wire::Phase;
use js_state::StoreTime;
use js_types::{HostId, Resources, Shape};

use super::{decode_node, encode_node};
use crate::codec::tests::{at, framed, with, without};
use crate::codec::{Carried, DecodeError, FORMAT, LATER_FORMAT, field_of};
use crate::ids::JobId;
use crate::node::{
    AppliedBeat, LoadReading, NodeRecord, NodeState, Orphan, SessionDigest, StartStreak,
};

fn host(text: &str) -> HostId {
    HostId::new(text).expect("a host")
}

fn job(text: &str) -> JobId {
    JobId::parse(text).expect("an id")
}

fn pairs(items: &[(&str, &str)]) -> BTreeMap<String, String> {
    items
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect()
}

/// A claim with GPUs, a class, disk and capabilities.
fn claim() -> Shape {
    Shape::new(
        Resources::new(2000, 4096, 2, Some("a100".to_owned()))
            .expect("a resource vector")
            .with_disk_bytes(9),
        pairs(&[("zone", "a")]),
    )
}

/// A booked shape, different from the claim in every field.
fn booked() -> Shape {
    Shape::new(
        Resources::new(4000, 8192, 1, Some("h100".to_owned()))
            .expect("a resource vector")
            .with_disk_bytes(7),
        pairs(&[("kind", "big"), ("zone", "b")]),
    )
}

fn load() -> LoadReading {
    LoadReading {
        seq: 41,
        mono_usec: 42,
        cpu_usage_usec: 43,
        working_set_bytes: 44,
        active_file_bytes: 45,
        actions_cpu_limited: true,
    }
}

/// A record with every field set.
fn full_node() -> NodeRecord {
    NodeRecord {
        host: host("host-a"),
        epoch: 3,
        session: Some(SessionDigest::new([7; 32])),
        pool: "pool-1".to_owned(),
        claim: Some(claim()),
        shape: Some(booked()),
        labels: pairs(&[("os", "linux"), ("rack", "r1")]),
        agent_process: Some("proc-9".to_owned()),
        agent_version: Some("2.0.1".to_owned()),
        swap_bytes: Some(32 << 30),
        agent_start_secs: Some(1_700_000_000),
        silence_limit_ms: None,
        state: NodeState {
            phase: Phase::Draining,
            load: Some(load()),
            first_listing_pending: true,
            last_listing_clean: false,
            missing_in_a_row: BTreeMap::from([(job("job-1"), 1), (job("job-2"), 2)]),
            orphans: BTreeMap::new(),
            starts: StartStreak::default(),
        },
        last_beat: Some(AppliedBeat {
            epoch: 3,
            seq: Some(12),
        }),
        heard_at: StoreTime::from_duration(Duration::new(10, 5)),
        carried: Carried(BTreeMap::from([(77, vec![1, 2, 3])])),
    }
}

/// A record with none of the optional fields set and the flags at their defaults.
fn bare_node() -> NodeRecord {
    NodeRecord {
        host: host("host-b"),
        epoch: 1,
        session: None,
        pool: "pool-2".to_owned(),
        claim: None,
        shape: None,
        labels: BTreeMap::new(),
        agent_process: None,
        agent_version: None,
        swap_bytes: None,
        agent_start_secs: None,
        silence_limit_ms: None,
        state: NodeState {
            phase: Phase::Serving,
            load: None,
            first_listing_pending: false,
            last_listing_clean: true,
            missing_in_a_row: BTreeMap::new(),
            orphans: BTreeMap::new(),
            starts: StartStreak::default(),
        },
        last_beat: None,
        heard_at: at(2),
        carried: Carried::default(),
    }
}

fn node_row(node: &NodeRecord) -> Vec<u8> {
    encode_node(node).expect("encodes")
}

fn number(value: u64) -> Vec<u8> {
    value.to_be_bytes().to_vec()
}

/// A time as a row holds it.
fn time(secs: u64, nanos: u32) -> Vec<u8> {
    let mut out = number(secs);
    out.extend_from_slice(&nanos.to_be_bytes());
    out
}

/// A row of format 1 holding `fields` in the order given.
fn literal_row(fields: &[(u16, Vec<u8>)]) -> Vec<u8> {
    let mut out = vec![1];
    for (tag, value) in fields {
        out.extend_from_slice(&tag.to_be_bytes());
        out.extend_from_slice(&u32::try_from(value.len()).expect("small").to_be_bytes());
        out.extend_from_slice(value);
    }
    out
}

/// A row holding only the required fields.
fn required_only() -> Vec<u8> {
    literal_row(&[
        (1, b"host-c".to_vec()),
        (2, number(5)),
        (4, b"pool-3".to_vec()),
        (5, time(6, 0)),
    ])
}

// Catches a field written and not read back (or read into another): a record with every
// field set, one with none of the optional ones, a beat without a sequence, a load without a
// CPU limit and each phase read back as written.
#[test]
fn a_node_reads_back_as_written() {
    let full = full_node();
    assert_eq!(decode_node(&node_row(&full)), Ok(full.clone()));
    let bare = bare_node();
    assert_eq!(decode_node(&node_row(&bare)), Ok(bare.clone()));

    let mut no_seq = full.clone();
    no_seq.last_beat = Some(AppliedBeat {
        epoch: 9,
        seq: None,
    });
    assert_eq!(decode_node(&node_row(&no_seq)), Ok(no_seq));

    let mut unlimited = full.clone();
    unlimited.state.load = Some(LoadReading {
        actions_cpu_limited: false,
        ..load()
    });
    assert_eq!(decode_node(&node_row(&unlimited)), Ok(unlimited));

    for phase in [
        Phase::Serving,
        Phase::Preparing,
        Phase::Restoring,
        Phase::MemoryPressure,
        Phase::Draining,
        Phase::Quarantined,
        Phase::Tainted,
    ] {
        let mut node = bare.clone();
        node.state.phase = phase;
        assert_eq!(decode_node(&node_row(&node)), Ok(node), "phase {phase:?}");
    }
}

// Catches a change of the bytes an earlier build reads, a phase stored as anything but its
// wire text, and a field written for a record that does not hold it: each phase is pinned by
// its text, and a bare record writes only the always-present fields.
#[test]
fn each_phase_is_written_as_its_wire_text() {
    let texts = [
        (Phase::Serving, "serving"),
        (Phase::Preparing, "preparing"),
        (Phase::Restoring, "restoring"),
        (Phase::MemoryPressure, "memory-pressure"),
        (Phase::Draining, "draining"),
        (Phase::Quarantined, "quarantined"),
        (Phase::Tainted, "tainted"),
    ];
    for (phase, text) in texts {
        let mut node = bare_node();
        node.state.phase = phase;
        assert_eq!(
            field_of(&node_row(&node), 6),
            Some(text.as_bytes().to_vec()),
            "phase {phase:?}"
        );
    }
    assert_eq!(
        node_row(&bare_node()),
        literal_row(&[
            (1, b"host-b".to_vec()),
            (2, number(1)),
            (4, b"pool-2".to_vec()),
            (5, time(2, 0)),
            (6, b"serving".to_vec()),
            (7, Vec::new()),
            (12, Vec::new()),
        ])
    );
}

// Catches a change of the bytes an earlier build reads: a record with every field set is
// written as this literal row (numeric tags, in tag order) and the literal row reads back as
// the record.
#[test]
fn the_node_layout_is_pinned() {
    let shape_fields =
        |marker: u16, cpu: u64, mem: u64, gpus: u64, class: &str, disk: u64, caps: &[&[u8]]| {
            vec![
                (marker, Vec::new()),
                (marker + 1, number(cpu)),
                (marker + 2, number(mem)),
                (marker + 3, number(gpus)),
                (marker + 4, class.as_bytes().to_vec()),
                (marker + 5, number(disk)),
                (marker + 6, framed(caps)),
            ]
        };
    let mut fields = vec![
        (1, b"host-a".to_vec()),
        (2, number(3)),
        (3, vec![7; 32]),
        (4, b"pool-1".to_vec()),
        (5, time(10, 5)),
        (6, b"draining".to_vec()),
        (7, framed(&[b"os", b"linux", b"rack", b"r1"])),
        (8, Vec::new()),
        (9, Vec::new()),
        (10, number(3)),
        (11, number(12)),
        (
            12,
            framed(&[b"job-1", &1u32.to_be_bytes(), b"job-2", &2u32.to_be_bytes()]),
        ),
        (13, b"proc-9".to_vec()),
        (14, [number(3), b"2.0.1".to_vec()].concat()),
        (17, [number(3), number(32 << 30)].concat()),
        (18, [number(3), number(1_700_000_000)].concat()),
    ];
    fields.extend(shape_fields(20, 2000, 4096, 2, "a100", 9, &[b"zone", b"a"]));
    fields.extend(shape_fields(
        30,
        4000,
        8192,
        1,
        "h100",
        7,
        &[b"kind", b"big", b"zone", b"b"],
    ));
    fields.extend([
        (40, Vec::new()),
        (41, number(41)),
        (42, number(42)),
        (43, number(43)),
        (44, number(44)),
        (45, number(45)),
        (46, Vec::new()),
        (77, vec![1, 2, 3]),
    ]);
    let literal = literal_row(&fields);
    let full = full_node();
    assert_eq!(literal[0], FORMAT);
    assert_eq!(node_row(&full), literal);
    assert_eq!(decode_node(&literal), Ok(full));
}

// Catches a load written without its CPU-limit marker, or a marker written for an unlimited
// load, and the two listing flags written when they hold their defaults.
#[test]
fn the_optional_markers_are_written_only_when_set() {
    let mut node = full_node();
    node.state.load = Some(LoadReading {
        actions_cpu_limited: false,
        ..load()
    });
    node.state.first_listing_pending = false;
    node.state.last_listing_clean = true;
    let row = node_row(&node);
    for tag in [8, 9, 46] {
        assert_eq!(field_of(&row, tag), None, "tag {tag}");
    }
    assert_eq!(field_of(&row, 40), Some(Vec::new()));
    assert_eq!(field_of(&node_row(&bare_node()), 40), None);
    assert_eq!(field_of(&node_row(&bare_node()), 20), None);
    assert_eq!(field_of(&node_row(&bare_node()), 30), None);
}

// Catches a row holding only the required fields read as anything but the defaults: no
// session, shape, labels, load, beat, missed container, agent process or agent version, the
// phase quarantined, the first listing applied and the last listing clean.
#[test]
fn a_row_with_only_the_required_fields_reads_as_the_defaults() {
    assert_eq!(
        decode_node(&required_only()),
        Ok(NodeRecord {
            host: host("host-c"),
            epoch: 5,
            session: None,
            pool: "pool-3".to_owned(),
            claim: None,
            shape: None,
            labels: BTreeMap::new(),
            agent_process: None,
            agent_version: None,
            swap_bytes: None,
            agent_start_secs: None,
            silence_limit_ms: None,
            state: NodeState {
                phase: Phase::Quarantined,
                load: None,
                first_listing_pending: false,
                last_listing_clean: true,
                missing_in_a_row: BTreeMap::new(),
                orphans: BTreeMap::new(),
                starts: StartStreak::default(),
            },
            last_beat: None,
            heard_at: at(6),
            carried: Carried::default(),
        })
    );
}

// Catches a marker with no fields after it read as a failure or as something but zeros: a
// shape marker alone is a zero shape with no capabilities, a load marker alone is a zero
// load, and a shape with a class but no GPU count is refused.
#[test]
fn a_marker_alone_reads_as_zeros() {
    let base = required_only();
    let read = decode_node(&with(&with(&base, 20, &[]), 40, &[])).expect("reads");
    let zero = Shape::new(
        Resources::new(0, 0, 0, None).expect("a resource vector"),
        BTreeMap::new(),
    );
    assert_eq!(read.claim, Some(zero));
    assert_eq!(read.shape, None);
    assert_eq!(read.state.load, Some(LoadReading::default()));
    let class_only = with(&with(&base, 30, &[]), 34, b"a100");
    assert_eq!(
        decode_node(&class_only),
        Err(DecodeError::BadValue { tag: 33 })
    );
}

// Catches a later build's field dropped on a rewrite, a phase this build does not know read
// as serving, and a row of a later format taken for this one's: an unknown tag is carried and
// written back with the same bytes, an unknown phase reads quarantined and a later format byte
// is Newer.
#[test]
fn a_node_row_is_additive() {
    let row = with(&node_row(&bare_node()), 99, &[4, 5, 6]);
    let read = decode_node(&row).expect("a later field is carried");
    assert_eq!(read.carried, Carried(BTreeMap::from([(99, vec![4, 5, 6])])));
    let rewritten = node_row(&read);
    assert_eq!(rewritten, row, "the rewrite is not the row it read");
    assert_eq!(field_of(&rewritten, 99), Some(vec![4, 5, 6]));

    let unknown = with(&node_row(&bare_node()), 6, b"hovering");
    assert_eq!(
        decode_node(&unknown).map(|node| node.state.phase),
        Ok(Phase::Quarantined)
    );
    assert_eq!(decode_node(&[LATER_FORMAT]), Err(DecodeError::Newer));
}

// Catches a row missing a required field taken for a node: each of the host, epoch, pool and
// time heard is the error that names it, and a beat sequence without its epoch is refused.
#[test]
fn a_required_field_the_row_lacks_is_refused() {
    let row = node_row(&full_node());
    for tag in [1, 2, 4, 5] {
        assert_eq!(
            decode_node(&without(&row, tag)),
            Err(DecodeError::Missing { tag }),
            "without field {tag}"
        );
    }
    assert_eq!(
        decode_node(&without(&row, 10)),
        Err(DecodeError::Missing { tag: 10 })
    );
    assert_eq!(decode_node(&[]), Err(DecodeError::Empty));
}

// Catches a missed-container map that does not parse taken for one: a count that is not four
// bytes, a job named twice, a key that is not a job id, a key that is not UTF-8 and a key
// without its count are each the error that names the field.
#[test]
fn every_malformed_missing_map_is_an_error() {
    let row = node_row(&full_node());
    let one = 1u32.to_be_bytes();
    let cases: [(&[&[u8]], DecodeError); 6] = [
        (&[b"job-1", &[0, 0, 1]], DecodeError::BadLength { tag: 12 }),
        (
            &[b"job-1", &one, b"job-1", &one],
            DecodeError::BadValue { tag: 12 },
        ),
        (&[b"job 1", &one], DecodeError::BadValue { tag: 12 }),
        (&[&[0xff], &one], DecodeError::NotUtf8 { tag: 12 }),
        (&[b"job-1"], DecodeError::BadValue { tag: 12 }),
        (&[b"", &one], DecodeError::BadValue { tag: 12 }),
    ];
    for (items, error) in cases {
        assert_eq!(
            decode_node(&with(&row, 12, &framed(items))),
            Err(error),
            "missing {items:?}"
        );
    }
}

// Catches a shape whose GPUs and class disagree taken for a shape: a claim and a booked
// shape with GPUs and no class, or a class and no GPUs, are BadValue at their GPU tag.
#[test]
fn a_shape_whose_gpus_and_class_disagree_is_refused() {
    let row = node_row(&full_node());
    for (gpus, class) in [(23, 24), (33, 34)] {
        assert_eq!(
            decode_node(&without(&row, class)),
            Err(DecodeError::BadValue { tag: gpus }),
            "gpus without a class at {gpus}"
        );
        assert_eq!(
            decode_node(&with(&row, gpus, &number(0))),
            Err(DecodeError::BadValue { tag: gpus }),
            "a class without gpus at {gpus}"
        );
    }
}

// Catches a marker that holds a value read as set: each marker with a byte in it is BadValue
// at its tag.
#[test]
fn a_marker_with_a_value_is_refused() {
    let row = node_row(&full_node());
    for tag in [8, 9, 20, 30, 40, 46] {
        assert_eq!(
            decode_node(&with(&row, tag, &[1])),
            Err(DecodeError::BadValue { tag }),
            "marker {tag}"
        );
    }
}

// Catches a field of the wrong width or text taken for a value: each width, digest, host,
// pool, phase, labels and time that does not parse is the error that names its tag.
#[test]
fn a_value_that_is_not_valid_for_its_field_is_refused_by_tag() {
    let row = node_row(&full_node());
    let bad_length = [
        (2, vec![0; 7]),
        (3, vec![7; 31]),
        (3, vec![7; 33]),
        (5, vec![0; 11]),
        (10, vec![0; 4]),
        (11, vec![0; 9]),
        (21, vec![0; 3]),
        (22, vec![0; 9]),
        (25, Vec::new()),
        (31, vec![0; 1]),
        (35, vec![0; 2]),
        (41, vec![0; 7]),
        (42, vec![0; 7]),
        (43, vec![0; 7]),
        (44, vec![0; 7]),
        (45, vec![0; 7]),
    ];
    for (tag, value) in bad_length {
        assert_eq!(
            decode_node(&with(&row, tag, &value)),
            Err(DecodeError::BadLength { tag }),
            "field {tag}"
        );
    }
    for tag in [4, 6, 24, 34] {
        assert_eq!(
            decode_node(&with(&row, tag, &[0xff])),
            Err(DecodeError::NotUtf8 { tag }),
            "field {tag}"
        );
    }
    let bad_value = [
        (1, b"host a".to_vec()),
        (5, time(1, 1_000_000_000)),
        (7, framed(&[b"only-a-key"])),
        (7, framed(&[b"k", b"v", b"k", b"w"])),
        (26, vec![0, 0, 0, 9]),
        (36, framed(&[b"k"])),
    ];
    for (tag, value) in bad_value {
        assert_eq!(
            decode_node(&with(&row, tag, &value)),
            Err(DecodeError::BadValue { tag }),
            "field {tag}"
        );
    }
}

// Catches an agent process lost or invented by the codec: a row written before the field
// (the required fields only) reads with none, a record with one reads it back, a record with
// none writes no tag 13, and a text that is not UTF-8 is refused.
#[test]
fn the_agent_process_is_optional_and_additive() {
    assert_eq!(
        decode_node(&required_only()).map(|node| node.agent_process),
        Ok(None),
        "a row from before the field"
    );
    let mut node = bare_node();
    assert_eq!(field_of(&node_row(&node), 13), None);
    node.agent_process = Some("proc-1".to_owned());
    let row = node_row(&node);
    assert_eq!(field_of(&row, 13), Some(b"proc-1".to_vec()));
    assert_eq!(decode_node(&row), Ok(node));
    let bad = with(&row, 13, &[0xff, 0xfe]);
    assert!(decode_node(&bad).is_err(), "a text that is not UTF-8");
}

// Catches an agent version lost, invented or misread by the codec: a row written before the
// field (the required fields only) reads with none, a record with none writes no tag 14, a
// record with one writes the row's epoch and then the text and reads it back, an empty text
// reads back empty, and a value too short to hold an epoch or whose text is not UTF-8 is
// refused.
#[test]
fn the_agent_version_is_optional_and_additive() {
    assert_eq!(
        decode_node(&required_only()).map(|node| node.agent_version),
        Ok(None),
        "a row from before the field"
    );
    let mut node = bare_node();
    assert_eq!(field_of(&node_row(&node), 14), None);
    node.agent_version = Some("0.9.4".to_owned());
    let row = node_row(&node);
    assert_eq!(
        field_of(&row, 14),
        Some([number(1), b"0.9.4".to_vec()].concat())
    );
    assert_eq!(decode_node(&row), Ok(node.clone()));
    node.agent_version = Some(String::new());
    assert_eq!(decode_node(&node_row(&node)), Ok(node.clone()));

    for short in [Vec::new(), vec![0; 7]] {
        assert_eq!(
            decode_node(&with(&row, 14, &short)),
            Err(DecodeError::BadLength { tag: 14 }),
            "{} bytes",
            short.len()
        );
    }
    let bad = [number(1), vec![0xff, 0xfe]].concat();
    assert_eq!(
        decode_node(&with(&row, 14, &bad)),
        Err(DecodeError::NotUtf8 { tag: 14 })
    );
}

// Catches the version of an earlier session read as that of the agent now in session. A build
// that does not know tag 14 carries it, so a hello it takes moves the epoch on and leaves the
// tag as the hello before wrote it: that row reads with no version, a rewrite of it drops the
// tag, and a beat such a build applies (the epoch unchanged) leaves the version readable.
#[test]
fn a_version_another_epoch_wrote_reads_as_none() {
    let mut node = full_node();
    node.epoch = 4;
    node.carried = Carried::default();
    let ours = node_row(&node);
    let earlier_hello = with(&ours, 2, &number(5));
    let read = decode_node(&earlier_hello).expect("a row");
    assert_eq!((read.epoch, read.agent_version.clone()), (5, None));
    assert_eq!(field_of(&node_row(&read), 14), None, "the rewrite");

    let earlier_beat = with(&ours, 11, &number(99));
    assert_eq!(
        decode_node(&earlier_beat).map(|node| node.agent_version),
        Ok(Some("2.0.1".to_owned()))
    );
}

// Catches a swap size lost, invented or misread by the codec: a row written before the field
// (the required fields only) reads with none, a record with none writes no tag 17, a record with
// one (0, a host with no swap, included) writes the row's epoch and then the size and reads it
// back, and a value that is not two u64 (too short for the epoch, or with a size of the wrong
// width) is refused.
#[test]
fn the_swap_size_is_optional_and_additive() {
    assert_eq!(
        decode_node(&required_only()).map(|node| node.swap_bytes),
        Ok(None),
        "a row from before the field"
    );
    let mut node = bare_node();
    assert_eq!(field_of(&node_row(&node), 17), None);
    for size in [0, 32 << 30] {
        node.swap_bytes = Some(size);
        let row = node_row(&node);
        assert_eq!(field_of(&row, 17), Some([number(1), number(size)].concat()));
        assert_eq!(decode_node(&row), Ok(node.clone()));
    }
    let row = node_row(&node);
    for bad in [Vec::new(), vec![0; 7], vec![0; 8], vec![0; 15], vec![0; 17]] {
        assert_eq!(
            decode_node(&with(&row, 17, &bad)),
            Err(DecodeError::BadLength { tag: 17 }),
            "{} bytes",
            bad.len()
        );
    }
}

// Catches the swap size of an earlier session read as that of the host now in session. A build
// that does not know tag 17 carries it, so a hello it takes moves the epoch on and leaves the tag
// as the hello before wrote it: that row reads with no swap size, a rewrite of it drops the tag,
// and a beat such a build applies (the epoch unchanged) leaves the size readable.
#[test]
fn a_swap_size_another_epoch_wrote_reads_as_none() {
    let mut node = full_node();
    node.epoch = 4;
    node.carried = Carried::default();
    let ours = node_row(&node);
    let earlier_hello = with(&ours, 2, &number(5));
    let read = decode_node(&earlier_hello).expect("a row");
    assert_eq!((read.epoch, read.swap_bytes), (5, None));
    assert_eq!(field_of(&node_row(&read), 17), None, "the rewrite");

    let earlier_beat = with(&ours, 11, &number(99));
    assert_eq!(
        decode_node(&earlier_beat).map(|node| node.swap_bytes),
        Ok(Some(32 << 30))
    );
}

// Catches a start time lost, invented or misread by the codec: a row written before the field
// (the required fields only) reads with none, a record with none writes no tag 18, a record with
// one (0 included) writes the row's epoch and then the time and reads it back, and a value that
// is not two u64 (too short for the epoch, or with a time of the wrong width) is refused.
#[test]
fn the_agent_start_time_is_optional_and_additive() {
    assert_eq!(
        decode_node(&required_only()).map(|node| node.agent_start_secs),
        Ok(None),
        "a row from before the field"
    );
    let mut node = bare_node();
    assert_eq!(field_of(&node_row(&node), 18), None);
    for start in [0, 1_700_000_000] {
        node.agent_start_secs = Some(start);
        let row = node_row(&node);
        assert_eq!(
            field_of(&row, 18),
            Some([number(1), number(start)].concat())
        );
        assert_eq!(decode_node(&row), Ok(node.clone()));
    }
    let row = node_row(&node);
    for bad in [Vec::new(), vec![0; 7], vec![0; 8], vec![0; 15], vec![0; 17]] {
        assert_eq!(
            decode_node(&with(&row, 18, &bad)),
            Err(DecodeError::BadLength { tag: 18 }),
            "{} bytes",
            bad.len()
        );
    }
}

// Catches the start time of an earlier session read as that of the agent now in session. A build
// that does not know tag 18 carries it, so a hello it takes moves the epoch on and leaves the tag
// as the hello before wrote it: that row reads with no start time, a rewrite of it drops the
// tag, and a beat such a build applies (the epoch unchanged) leaves the time readable.
#[test]
fn an_agent_start_time_another_epoch_wrote_reads_as_none() {
    let mut node = full_node();
    node.epoch = 4;
    node.carried = Carried::default();
    let ours = node_row(&node);
    let earlier_hello = with(&ours, 2, &number(5));
    let read = decode_node(&earlier_hello).expect("a row");
    assert_eq!((read.epoch, read.agent_start_secs), (5, None));
    assert_eq!(field_of(&node_row(&read), 18), None, "the rewrite");

    let earlier_beat = with(&ours, 11, &number(99));
    assert_eq!(
        decode_node(&earlier_beat).map(|node| node.agent_start_secs),
        Ok(Some(1_700_000_000))
    );
}

// Catches a silence limit lost, invented or misread by the codec: a row written before the
// field reads with none, a record with none writes no tag 19, a record with one writes the row's
// epoch and then the limit in milliseconds and reads it back, and a value that is not two u64 is
// refused.
#[test]
fn the_silence_limit_is_optional_and_additive() {
    assert_eq!(
        decode_node(&required_only()).map(|node| node.silence_limit_ms),
        Ok(None),
        "a row from before the field"
    );
    let mut node = bare_node();
    assert_eq!(field_of(&node_row(&node), 19), None);
    for limit in [0, 1_800_000] {
        node.silence_limit_ms = Some(limit);
        let row = node_row(&node);
        assert_eq!(
            field_of(&row, 19),
            Some([number(1), number(limit)].concat())
        );
        assert_eq!(decode_node(&row), Ok(node.clone()));
    }
    let row = node_row(&node);
    for bad in [Vec::new(), vec![0; 7], vec![0; 8], vec![0; 15], vec![0; 17]] {
        assert_eq!(
            decode_node(&with(&row, 19, &bad)),
            Err(DecodeError::BadLength { tag: 19 }),
            "{} bytes",
            bad.len()
        );
    }
}

// Catches the limit of an earlier welcome read as the promise of the session now held. A build
// that does not know tag 19 carries it, so a hello it takes moves the epoch on and leaves the tag
// as the hello before wrote it: that row reads with no limit, a rewrite of it drops the tag, and
// a beat such a build applies (the epoch unchanged) leaves the limit readable.
#[test]
fn a_silence_limit_another_epoch_wrote_reads_as_none() {
    let mut node = full_node();
    node.epoch = 4;
    node.silence_limit_ms = Some(1_800_000);
    node.carried = Carried::default();
    let ours = node_row(&node);
    let earlier_hello = with(&ours, 2, &number(5));
    let read = decode_node(&earlier_hello).expect("a row");
    assert_eq!((read.epoch, read.silence_limit_ms), (5, None));
    assert_eq!(field_of(&node_row(&read), 19), None, "the rewrite");

    let earlier_beat = with(&ours, 11, &number(99));
    assert_eq!(
        decode_node(&earlier_beat).map(|node| node.silence_limit_ms),
        Ok(Some(1_800_000))
    );
}

fn orphan(secs: u64, end_asked: bool) -> Orphan {
    Orphan {
        first_seen: StoreTime::from_duration(Duration::new(secs, 7)),
        end_asked,
    }
}

// Catches orphans lost or changed on the way through a row, and a change of the bytes an
// earlier build reads: each orphan is its id and first-seen time under tag 15, the ones an
// operator asked to end are listed under tag 16 (absent when there is none), and a row with
// no orphan writes neither tag (the bare row's layout is pinned above).
#[test]
fn the_orphans_read_back_as_written_and_their_layout_is_pinned() {
    let mut node = bare_node();
    node.state.orphans = BTreeMap::from([
        ("ghost-1".to_owned(), orphan(5, false)),
        ("ghost-2".to_owned(), orphan(6, true)),
    ]);
    let row = node_row(&node);
    assert_eq!(decode_node(&row), Ok(node.clone()));
    assert_eq!(
        field_of(&row, 15),
        Some(framed(&[b"ghost-1", &time(5, 7), b"ghost-2", &time(6, 7)]))
    );
    assert_eq!(field_of(&row, 16), Some(framed(&[b"ghost-2"])));

    node.state.orphans = BTreeMap::from([("ghost-1".to_owned(), orphan(5, false))]);
    let row = node_row(&node);
    assert_eq!(field_of(&row, 16), None);
    assert_eq!(decode_node(&row), Ok(node));
    assert_eq!(
        decode_node(&required_only()).map(|node| node.state.orphans),
        Ok(BTreeMap::new())
    );
}

// Catches an orphan map that does not parse taken for one: a time that is not twelve bytes,
// an id named twice and an id without its time are each the error that names the field.
#[test]
fn every_malformed_orphan_field_is_an_error() {
    let mut node = bare_node();
    node.state.orphans = BTreeMap::from([("ghost-1".to_owned(), orphan(5, true))]);
    let row = node_row(&node);
    let at = time(5, 7);
    let cases: [(&[&[u8]], DecodeError); 3] = [
        (&[b"ghost-1", &[0, 1]], DecodeError::BadLength { tag: 15 }),
        (
            &[b"ghost-1", &at, b"ghost-1", &at],
            DecodeError::BadValue { tag: 15 },
        ),
        (&[b"ghost-1"], DecodeError::BadValue { tag: 15 }),
    ];
    for (items, error) in cases {
        assert_eq!(
            decode_node(&with(&row, 15, &framed(items))),
            Err(error),
            "orphans {items:?}"
        );
    }
}

// Catches a row refused for an operator's end of a job that is no orphan of it (data another
// build may write): the id is passed by, and the orphans read as the other tag holds them.
#[test]
fn an_end_of_a_job_that_is_no_orphan_is_passed_by() {
    let mut node = bare_node();
    node.state.orphans = BTreeMap::from([("ghost-1".to_owned(), orphan(5, false))]);
    let row = node_row(&node);
    let stray = with(&row, 16, &framed(&[b"ghost-9"]));
    assert_eq!(decode_node(&stray), Ok(node));
    let alone = decode_node(&without(&stray, 15)).map(|node| node.state.orphans);
    assert_eq!(alone, Ok(BTreeMap::new()));
}

// Catches a start streak lost or changed on the way through a row, and a change of the bytes an
// earlier build reads: the refused starts are a u32 under tag 50, the next probe a time under tag
// 51 and the refused probes a u32 under tag 52, each absent when it is none, so a row with no
// streak (the bare row, pinned above) and a row an earlier build wrote read as none refused, no
// probe refused and no probe time.
#[test]
fn the_start_streak_reads_back_as_written_and_its_layout_is_pinned() {
    let mut node = bare_node();
    node.state.starts = StartStreak {
        failed: 4,
        probes: 2,
        next_probe: Some(StoreTime::from_duration(Duration::new(8, 9))),
    };
    let row = node_row(&node);
    assert_eq!(decode_node(&row), Ok(node.clone()));
    assert_eq!(field_of(&row, 50), Some(4u32.to_be_bytes().to_vec()));
    assert_eq!(field_of(&row, 51), Some(time(8, 9)));
    assert_eq!(field_of(&row, 52), Some(2u32.to_be_bytes().to_vec()));

    node.state.starts = StartStreak {
        failed: 1,
        probes: 0,
        next_probe: None,
    };
    let row = node_row(&node);
    assert_eq!((field_of(&row, 51), field_of(&row, 52)), (None, None));
    assert_eq!(decode_node(&row), Ok(node));

    let row = node_row(&bare_node());
    let tags = [50, 51, 52].map(|tag| field_of(&row, tag));
    assert_eq!(tags, [None, None, None]);
    assert_eq!(
        decode_node(&required_only()).map(|node| node.state.starts),
        Ok(StartStreak::default())
    );
}

// Catches a streak field that does not parse taken for one: a count that is not four bytes and
// a probe time that is not a time are each the error that names the field.
#[test]
fn every_malformed_start_streak_field_is_an_error() {
    let row = node_row(&bare_node());
    for tag in [50, 51, 52] {
        assert_eq!(
            decode_node(&with(&row, tag, &[0, 1])),
            Err(DecodeError::BadLength { tag }),
            "tag {tag}"
        );
    }
}
