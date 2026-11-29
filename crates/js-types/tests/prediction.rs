//! What placement predicted for an attempt, and the bytes it is kept in.

use js_types::{
    CpuBasis, CpuPrediction, CurveChecks, CurveMode, HostProjection, MemoryBasis, MemoryPrediction,
    PREDICTION_SLOTS, Prediction, Slots,
};

/// Slots of `f(slot)`.
fn slots(f: impl Fn(u64) -> u64) -> Slots {
    let values = (0..PREDICTION_SLOTS as u64).map(f).collect();
    Slots::new(values).unwrap()
}

/// A prediction with every field set: a job its kind's curve booked, on a host with both
/// tables.
fn full() -> Prediction {
    Prediction {
        at_ms: 1_764_000_000_123,
        mode: CurveMode::On,
        cpu: CpuPrediction {
            flat_millis: 4_250,
            basis: CpuBasis::Curve(slots(|slot| 250 + slot * 300)),
            booked_by_curve: true,
            kind_curve: Some(slots(|slot| 250 + slot * 300)),
        },
        memory: MemoryPrediction {
            flat_mib: 16_384,
            basis: MemoryBasis::Curve(slots(|slot| 2_048 + (slot % 7) * 512)),
        },
        host_cpu: Some(HostProjection {
            charged: slots(|slot| 90_000 - slot * 1_000),
            residual: 3_500,
            limit: 96_800,
        }),
        host_memory: Some(HostProjection {
            charged: slots(|slot| 200_000 + slot),
            residual: 12,
            limit: 257_024,
        }),
    }
}

/// A prediction of a flat job on a host with no table.
fn flat(cpu: CpuBasis, memory: MemoryBasis) -> Prediction {
    Prediction {
        at_ms: 7,
        mode: CurveMode::Shadow,
        cpu: CpuPrediction {
            flat_millis: 22_000,
            basis: cpu,
            booked_by_curve: false,
            kind_curve: None,
        },
        memory: MemoryPrediction {
            flat_mib: 4_096,
            basis: memory,
        },
        host_cpu: None,
        host_memory: None,
    }
}

/// Asserts that every kind of prediction reads back as it was written: each CPU basis
/// (curve, named, no profile, gated with each set of failed checks), each memory basis, both
/// modes, the flag set and not, a kind curve that booked, one that would have and none, and a
/// host with and without each table.
#[test]
fn a_prediction_reads_back_as_written() {
    let mut all = vec![full()];
    for bits in 0..16u8 {
        let checks = CurveChecks {
            scored: bits & 1 != 0,
            shaped: bits & 2 != 0,
            calibrated: bits & 4 != 0,
            usable: bits & 8 != 0,
        };
        all.push(flat(CpuBasis::Gated(checks), MemoryBasis::Unscored));
    }
    all.push(flat(CpuBasis::Named, MemoryBasis::Named));
    all.push(flat(CpuBasis::NoProfile, MemoryBasis::NoProfile));
    all.push(flat(CpuBasis::Named, MemoryBasis::HeldOut));
    let mut cpu_only = full();
    cpu_only.host_memory = None;
    all.push(cpu_only);
    let mut memory_only = full();
    memory_only.host_cpu = None;
    memory_only.cpu.booked_by_curve = false;
    all.push(memory_only);
    let mut class_curve = full();
    class_curve.cpu.kind_curve = None;
    all.push(class_curve);
    let mut kind_in_shadow = flat(CpuBasis::NoProfile, MemoryBasis::NoProfile);
    kind_in_shadow.cpu.kind_curve = Some(slots(|slot| 900 - slot));
    all.push(kind_in_shadow);
    for prediction in all {
        let bytes = prediction.encode();
        assert_eq!(
            Prediction::decode(&bytes),
            Some(prediction.clone()),
            "{bytes:?}"
        );
    }
}

/// Asserts that a slot of any value, the largest and a fall from it to 0 among them, reads
/// back exactly. Catches a difference between slots that overflows.
#[test]
fn slots_of_any_value_read_back_exactly() {
    let mut prediction = full();
    let values = |slot: u64| match slot % 3 {
        0 => u64::MAX,
        1 => 0,
        _ => u64::MAX / 3,
    };
    prediction.cpu.basis = CpuBasis::Curve(slots(values));
    prediction.at_ms = u64::MAX;
    let bytes = prediction.encode();
    assert_eq!(Prediction::decode(&bytes), Some(prediction));
}

/// Asserts the bytes of a flat prediction, field by field: the format byte, then each field
/// as its tag, its length and its value, in tag order. Pins the layout a later release reads.
#[test]
fn a_flat_prediction_has_a_fixed_layout() {
    let prediction = flat(
        CpuBasis::Gated(CurveChecks {
            scored: true,
            shaped: false,
            calibrated: true,
            usable: false,
        }),
        MemoryBasis::Unscored,
    );
    let expected = [
        1, // format
        1, 1, 7, // at_ms
        2, 1, 1, // mode: shadow
        3, 3, 0xf0, 0xab, 0x01, // CPU flat: 22,000
        4, 2, 4, 0b0101, // CPU basis: gated, scored and calibrated held
        6, 1, 0, // CPU flags: not booked by curve
        7, 2, 0x80, 0x20, // memory flat: 4,096 MiB
        8, 1, 4, // memory basis: unscored
    ];
    assert_eq!(prediction.encode(), expected);
}

