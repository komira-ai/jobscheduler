//! What a `memory-curve` refusal's terms say of a host's jobs at the slot it names, read from
//! parts the tests build by hand: each job's charge there and what set it, its class and age,
//! what it reports holding, and the terms' totals.

use js_jobs::JobId;
use js_sizing::MEMORY_SLOTS;

use super::{MemoryTerms, Part, TOP};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The part of the job `id` of `class`, `age_s` old: charged `ahead` at every slot, its curve
/// (`curved`) or flat booking giving `base`, holding `held` by a fresh report.
fn part(
    (id, class, age_s): (&str, Option<&str>, Option<u64>),
    (base, ahead, curved): (u64, u64, bool),
    held: Option<u64>,
) -> Part {
    Part {
        job: JobId::parse(id).unwrap(),
        class: class.map(str::to_owned),
        age_ms: age_s.map(|age| age * 1_000),
        ahead: vec![ahead; MEMORY_SLOTS],
        base: vec![base; MEMORY_SLOTS],
        curved,
        held,
        floors: true,
    }
}

/// Asserts what the terms say of seven jobs on a host, read at slot 70 (320 s ahead: 64 slots of
/// 2 s, then 6 of 32 s), with 2 GiB of leases, 10 GiB of residual and a reading of 40 GiB:
/// - `cur`, of `c`, 900 s old, charged 8 GiB by its curve and holding 3 GiB: `by=curve`;
/// - `hld`, of `c`, 600 s old, curve 2 GiB, holding 7 GiB and charged it: `by=held`;
/// - `flr`, of `d`, 300 s old, curve 2 GiB, holding 1 GiB, charged 6 GiB: `by=floor`;
/// - `flt`, named its memory, placed and not started, charged its flat 5 GiB: `-`, `age=-`,
///   `held=-`, `by=flat`;
/// - `tie`, of `e`, charged 5 GiB like `flt` and named after it, so listed after it;
/// - `low`, of `f`, and `out`, of `g`, 1 GiB each: past the five charged the most, so left out
///   of `top`, and `g` (named after `f`, the same charge) left out of `classes`.
///
/// Jobs 33 GiB (8 + 7 + 6 + 5 + 5 + 1 + 1), held 11 GiB by the three that report, and those
/// three charged 10 GiB beyond what they hold (5 + 0 + 5); `jobs + leases + residual` is 45 GiB. The text is compared whole. Catches a job's charge read at a slot other
/// than the refusal's, a cause named wrongly, a job or class beyond the five listed, an order
/// other than the most charged first, a report counted for a job that has none, and a total
/// that is not the sum of the parts.
#[test]
fn terms_name_the_jobs_and_classes_charged_the_most_and_what_set_each_charge() {
    let parts = [
        part(("low", Some("f"), Some(10)), (GIB, GIB, true), None),
        part(("flt", None, None), (5 * GIB, 5 * GIB, false), None),
        part(("tie", Some("e"), Some(20)), (5 * GIB, 5 * GIB, true), None),
        part(
            ("cur", Some("c"), Some(900)),
            (8 * GIB, 8 * GIB, true),
            Some(3 * GIB),
        ),
        part(
            ("hld", Some("c"), Some(600)),
            (2 * GIB, 7 * GIB, true),
            Some(7 * GIB),
        ),
        part(
            ("flr", Some("d"), Some(300)),
            (2 * GIB, 6 * GIB, true),
            Some(GIB),
        ),
        part(("out", Some("g"), Some(10)), (GIB, GIB, true), None),
    ];
    let terms = MemoryTerms::at(70, &parts, (2 * GIB, 10 * GIB, 40 * GIB));
    assert_eq!(terms.top.len(), TOP);
    assert_eq!(terms.classes.len(), TOP);
    assert_eq!(
        (terms.jobs, terms.held, terms.above_held),
        (33 * GIB, 11 * GIB, 10 * GIB)
    );
    assert_eq!(terms.jobs + terms.leases + terms.residual, 45 * GIB);
    let expected = " slot=70 ahead=320s jobs=33792MiB leases=2048MiB residual=10240MiB \
                    reading=40960MiB reported=3/7 held=11264MiB above_held=10240MiB \
                    top=[cur c age=900s charge=8192MiB held=3072MiB by=curve; \
                    hld c age=600s charge=7168MiB held=7168MiB by=held; \
                    flr d age=300s charge=6144MiB held=1024MiB by=floor; \
                    flt - age=- charge=5120MiB held=- by=flat; \
                    tie e age=20s charge=5120MiB held=- by=curve] \
                    classes=[c n=2 charge=15360MiB held=10240MiB; d n=1 charge=6144MiB \
                    held=1024MiB; - n=1 charge=5120MiB held=0MiB; e n=1 charge=5120MiB \
                    held=0MiB; f n=1 charge=1024MiB held=0MiB]";
    assert_eq!(terms.to_string(), expected);
}

