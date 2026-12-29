//! The records file the Mojo scaler (`src/js_scaler`) writes, read by this crate's reader.
//!
//! `golden/records_mojo.json` has every field the Mojo writer emits set: eleven machines in
//! every phase, every cooldown reason, and the go, the kinds, the brakes and the offer
//! cool-downs. The Mojo test `test_the_mojo_writer_writes_the_file_the_rust_reader_reads`
//! asserts that its writer writes exactly these bytes from values built in the test; this
//! file asserts that this reader, which refuses a key it does not know, reads the bytes as
//! the values below and that this writer writes the same bytes back.

use js_scaler::{CooldownReason, HelloDimension, Phase, Records, StoredExec};

const MOJO: &str = include_str!("golden/records_mojo.json");

const START: u64 = 1_000_000_000_000;

fn ms(records_ms: u64) -> u64 {
    records_ms - START
}

/// Asserts that this reader reads the Mojo writer's file: each machine's phase, provider,
/// offer shape and optional fields, every cooldown reason, the silent, missing and last-step
/// times, the go, the kinds, the brakes and the offer cool-downs, field by field; and that
/// this crate's writer writes the same bytes back, so neither side adds or drops a key.
/// Catches a field one writer writes and the other reader does not know, and a key order or
/// escape the two writers spell differently.
#[test]
fn the_records_file_the_mojo_scaler_writes_reads_as_its_values() {
    let records = Records::decode(MOJO).unwrap();
    assert_eq!(records.instances.len(), 11);
    let phases: Vec<Phase> = records.instances.iter().map(|r| r.phase).collect();
    assert_eq!(
        phases,
        [
            Phase::Planned,
            Phase::Launching,
            Phase::Unresolved,
            Phase::Booting,
            Phase::Registered,
            Phase::Draining,
            Phase::Releasing,
            Phase::Refused,
            Phase::Failed,
            Phase::Gone,
            Phase::Orphan,
        ]
    );

    let planned = &records.instances[0];
    assert_eq!(planned.pool, "gpu");
    assert_eq!(planned.acquire.as_ref().unwrap().as_str(), "gpu-0001");
    assert_eq!(planned.name, "js-aaaaaaaaaaaa-0001");
    assert_eq!(planned.provider.as_deref(), Some("second"));
    assert_eq!(planned.attempt, 2);
    assert_eq!(planned.retry_at.map(|t| ms(t.as_millis())), Some(120_000));
    assert_eq!(planned.price_cents_per_hour, 150);
    assert_eq!(planned.offer.id, "gpu_8x_a100");
    assert_eq!(planned.offer.zone.as_deref(), Some("us-east-1a"));
    assert_eq!(planned.offer.cpu_millis, 96_000);
    assert_eq!(planned.offer.memory_bytes, 1_099_511_627_776);
    assert_eq!(planned.offer.disk_bytes, 5_497_558_138_880);
    assert_eq!(planned.offer.gpus, 8);
    assert_eq!(
        planned.offer.gpu_class.as_deref(),
        Some("nvidia-a100-sxm4-80gb")
    );
    assert_eq!(planned.offer.exec, StoredExec::Container);
    assert_eq!(planned.offer.accelerator_facts, None);
    assert_eq!(planned.offer.isa_level, None);
    assert_eq!(planned.ends_at, None);
    assert!(!planned.seen_live);

    let booting = &records.instances[3];
    assert_eq!(booting.provider.as_deref(), Some("first"));
    assert_eq!(booting.cloud_id.as_deref(), Some("i-0004"));
    assert_eq!(booting.offer.zone, None);
    assert_eq!(booting.offer.gpu_class, None);
    assert_eq!(booting.offer.arch, "arm64");

    let draining = &records.instances[5];
    assert!(draining.registered && draining.condemned && draining.seen_live);
    assert_eq!(
        draining.token_expires.map(|t| ms(t.as_millis())),
        Some(4_000)
    );

    let releasing = &records.instances[6];
    assert_eq!(releasing.attempt, 4);
    assert_eq!(releasing.offer.exec, StoredExec::SandboxExec);
    assert_eq!(releasing.offer.zone.as_deref(), Some("z\"q\""));
    assert_eq!(releasing.offer.os, "macos");

    let failed = &records.instances[8];
    assert_eq!(failed.clean_lists, 1);
    assert_eq!(failed.last_clean.map(|t| ms(t.as_millis())), Some(9_000));

    let gone = &records.instances[9];
    assert_eq!(gone.gone_at.map(|t| ms(t.as_millis())), Some(10_000));

    let orphan = &records.instances[10];
    assert_eq!(orphan.acquire, None);
    assert_eq!(orphan.name, "");
    assert_eq!(orphan.cloud_id.as_deref(), Some("i-stray"));
    assert_eq!(orphan.clean_lists, 2);

    let reasons: Vec<(&str, CooldownReason, u64)> = records
        .cooldowns
        .iter()
        .map(|(key, c)| (key.as_str(), c.reason, ms(c.until.as_millis())))
        .collect();
    assert_eq!(
        reasons,
        [
            ("a", CooldownReason::BootFailed, 60_000),
            ("b", CooldownReason::Quota, 120_000),
            ("c", CooldownReason::Denied, 180_000),
            ("d", CooldownReason::Shape, 240_000),
        ]
    );

    let silent: Vec<(&str, u64)> = records
        .silent_since
        .iter()
        .map(|(key, t)| (key.as_str(), ms(t.as_millis())))
        .collect();
    assert_eq!(
        silent,
        [
            ("js-aaaaaaaaaaaa-0005", 30_000),
            ("js-\u{e9}-\"q\"\t", 31_000)
        ]
    );
    assert_eq!(
        records.missing_since["js-aaaaaaaaaaaa-0006"].as_millis(),
        START + 40_000
    );
    assert_eq!(records.last_step.map(|t| ms(t.as_millis())), Some(50_000));

    assert_eq!(records.go["cpu"].settled, 7);
    assert_eq!(ms(records.go["cpu"].at.as_millis()), 3_000);
    assert_eq!(records.go["gpu"].settled, 0);
    assert_eq!(ms(records.go["gpu"].at.as_millis()), 1_000);
    assert_eq!(records.pool_kinds["cpu"], "aws");
    assert_eq!(records.pool_kinds["gpu"], "lambdalabs");
    assert_eq!(records.pool_kinds["mac"], "kind \"x\" \u{e9}");
    assert_eq!(records.brake["cpu"].failures, 2);
    assert_eq!(records.brake["cpu"].tripped_at, None);
    assert_eq!(records.brake["gpu"].failures, 0);
    assert_eq!(
        records.brake["gpu"].tripped_at.map(|t| ms(t.as_millis())),
        Some(45_000)
    );

    assert_eq!(records.cooled_offers.len(), 2);
    let first = &records.cooled_offers[0];
    assert_eq!(first.provider, "cloud");
    assert_eq!(first.offer, "gpu_8x_h100");
    assert_eq!(first.zone.as_deref(), Some("z1"));
    assert_eq!(ms(first.until.as_millis()), 3_600_000);
    assert_eq!(first.pool, "gpu");
    assert_eq!(first.host, "js-aaaaaaaaaaaa-0003");
    assert_eq!(
        first.failed,
        [HelloDimension::AcceleratorModel, HelloDimension::Disk]
    );
    let second = &records.cooled_offers[1];
    assert_eq!(second.provider, "other");
    assert_eq!(second.zone, None);
    assert_eq!(ms(second.until.as_millis()), 7_200_000);
    assert_eq!(
        second.failed,
        [
            HelloDimension::AcceleratorCount,
            HelloDimension::Architecture,
            HelloDimension::Cpu,
            HelloDimension::Memory
        ]
    );

    assert_eq!(records.encode().unwrap(), MOJO.trim_end());
}