/// Asserts that a slot that is the one before moved by 1 takes one byte: a curve's slots cost
/// a byte each where it moves little.
#[test]
fn a_curve_that_moves_little_takes_a_byte_a_slot() {
    let mut prediction = flat(CpuBasis::NoProfile, MemoryBasis::NoProfile);
    let before = prediction.encode().len();
    prediction.cpu.basis = CpuBasis::Curve(slots(|slot| 40 + slot % 2));
    // The field's tag and its length (one byte for 65), and a byte a slot.
    assert_eq!(prediction.encode().len(), before + 2 + PREDICTION_SLOTS);
}

/// Asserts that a field a later release adds, under a tag this one does not know, is skipped:
/// the prediction around it reads as written.
#[test]
fn a_field_of_a_later_release_is_skipped() {
    let prediction = full();
    for tag in [13u8, 99, 255] {
        let mut bytes = prediction.encode();
        bytes.extend([tag, 3, 9, 9, 9]);
        assert_eq!(
            Prediction::decode(&bytes),
            Some(prediction.clone()),
            "{tag}"
        );
    }
}

/// Asserts the bytes of a kind curve: a field of its own, tag 12, after the CPU flags and
/// before the memory fields, its slots written as a basis curve's are. Asserts too that a
/// prediction with no kind curve has no such field, so that it is byte for byte what a
/// release before the field wrote (`a_flat_prediction_has_a_fixed_layout`).
#[test]
fn a_kind_curve_is_a_field_of_its_own_after_the_cpu_flags() {
    let mut prediction = flat(CpuBasis::NoProfile, MemoryBasis::NoProfile);
    let before = prediction.encode();
    prediction.cpu.kind_curve = Some(slots(|slot| 40 + slot % 2));
    let bytes = prediction.encode();
    let flags = before.windows(3).position(|w| w == [6, 1, 0]).unwrap() + 3;
    let mut expected = before[..flags].to_vec();
    expected.extend([12, PREDICTION_SLOTS as u8, 80]);
    expected.extend((1..PREDICTION_SLOTS).map(|slot| if slot % 2 == 1 { 2 } else { 1 }));
    expected.extend(&before[flags..]);
    assert_eq!(bytes, expected);
    assert!(!before.windows(2).any(|w| w == [12, PREDICTION_SLOTS as u8]));
}

/// Asserts that a kind curve this release cannot read (too few slots, bytes after its last
/// slot, or none) reads as no kind curve, and that the rest of the prediction reads as
/// written: the field is a report's, and losing it loses no booking. Catches a decode that
/// drops the whole prediction for it, and one that reads a curve with bytes left over.
#[test]
fn a_kind_curve_it_cannot_read_is_none_and_the_rest_reads() {
    let mut expected = full();
    expected.cpu.kind_curve = None;
    let good = expected.encode();
    let mut long = vec![0u8; PREDICTION_SLOTS];
    long.push(0);
    for value in [vec![0u8; PREDICTION_SLOTS - 1], long, Vec::new()] {
        let mut bytes = good.clone();
        bytes.push(12);
        bytes.push(u8::try_from(value.len()).unwrap());
        bytes.extend(&value);
        assert_eq!(
            Prediction::decode(&bytes),
            Some(expected.clone()),
            "{}",
            value.len()
        );
    }
}

/// Asserts that a flags byte with bits this release does not know reads as its first bit says.
#[test]
fn flag_bits_it_does_not_know_are_ignored() {
    for booked in [false, true] {
        let mut prediction = full();
        prediction.cpu.booked_by_curve = booked;
        let mut bytes = prediction.encode();
        let at = bytes.windows(3).position(|w| w[..2] == [6, 1]).unwrap();
        bytes[at + 2] |= 0b1111_1110;
        assert_eq!(Prediction::decode(&bytes), Some(prediction));
    }
}

