//! The stored form of a key and of a class's profiles (`stored`): what a server keeps so that the
//! next server books every class as the last one did.

use super::*;

/// The unsigned LEB128 varint of `value`, as the stored forms write it.
fn varint(value: u64) -> Vec<u8> {
    let mut out = Vec::new();
    let mut value = value;
    while value >= 0x80 {
        out.push((value & 0x7f) as u8 | 0x80);
        value >>= 7;
    }
    out.push(value as u8);
    out
}

/// A text as the stored forms write it: its length and its bytes.
fn text(text: &[u8]) -> Vec<u8> {
    [varint(text.len() as u64), text.to_vec()].concat()
}

/// A stored key's bytes from its parts as they are written, so a test can write what no key
/// encodes to.
fn key_bytes(instance: &[u8], basis: u8, shape: u64, cfg: (u8, u64)) -> Vec<u8> {
    [
        vec![1],
        text(instance),
        text(b"linux-x86_64"),
        vec![basis],
        varint(shape),
        vec![cfg.0],
        varint(cfg.1),
    ]
    .concat()
}

/// A profile in `unit` that learned `runs` runs, each `secs` seconds long (some past the 128 s of
/// the start slots), so it holds kept runs, a tail and scores.
fn learned(unit: Unit, runs: u32, secs: u32) -> Profile {
    let mut profile = Profile::new(unit);
    for run in 0..runs {
        let points: Vec<u32> = (0..secs + run).map(|s| 3 + (s + run) % 17).collect();
        let series = RunSeries {
            granularity_secs: 1,
            points: &points,
            run_usec: u64::from(secs + run) * 1_000_000,
        };
        let _ = profile.check_and_learn(series, 1_000_000 + u64::from(run) * 60_000, run % 5 != 0);
    }
    profile
}

/// A class that learned enough runs to hold every field: kept runs with a tail, scores (one of
/// them an overrun or not), both windows with a set and an unset flag, and an end time that needs
/// all ten bytes of a varint.
fn lived_class() -> StoredClass {
    let mut series = SeriesWindow::default();
    let mut held_out = HeldOut::default();
    for n in 0..20 {
        series.push(n % 3 != 0);
        held_out.push(n % 4 == 0);
    }
    StoredClass {
        cpu: learned(CPU_UNIT, 80, 150),
        series,
        memory: learned(MEMORY_UNIT, 12, 40),
        held_out,
        last_ended_ms: u64::MAX,
    }
}

/// A class's profiles round-trip: the bytes decode to the same profiles, windows and end time,
/// which predict what the profiles they were written from predict, and the same class always
/// encodes to the same bytes. Catches a stored class that loses a kept run, a score, a window's
/// flag or the end time, so that a restarted server would book a class's curve, or judge its
/// checks, differently from the server that learned it.
#[test]
fn a_stored_class_round_trips() {
    let class = lived_class();
    assert_eq!(
        class.cpu.runs(),
        MAX_RUNS,
        "the CPU profile keeps its last 64 runs"
    );
    assert!(class.cpu.window().runs > 0, "the CPU profile scored runs");
    assert!(
        class.cpu.tail(10_000_000).is_some(),
        "a run reached past 128 s"
    );
    let bytes = class.encode();
    assert_eq!(
        bytes,
        class.encode(),
        "the same class encodes to the same bytes"
    );
    let decoded = StoredClass::decode(&bytes).expect("a stored class decodes");
    assert_eq!(decoded, class);
    let at = 10_000_000;
    assert_eq!(decoded.cpu.level(at), class.cpu.level(at));
    assert_eq!(decoded.cpu.slot_p90(3, at), class.cpu.slot_p90(3, at));
    assert_eq!(decoded.memory.tail(at), class.memory.tail(at));
    let empty = StoredClass {
        cpu: Profile::new(CPU_UNIT),
        series: SeriesWindow::default(),
        memory: Profile::new(MEMORY_UNIT),
        held_out: HeldOut::default(),
        last_ended_ms: 0,
    };
    assert_eq!(empty.encode(), vec![1, 0, 0, 0, 0, 0, 0, 0]);
    assert_eq!(StoredClass::decode(&empty.encode()), Some(empty));
}