/// Asserts the terms of a host with no job (its charge is its leases and residual alone) at slot
/// 0, and a job whose rows end before the slot read at their last figure: `top=[]` and
/// `classes=[]` with every job total 0; one job 64 MiB at its last slot is read there at slot 119.
/// Catches terms that fail on an empty host and a slot past a short row read as nothing.
#[test]
fn terms_of_a_host_with_no_job_and_of_a_slot_past_a_short_row() {
    let empty = MemoryTerms::at(0, &[], (MIB, 0, 3 * MIB));
    let expected = " slot=0 ahead=0s jobs=0MiB leases=1MiB residual=0MiB reading=3MiB \
                    reported=0/0 held=0MiB above_held=0MiB top=[] classes=[]";
    assert_eq!(empty.to_string(), expected);

    let mut short = part(("short", Some("s"), Some(1)), (0, 0, true), Some(64 * MIB));
    short.ahead = vec![0, 64 * MIB];
    short.base = vec![0, 64 * MIB];
    let read = MemoryTerms::at(MEMORY_SLOTS - 1, &[short], (0, 0, 64 * MIB));
    assert_eq!(read.jobs, 64 * MIB);
    assert!(
        read.to_string()
            .contains("top=[short s age=1s charge=64MiB held=64MiB by=curve]"),
        "{read}"
    );
}

/// Asserts what set the charges of jobs on a host charged by the mean charge, which has no class
/// floor: `car`, curve 1 GiB, holding 4 GiB and charged 2 GiB (its report carried ahead by half
/// of its class's runs still running) is `by=held`; `own`, holding 3 GiB and charged it, is
/// `by=held`; `mid`, charged its curve's 2 GiB, is `by=curve`. Catches a carried report named
/// `floor` on a host where no floor is charged, which would send a reader after a class floor
/// that does not exist.
#[test]
fn on_a_host_with_no_class_floor_a_charge_above_the_curve_is_the_job_s_report() {
    let mean = |mut part: Part| {
        part.floors = false;
        part
    };
    let parts = [
        mean(part(
            ("car", Some("c"), Some(30)),
            (GIB, 2 * GIB, true),
            Some(4 * GIB),
        )),
        mean(part(
            ("own", Some("c"), Some(20)),
            (GIB, 3 * GIB, true),
            Some(3 * GIB),
        )),
        mean(part(
            ("mid", Some("d"), Some(10)),
            (2 * GIB, 2 * GIB, true),
            None,
        )),
    ];
    let terms = MemoryTerms::at(5, &parts, (0, 0, 7 * GIB));
    let top = terms.to_string();
    let expected = "top=[own c age=20s charge=3072MiB held=3072MiB by=held; \
                    car c age=30s charge=2048MiB held=4096MiB by=held; \
                    mid d age=10s charge=2048MiB held=- by=curve]";
    assert!(top.contains(expected), "{top}");
}