/// Asserts that bytes this release cannot read are no prediction: no bytes, a later format
/// byte, a field cut short, a length past the end, a varint over 64 bits, a mode, basis or flag
/// byte it does not know, a curve or host of too few slots or with no limit, a host field with bytes after its
/// limit, and each field it needs missing.
#[test]
fn bytes_it_cannot_read_are_no_prediction() {
    let good = full().encode();
    let mut later = good.clone();
    later[0] = 2;
    // A field's length as a varint of ten bytes whose last carries more than bit 63, and of
    // eleven bytes.
    let mut over_63 = vec![1u8, 1];
    over_63.extend([0xff; 9]);
    over_63.push(0x7f);
    let mut over_70 = vec![1u8, 1];
    over_70.extend([0xff; 9]);
    over_70.extend([0x81, 0]);
    let cut: Vec<u8> = good[..good.len() - 1].to_vec();
    let mut long = vec![1u8, 1];
    long.extend([0x80; 3]);
    let flat_bytes = flat(CpuBasis::Named, MemoryBasis::Named).encode();
    let replace = |tag: u8, value: &[u8]| {
        let mut bytes = vec![1u8];
        let mut rest = &flat_bytes[1..];
        while let [field, len, after @ ..] = rest {
            let len = usize::from(*len);
            if *field != tag {
                bytes.extend([*field, len as u8]);
                bytes.extend(&after[..len]);
            }
            rest = &after[len..];
        }
        bytes.push(tag);
        bytes.push(value.len() as u8);
        bytes.extend(value);
        bytes
    };
    let mut bad = vec![
        Vec::new(),
        later,
        over_63,
        over_70,
        cut,
        long,
        vec![1u8, 1, 5, 7],
        replace(2, &[3]),
        replace(2, &[1, 1]),
        replace(4, &[5]),
        replace(4, &[1]),
        replace(4, &[4]),
        replace(6, &[0, 0]),
        replace(8, &[6]),
        replace(8, &[1]),
        replace(1, &[0x80]),
        replace(1, &[1, 2]),
        replace(10, &[0; 64]),
        replace(11, &[0; 66]),
        replace(11, &[0; 68]),
    ];
    let cpu_curve = |len: usize| {
        let mut bytes = replace(4, &[1]);
        bytes.extend([5, u8::try_from(len).unwrap()]);
        bytes.extend(vec![0; len]);
        bytes
    };
    bad.push(cpu_curve(64));
    for tag in [1u8, 2, 3, 4, 6, 7, 8] {
        let mut bytes = vec![1u8];
        let mut rest = &flat_bytes[1..];
        while let [field, len, after @ ..] = rest {
            let len = usize::from(*len);
            if *field != tag {
                bytes.extend([*field, len as u8]);
                bytes.extend(&after[..len]);
            }
            rest = &after[len..];
        }
        bad.push(bytes);
    }
    for bytes in bad {
        assert_eq!(Prediction::decode(&bytes), None, "{bytes:?}");
    }
    // A curve of exactly 65 slots, and a host of 65 slots and two varints, read.
    assert!(Prediction::decode(&cpu_curve(65)).is_some());
    assert!(Prediction::decode(&replace(10, &[0; 67])).is_some());
}

/// Asserts that slots are exactly 65 values, that a slot past the last reads the last, and
/// that a host's projection at a slot adds its charges, its residual and a booking.
#[test]
fn slots_hold_sixty_five_values_and_a_host_adds_its_parts() {
    assert!(Slots::new(vec![0; 64]).is_none());
    assert!(Slots::new(vec![0; 66]).is_none());
    let curve = slots(|slot| slot);
    assert_eq!(curve.get(3), 3);
    assert_eq!(curve.get(64), 64);
    assert_eq!(curve.get(500), 64);
    assert_eq!(curve.as_slice().len(), PREDICTION_SLOTS);
    let host = HostProjection {
        charged: slots(|slot| slot * 10),
        residual: 5,
        limit: 100,
    };
    assert_eq!(host.with(2, 7), 32);
    let full_host = HostProjection {
        charged: slots(|_| u64::MAX),
        residual: 1,
        limit: 0,
    };
    assert_eq!(full_host.with(0, 1), u64::MAX);
}

/// Asserts that a job is predicted its curve's value at a slot when it has one, else its flat
/// number at every slot, for CPU and for memory.
#[test]
fn a_job_is_predicted_its_curve_else_its_flat_number() {
    let curved = full();
    assert_eq!(curved.cpu_at(2), 850);
    assert_eq!(curved.memory_at(8), 2_560);
    for (cpu, memory) in [
        (CpuBasis::Named, MemoryBasis::Named),
        (CpuBasis::NoProfile, MemoryBasis::NoProfile),
        (CpuBasis::Named, MemoryBasis::HeldOut),
        (
            CpuBasis::Gated(CurveChecks {
                scored: false,
                shaped: true,
                calibrated: true,
                usable: true,
            }),
            MemoryBasis::Unscored,
        ),
    ] {
        let prediction = flat(cpu, memory);
        assert_eq!(prediction.cpu_at(5), 22_000);
        assert_eq!(prediction.memory_at(64), 4_096);
    }
}

/// Asserts the names of the failed checks, in order, and the names of the modes.
#[test]
fn failed_checks_and_modes_are_named() {
    let none = CurveChecks {
        scored: true,
        shaped: true,
        calibrated: true,
        usable: true,
    };
    assert!(none.failed().is_empty());
    let all = CurveChecks {
        scored: false,
        shaped: false,
        calibrated: false,
        usable: false,
    };
    assert_eq!(all.failed(), ["scored", "shaped", "calibrated", "usable"]);
    let some = CurveChecks {
        shaped: false,
        usable: false,
        ..none
    };
    assert_eq!(some.failed(), ["shaped", "usable"]);
    assert_eq!(CurveMode::Shadow.as_str(), "shadow");
    assert_eq!(CurveMode::On.as_str(), "on");
}
