//! What placement predicted, on an allocation row (tag 17): it round-trips, an older row
//! without it reads as none, bytes this build cannot read as a prediction read as none and
//! never fail the row, and the layout is pinned.

use js_types::{
    CpuBasis, CpuPrediction, CurveMode, HostProjection, MemoryBasis, MemoryPrediction, Prediction,
    Slots,
};

use crate::codec::tests::{allocation, shape, with, without};
use crate::codec::{decode_allocation, encode_allocation, field_of};
use crate::record::{AllocationRecord, SizedFrom};

const PREDICTION: u16 = 17;
const SIZED_FROM: u16 = 16;

fn allocation_row(allocation: &AllocationRecord) -> Vec<u8> {
    encode_allocation(allocation).expect("encodes")
}

fn slots(base: u64) -> Slots {
    Slots::new((0..65).map(|slot| base + slot).collect()).expect("65 slots")
}

fn sample() -> Prediction {
    Prediction {
        at_ms: 1_700_000_000_123,
        mode: CurveMode::On,
        cpu: CpuPrediction {
            flat_millis: 2000,
            basis: CpuBasis::Curve(slots(100)),
            booked_by_curve: true,
            kind_curve: Some(slots(40)),
        },
        memory: MemoryPrediction {
            flat_mib: 512,
            basis: MemoryBasis::Unscored,
        },
        host_cpu: Some(HostProjection {
            charged: slots(4000),
            residual: 300,
            limit: 8800,
        }),
        host_memory: None,
    }
}

fn predicted(prediction: Option<Prediction>) -> AllocationRecord {
    AllocationRecord {
        prediction,
        ..allocation(shape())
    }
}

/// A prediction reads back as written, and its field holds exactly the bytes of
/// `Prediction::encode`; none writes no field. It catches a prediction lost on the way through
/// the row, a field of other bytes, and a none written as a value.
#[test]
fn a_prediction_round_trips_as_its_own_encoding() {
    let row = allocation_row(&predicted(Some(sample())));
    assert_eq!(field_of(&row, PREDICTION), Some(sample().encode()));
    assert_eq!(decode_allocation(&row), Ok(predicted(Some(sample()))));
    let row = allocation_row(&predicted(None));
    assert_eq!(field_of(&row, PREDICTION), None);
    assert_eq!(decode_allocation(&row), Ok(predicted(None)));
}

/// A row an older build wrote, with no prediction tag, reads with none, and a row with a
/// prediction differs from it by that one field. It catches a row from before the field refused
/// or read as having a prediction, and a prediction written beside other fields' bytes.
#[test]
fn an_allocation_row_without_the_prediction_tag_reads_as_none() {
    let with_one = allocation_row(&AllocationRecord {
        sized_from: Some(SizedFrom::Cold),
        ..predicted(Some(sample()))
    });
    let older = without(&with_one, PREDICTION);
    assert_eq!(
        decode_allocation(&older),
        Ok(AllocationRecord {
            sized_from: Some(SizedFrom::Cold),
            ..predicted(None)
        })
    );
    assert_eq!(field_of(&older, SIZED_FROM), Some(vec![3]));
    assert_eq!(
        older,
        allocation_row(&AllocationRecord {
            sized_from: Some(SizedFrom::Cold),
            ..predicted(None)
        })
    );
}

/// Bytes that are no prediction this build reads (nothing, a later format byte, a cut
/// encoding, noise) read as none and the row still decodes. It catches a later build's
/// prediction failing an older reader's row.
#[test]
fn an_unreadable_prediction_reads_as_none() {
    let row = allocation_row(&predicted(Some(sample())));
    let encoded = sample().encode();
    let mut later = encoded.clone();
    later[0] = 255;
    let cut = encoded[..encoded.len() - 3].to_vec();
    for value in [Vec::new(), vec![255], later, cut, vec![0, 1, 2, 3]] {
        let odd = with(&row, PREDICTION, &value);
        assert_eq!(decode_allocation(&odd), Ok(predicted(None)), "{value:?}");
    }
}
