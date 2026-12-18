//! The one slot layout of a class's curve ([`slot_of`], [`slot_ms`]): 2 s slots to 128 s, then
//! spans of 32 s to 24 hours, none open-ended.

use super::*;

/// Asserts the edges of the layout: slot 63 ends at 128 s where slot 64 begins, slots are
/// 32 s wide from there, and the last slot of the 24 hours ends at 86 400 s. An age on an edge
/// belongs to the slot that starts there.
#[test]
fn the_layout_is_2_s_slots_to_128_s_then_32_s_spans_to_24_hours_with_no_open_end() {
    assert_eq!(MAX_TAIL_SPANS, 2_696);
    assert_eq!(MAX_SLOTS, 2_760);
    assert_eq!(slot_of(0), 0);
    assert_eq!(slot_of(1_999), 0);
    assert_eq!(slot_of(2_000), 1);
    assert_eq!(slot_of(127_999), 63);
    assert_eq!(slot_of(128_000), 64);
    assert_eq!(slot_of(159_999), 64);
    assert_eq!(slot_of(160_000), 65);
    assert_eq!(slot_of(86_399_999), MAX_SLOTS - 1);
    assert_eq!(slot_of(86_400_000), MAX_SLOTS);
    assert_eq!(slot_ms(0), (0, 2_000));
    assert_eq!(slot_ms(63), (126_000, 128_000));
    assert_eq!(slot_ms(64), (128_000, 160_000));
    assert_eq!(slot_ms(65), (160_000, 192_000));
    assert_eq!(slot_ms(MAX_SLOTS - 1), (86_368_000, 86_400_000));
    for slot in [0, 1, 63, 64, 65, 500, MAX_SLOTS - 1] {
        let (start, end) = slot_ms(slot);
        assert_eq!(slot_of(start), slot);
        assert_eq!(slot_of(end - 1), slot);
        assert_eq!(slot_of(end), slot + 1);
    }
}