/// A stored class decodes only when it is exactly the bytes a class encodes to: nothing, a
/// record cut short anywhere or followed by a byte, another version, and a byte changed into a
/// flag that is neither 0 nor 1 or a varint not in its shortest form all decode to `None`.
/// Catches a decoder that loads part of a row, or a row a later build wrote, as if it were whole.
#[test]
fn a_stored_class_that_is_not_exactly_one_record_does_not_decode() {
    let bytes = lived_class().encode();
    assert_eq!(StoredClass::decode(&[]), None);
    for len in 0..bytes.len() {
        assert_eq!(StoredClass::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(
        StoredClass::decode(&[bytes.clone(), vec![0]].concat()),
        None
    );
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(StoredClass::decode(&later), None, "another version");
    // The empty class with its last flag-free field, the end time 0, written in two bytes.
    assert_eq!(StoredClass::decode(&[1, 0, 0, 0, 0, 0, 0, 0x80, 0]), None);
    // The empty class with a check window of one run whose flag is 2.
    assert_eq!(StoredClass::decode(&[1, 0, 0, 1, 2, 0, 0, 0, 0]), None);
}

/// The lists of a stored class hold no more than a class keeps: more than 64 kept runs, a run of
/// more than 64 slots, a last slot of more than 2 s, more than 16 scores and a check window of
/// more than 16 runs do not decode, nor does a slot, a covered length or a peak past its type.
/// Catches a decoder whose lists grow past what the learner keeps, which no learner could have
/// written and which would hold memory without bound.
#[test]
fn a_stored_class_holds_no_list_longer_than_a_class_keeps() {
    // A class whose CPU profile holds the given runs and whose every other list is empty.
    let with_runs = |runs: &[Vec<u8>]| {
        let count = u64::try_from(runs.len()).unwrap_or(0);
        [vec![1], varint(count), runs.concat(), vec![0; 6]].concat()
    };
    // One kept run: its end, its slots, the seconds of its last slot and four counters.
    let run = |slots: &[u64], covered: u64, tail_peak: u64| {
        let count = u64::try_from(slots.len()).unwrap_or(0);
        let slots: Vec<u8> = slots.iter().flat_map(|slot| varint(*slot)).collect();
        [
            varint(9),
            varint(count),
            slots,
            varint(covered),
            varint(10),
            varint(0),
            varint(0),
            varint(tail_peak),
        ]
        .concat()
    };
    let whole = with_runs(&[run(&[4, 5], 2, 0)]);
    assert!(
        StoredClass::decode(&whole).is_some(),
        "one run of two slots decodes"
    );
    let too_covered = with_runs(&[run(&[4, 5], 3, 0)]);
    assert_eq!(
        StoredClass::decode(&too_covered),
        None,
        "a last slot of 3 s"
    );
    let covered_past_u8 = with_runs(&[run(&[4], 256, 0)]);
    assert_eq!(
        StoredClass::decode(&covered_past_u8),
        None,
        "covered past u8"
    );
    let slot_past_u32 = with_runs(&[run(&[1 << 32], 2, 0)]);
    assert_eq!(StoredClass::decode(&slot_past_u32), None, "a slot past u32");
    let peak_past_u32 = with_runs(&[run(&[4], 2, 1 << 32)]);
    assert_eq!(StoredClass::decode(&peak_past_u32), None, "a peak past u32");
    let slots_65: Vec<u64> = vec![1; 65];
    let long_run = with_runs(&[run(&slots_65, 2, 0)]);
    assert_eq!(StoredClass::decode(&long_run), None, "a run of 65 slots");
    let slots_64: Vec<u64> = vec![1; 64];
    let longest_run = with_runs(&[run(&slots_64, 2, 0)]);
    assert!(
        StoredClass::decode(&longest_run).is_some(),
        "a run of 64 slots"
    );
    let runs_65 = with_runs(&vec![run(&[4], 2, 0); 65]);
    assert_eq!(StoredClass::decode(&runs_65), None, "65 kept runs");
    let runs_64 = with_runs(&vec![run(&[4], 2, 0); 64]);
    assert!(
        StoredClass::decode(&runs_64).is_some(),
        "64 kept runs decode"
    );
    // 17 scores of the CPU profile, then the rest empty.
    let scores_17 = [vec![1, 0], varint(17), [3, 4, 0].repeat(17), vec![0; 5]].concat();
    assert_eq!(StoredClass::decode(&scores_17), None, "17 scores");
    let scores_16 = [vec![1, 0], varint(16), [3, 4, 1].repeat(16), vec![0; 5]].concat();
    assert!(
        StoredClass::decode(&scores_16).is_some(),
        "16 scores decode"
    );
    // 17 flags in check 4's window, then in check 3's.
    let series_17 = [vec![1, 0, 0], varint(17), vec![1; 17], vec![0; 4]].concat();
    assert_eq!(StoredClass::decode(&series_17), None, "17 series flags");
    let series_16 = [vec![1, 0, 0], varint(16), vec![1; 16], vec![0; 4]].concat();
    assert!(
        StoredClass::decode(&series_16).is_some(),
        "16 series flags decode"
    );
    let held_17 = [vec![1, 0, 0, 0, 0, 0], varint(17), vec![0; 17], vec![0]].concat();
    assert_eq!(StoredClass::decode(&held_17), None, "17 held-out flags");
}

/// A key round-trips with and without a configuration, on both bases, and an instance's name in
/// any UTF-8; the same key always encodes to the same bytes. Catches a stored key that a
/// restarted server would read back as another class's.
#[test]
fn a_stored_key_round_trips() {
    let keys = [
        key(Basis::Cgroup, None),
        key(Basis::Cgroup, Some(0)),
        key(Basis::MacFootprint, Some(u64::MAX)),
        Key::new(
            Instance::new("kbf-é"),
            PlatformClass::new(""),
            Basis::MacFootprint,
            Shape(u64::MAX),
            None,
        ),
    ];
    for key in keys {
        let bytes = key.encode();
        assert_eq!(bytes, key.encode());
        assert_eq!(Key::decode(&bytes), Some(key));
    }
    let written = key_bytes(b"main", 0, 7, (0, 0));
    assert_eq!(Key::decode(&written), Some(key(Basis::Cgroup, None)));
    let with_cfg = key_bytes(b"main", 1, 7, (1, 3));
    assert_eq!(
        Key::decode(&with_cfg),
        Some(Key::new(
            Instance::new("main"),
            PlatformClass::new("linux-x86_64"),
            Basis::MacFootprint,
            Shape(7),
            Some(Cfg(3)),
        ))
    );
}

/// A stored key decodes only when it is exactly the bytes a key encodes to: nothing, a record
/// cut short or followed by a byte, another version, a name that is not UTF-8 or is longer than
/// 4096 bytes, a flag of 2, a configuration's hash where there is none, a varint not in its
/// shortest form, one of eleven bytes and one past 64 bits all decode to `None`. Catches a row
/// name that reads back as a key no class has.
#[test]
fn a_stored_key_that_is_not_exactly_one_record_does_not_decode() {
    let bytes = key_bytes(b"main", 0, 7, (1, 3));
    assert!(Key::decode(&bytes).is_some());
    assert_eq!(Key::decode(&[]), None);
    for len in 0..bytes.len() {
        assert_eq!(Key::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(Key::decode(&[bytes.clone(), vec![0]].concat()), None);
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(Key::decode(&later), None, "another version");
    assert_eq!(Key::decode(&key_bytes(&[0xff, 0xfe], 0, 7, (0, 0))), None);
    let long = vec![b'a'; 4097];
    assert_eq!(Key::decode(&key_bytes(&long, 0, 7, (0, 0))), None);
    let longest = vec![b'a'; 4096];
    assert!(Key::decode(&key_bytes(&longest, 0, 7, (0, 0))).is_some());
    assert_eq!(
        Key::decode(&key_bytes(b"main", 2, 7, (0, 0))),
        None,
        "basis 2"
    );
    assert_eq!(
        Key::decode(&key_bytes(b"main", 0, 7, (0, 3))),
        None,
        "a hash, no cfg"
    );
    // The shape 7 as two bytes, then as eleven bytes that all carry on, then past 64 bits.
    let two = [vec![1], text(b"m"), text(b""), vec![0, 0x87, 0x00, 0, 0]].concat();
    assert_eq!(Key::decode(&two), None, "a varint not in its shortest form");
    let eleven = [
        vec![1],
        text(b"m"),
        text(b""),
        vec![0],
        vec![0x80; 11],
        vec![0, 0],
    ]
    .concat();
    assert_eq!(Key::decode(&eleven), None, "a varint of eleven bytes");
    let past = [
        vec![1],
        text(b"m"),
        text(b""),
        vec![0],
        vec![0xff; 9],
        vec![0x7f, 0, 0],
    ]
    .concat();
    assert_eq!(Key::decode(&past), None, "a varint past 64 bits");
    let most = [
        vec![1],
        text(b"m"),
        text(b""),
        vec![0],
        vec![0xff; 9],
        vec![0x01, 0, 0],
    ]
    .concat();
    let decoded = Key::decode(&most).expect("u64::MAX as ten bytes decodes");
    assert_eq!(decoded.shape(), Shape(u64::MAX));
}
