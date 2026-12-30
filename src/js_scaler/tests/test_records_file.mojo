# =============================================================================
# test_records_file.mojo: what the records file's reader refuses, reads and
# keeps, and the keys it writes only while they hold something.
#
# The port of the Rust tests of crates/js-scaler/tests/records.rs that edit the
# golden text: a_file_that_is_not_records_of_this_version_is_refused,
# seen_live_is_kept_and_an_old_file_without_it_reads_true,
# seen_live_reads_from_a_version_1_file_with_and_without_it,
# a_stated_isa_level_crosses_the_records_file_both_ways,
# the_go_and_pool_kinds_keys_are_read_and_written_back,
# the_failure_brake_round_trips_and_an_older_file_reads_without_it,
# a_brake_with_an_unknown_field_and_no_failures_reads and
# an_offer_cooldown_round_trips_through_the_records_file; and the tests that run
# every refusal of the reader (a type that is not the field's, a number out of
# range, an unknown variant, a key the object does not have, a key repeated).
#
# Catches: a reader that refuses a file an earlier release wrote, one that reads
# a key and loses it on the next save, a writer that writes a key the release
# before refuses, an unknown key accepted where Rust refuses it and refused
# where Rust ignores it, and a number past its field read as a smaller one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import (
    Brake,
    Go,
    HelloDimension,
    Millis,
    OfferCooldown,
    Records,
    StoredOffer,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import (
    HOUR,
    MINUTE,
    at,
    has,
    offer,
    read_text,
    replace_once,
    sample,
    trim_end,
)
from js_types import IsaLevel

comptime _DIR: String = "golden/"


def _golden() raises -> String:
    return read_text(_DIR + "records_v2.json")


def _golden_v1() raises -> String:
    return read_text(_DIR + "records_v1.json")


def _decode(text: String) raises -> Records:
    try:
        return decode_records(text)
    except e:
        raise Error(String(e))


def _refusal(text: String) -> String:
    """The text of the error `decode_records` raises for `text`, empty when it
    reads."""
    try:
        _ = decode_records(text)
    except e:
        return String(e)
    return String("")


def test_a_file_that_is_not_records_of_this_version_is_refused() raises:
    """(ported) Text that is not JSON, a file of another version or of none, a
    field the format does not have, a missing field, and an acquire id that is
    not one are each refused, and each error says what is wrong."""
    assert_true(_refusal("{not json").startswith("records: "))
    var other = replace_once(_golden(), '"version": 2', '"version": 3')
    assert_equal(_refusal(other), "records: version Some(3), this reader reads 1 to 2")
    assert_equal(_refusal("{}"), "records: version None, this reader reads 1 to 2")
    var extra = replace_once(_golden(), '"version": 2,', '"version": 2, "surprise": 1,')
    assert_true(has(_refusal(extra), "surprise"))
    var missing = _golden().replace('"clean_lists": 0,', "")
    assert_true(has(_refusal(missing), "clean_lists"))
    var bad_id = _golden().replace("made-0-60", "not an id")
    assert_true(has(_refusal(bad_id), "an id is 1 to 128"))


def test_seen_live_is_kept_and_an_old_file_without_it_reads_true() raises:
    """(ported) `seen_live` survives the file, and a file written before the field
    existed (every record without it) still reads, with the field true."""
    var kept = _decode(encode_records(sample()))
    assert_false(kept.instances[0].seen_live)
    assert_true(kept.instances[1].seen_live)
    var old = _golden().replace(',\n      "seen_live": false', "").replace(
        ',\n      "seen_live": true', ""
    )
    assert_false(has(old, "seen_live"))
    var read = _decode(old)
    for record in read.instances:
        assert_true(record.seen_live)
    var expected = sample()
    expected.instances[0].seen_live = True
    assert_true(read == expected)


def test_seen_live_reads_from_a_version_1_file_with_and_without_it() raises:
    """(ported) The same for a file of version 1: the field is read where the file
    has it, reads true where it has none, and is written back, as version 2, with
    the value read."""
    var with_it = _decode(_golden_v1())
    assert_false(with_it.instances[0].seen_live)
    assert_true(with_it.instances[1].seen_live)
    var old = _golden_v1().replace(',\n      "seen_live": false', "").replace(
        ',\n      "seen_live": true', ""
    )
    assert_false(has(old, "seen_live"))
    var read = _decode(old)
    for record in read.instances:
        assert_true(record.seen_live)
    var text = encode_records(read)
    assert_true(text.startswith('{\n  "version": 2,'))
    assert_false(has(text, '"seen_live": false'))


def test_a_stated_isa_level_crosses_the_records_file_both_ways() raises:
    """(ported) The level is held by name and rebuilds the offer it was taken
    from; a file written with a stated level is byte for byte the file written
    with none; this release reads a file that carries the key, and one without
    it; a held name that is not a level rebuilds an offer stating none."""
    var original = offer("a10", 60)
    original.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    var stored = StoredOffer.from_offer(original)
    assert_equal(stored.isa_level.value(), "x86-64-v3")
    assert_true(stored.to_offer(60) == original)

    var with_level = sample()
    with_level.instances[0].offer = stored.copy()
    var without = with_level.copy()
    without.instances[0].offer.isa_level = Optional[String]()
    var written = encode_records(with_level)
    assert_equal(written, encode_records(without))
    assert_false(has(written, "isa_level"))
    assert_equal(encode_records(sample()), trim_end(_golden()))

    var previous = _decode(written)
    assert_false(Bool(previous.instances[0].offer.isa_level))
    var anchor = '"arch": "x86_64",'
    assert_true(has(written, anchor))
    var later = replace_once(written, anchor, anchor + ' "isa_level": "x86-64-v3",')
    var read = _decode(later)
    assert_true(read.instances[0].offer == stored)

    var unknown = stored.copy()
    unknown.isa_level = Optional[String]("x86-64-v9")
    assert_false(Bool(unknown.to_offer(60).isa_level))


def test_the_go_and_pool_kinds_keys_are_read_and_written_back() raises:
    """(ported) The `go` and `pool_kinds` keys are read, not dropped: a file of
    version 2 that holds them reads with the go and the kinds as written, writes
    them back, and reads again as the same records. A `go` of the wrong type is
    refused. The keys are absent from a file written while no pool has launched."""
    var with_keys = replace_once(
        _golden(),
        '"last_step"',
        '"go": {"gpu": {"at": 5, "settled": 7}},\n  "pool_kinds": {"gpu": "x"},\n  "last_step"',
    )
    var records = _decode(with_keys)
    assert_true(records.go.get(String("gpu")).value() == Go(Millis.new(5), 7))
    assert_equal(records.pool_kinds.get(String("gpu")).value(), "x")
    var text = encode_records(records)
    assert_true(has(text, '"go"') and has(text, '"pool_kinds"'))
    assert_true(_decode(text) == records)

    var without = _decode(_golden())
    assert_equal(len(without.go), 0)
    assert_equal(len(without.pool_kinds), 0)
    var odd = replace_once(_golden(), '"last_step"', '"go": 3,\n  "last_step"')
    assert_true(_refusal(odd).byte_length() > 0)


def test_the_failure_brake_round_trips_and_an_older_file_reads_without_it() raises:
    """(ported) The failure brake is written and read back whole (the count and
    the instant of the trip), a file written before the key reads with no brake,
    and a file without any brake has no `brake` key."""
    var records = _decode(_golden())
    assert_equal(len(records.brake), 0)
    assert_false(has(encode_records(records), '"brake"'))
    records.brake.insert(String("gpu"), Brake(2, Optional[Millis]()))
    records.brake.insert(String("tpu"), Brake(0, Optional[Millis](at(7 * MINUTE))))
    assert_equal(String(records.brake.get(String("gpu")).value()), "Brake { failures: 2, tripped_at: None }")
    var text = encode_records(records)
    assert_true(has(text, '"brake"'))
    assert_true(_decode(text) == records)
    var bare = replace_once(
        _golden(), '"last_step"', '"brake": {"gpu": {"failures": 1}},\n  "last_step"'
    )
    var read = _decode(bare)
    assert_equal(read.brake.get(String("gpu")).value().failures, 1)
    assert_false(Bool(read.brake.get(String("gpu")).value().tripped_at))


def test_a_brake_with_an_unknown_field_and_no_failures_reads() raises:
    """(ported) A brake written by a newer release reads: an extra field is
    ignored and a missing `failures` reads as zero, with the fields it does have
    kept."""
    var brake = '"brake": {"gpu": {"future": 7, "tripped_at": ' + String(at(7 * MINUTE).as_millis()) + '}},\n  "last_step"'
    var read = _decode(replace_once(_golden(), '"last_step"', brake))
    var held = read.brake.get(String("gpu")).value()
    assert_equal(held.failures, 0)
    assert_true(held.tripped_at.value() == at(7 * MINUTE))


def test_an_offer_cooldown_round_trips_through_the_records_file() raises:
    """(ported) An offer cool-down is written with its provider, instance type,
    zone, end, pool, host and failed dimensions in their spellings, reads back
    whole, and an entry a newer release wrote with a field this one does not know
    still reads; the cool-down store the records give holds the entry, and leaves
    out one whose provider is not a provider id."""
    var records = _decode(_golden())
    var failed = List[HelloDimension]()
    failed.append(HelloDimension.AcceleratorModel)
    failed.append(HelloDimension.Disk)
    records.cooled_offers.append(
        OfferCooldown(
            provider=String("cloud"),
            offer=String("gpu_8x_h100"),
            zone=Optional[String]("z1"),
            until=at(HOUR),
            pool=String("gpu"),
            host=String("js-made-0-60"),
            failed=failed^,
        )
    )
    var text = encode_records(records)
    var entry = '"cooled_offers": [\n    {\n      "provider": "cloud",\n      "offer": "gpu_8x_h100",\n      "zone": "z1",\n      "until": 1000003600000,\n      "pool": "gpu",\n      "host": "js-made-0-60",\n      "failed": [\n        "accelerator_model",\n        "disk"\n      ]\n    }\n  ]'
    assert_true(has(text, entry))
    assert_true(_decode(text) == records)
    assert_equal(len(records.offer_cooldowns()), 1)
    var newer = replace_once(
        text, '"host": "js-made-0-60",', '"host": "js-made-0-60", "reason": "later",'
    )
    assert_true(newer != text)
    assert_true(_decode(newer) == records)

    records.cooled_offers[0].provider = String("Not An Id")
    assert_false(Bool(records.cooled_offers[0].key()))
    assert_equal(len(records.offer_cooldowns()), 0)


# ---- every refusal of the reader ---------------------------------------------

comptime _OFFER: String = '{"id": "x", "cpu_millis": 1, "memory_bytes": 2, "disk_bytes": 3, "gpus": 0, "os": "linux", "arch": "x86_64", "exec": "container"}'

comptime _RECORD: String = '{"pool": "gpu", "acquire": "a-1", "name": "n", "offer": {"id": "x", "cpu_millis": 1, "memory_bytes": 2, "disk_bytes": 3, "gpus": 0, "os": "linux", "arch": "x86_64", "exec": "container"}, "price_cents_per_hour": 5, "phase": "gone", "since": 1, "launched_at": 2, "attempt": 0, "registered": false, "condemned": false, "clean_lists": 0}'


def _with_record(record: String) -> String:
    return String(
        '{"version": 2, "instances": [', record,
        '], "cooldowns": {}, "silent_since": {}, "missing_since": {}}',
    )


def _with_top(extra: String) -> String:
    """A file of version 2 with `extra` (a member and its comma) added."""
    return String(
        '{"version": 2, ', extra,
        '"instances": [], "cooldowns": {}, "silent_since": {}, "missing_since": {}}',
    )


def _rejects(text: String, part: String) raises:
    var refusal = _refusal(text)
    assert_true(refusal.startswith("records: "), String("wanted ", part, ", read without refusal or got: ", refusal))
    assert_true(has(refusal, part), String("wanted ", part, " in ", refusal))


def _edit(old: String, new: String) -> String:
    """The minimal record with `old` replaced by `new`."""
    return _with_record(replace_once(_RECORD, old, new))


def test_a_record_with_no_optional_key_reads_with_the_defaults() raises:
    """A record with only its required keys reads: each optional key is none and
    `seen_live` is true; a key repeated keeps its last value."""
    var records = _decode(_with_record(_RECORD))
    var record = records.instances[0].copy()
    assert_false(Bool(record.offer.zone))
    assert_false(Bool(record.offer.gpu_class))
    assert_false(Bool(record.token_expires))
    assert_false(Bool(record.cloud_id))
    assert_false(Bool(record.retry_at))
    assert_false(Bool(record.gone_at))
    assert_false(Bool(record.last_clean))
    assert_false(Bool(record.ends_at))
    assert_false(Bool(record.provider))
    assert_true(record.seen_live)
    var twice = _decode(_edit('"name": "n",', '"name": "first", "name": "n",'))
    assert_equal(twice.instances[0].name, "n")
    var explicit = _decode(
        _edit('"attempt": 0,', '"attempt": 0, "cloud_id": null, "ends_at": 5, "provider": "p", "seen_live": false,')
    )
    assert_false(Bool(explicit.instances[0].cloud_id))
    assert_equal(explicit.instances[0].ends_at.value().as_millis(), 5)
    assert_equal(explicit.instances[0].provider.value(), "p")
    assert_false(explicit.instances[0].seen_live)


def test_a_record_is_refused_for_each_thing_wrong_with_it() raises:
    """Every refusal of a record: an unknown key, a missing key, an unknown
    variant, a value of another type, a number out of its field's range and a
    float, a negative number and a quoted number."""
    _rejects(_edit('"attempt": 0,', '"attempt": 0, "extra": 1,'), "unknown field `extra`")
    _rejects(_edit('"pool": "gpu", ', ""), "missing field `pool`")
    _rejects(_edit('"offer": ', '"offers": '), "unknown field `offers`")
    _rejects(_edit('"phase": "gone"', '"phase": "nope"'), "unknown variant `nope`, expected one of `planned`")
    _rejects(_edit('"phase": "gone"', '"phase": 3'), "invalid type: integer `3`, expected a string")
    _rejects(_edit('"exec": "container"', '"exec": "native"'), "expected `container` or `sandbox-exec`")
    _rejects(_edit('"price_cents_per_hour": 5', '"price_cents_per_hour": 1.5'), "floating point `1.5`, expected u64")
    _rejects(_edit('"price_cents_per_hour": 5', '"price_cents_per_hour": -1'), "integer `-1`, expected u64")
    _rejects(_edit('"price_cents_per_hour": 5', '"price_cents_per_hour": "5"'), 'string "5", expected u64')
    _rejects(_edit('"price_cents_per_hour": 5', '"price_cents_per_hour": 1e3'), "expected u64")
    _rejects(_edit('"price_cents_per_hour": 5', '"price_cents_per_hour": 18446744073709551616'), "invalid value: integer `18446744073709551616`, expected u64")
    _rejects(_edit('"attempt": 0', '"attempt": 4294967296'), "invalid value: integer `4294967296`, expected u32")
    _rejects(_edit('"clean_lists": 0', '"clean_lists": 256'), "invalid value: integer `256`, expected u8")
    _rejects(_edit('"registered": false', '"registered": 1'), "expected a boolean")
    _rejects(_edit('"name": "n"', '"name": 5'), "expected a string")
    _rejects(_edit('"name": "n"', '"name": null'), "invalid type: null, expected a string")
    _rejects(_edit('"name": "n"', '"name": true'), "invalid type: boolean `true`")
    _rejects(_edit('"name": "n"', '"name": false'), "invalid type: boolean `false`")
    _rejects(_edit('"name": "n"', '"name": []'), "invalid type: sequence")
    _rejects(_edit('"name": "n"', '"name": {}'), "invalid type: map")
    _rejects(_edit('"acquire": "a-1", ', ""), "missing field `acquire`")
    _rejects(_edit('"acquire": "a-1"', '"acquire": 5'), "expected a string")
    _rejects(_edit('"since": 1', '"since": null'), "expected u64")
    _rejects(_edit('"attempt": 0,', '"attempt": 0, "gone_at": "x",'), "expected u64")
    _rejects(_with_record("3"), "invalid type: integer `3`, expected struct Record")
    _rejects(_edit('"gpus": 0', '"gpus": 4294967296'), "expected u32")
    _rejects(_edit('"gpus": 0, ', ""), "missing field `gpus`")
    _rejects(_edit('"exec": "container"', '"exec": "container", "extra": 1'), "unknown field `extra`")
    var offer_text = '{"id": "x", "cpu_millis": 1, "memory_bytes": 2, "disk_bytes": 3, "gpus": 0, "os": "linux", "arch": "x86_64", "exec": "container"}'
    _rejects(_edit(offer_text, "7"), "expected struct StoredOffer")


def test_a_number_above_the_largest_instant_reads_as_the_largest_instant() raises:
    """An instant above `i64::MAX` reads as `i64::MAX`, as `Millis` saturates; a
    count above the field's range is refused, not clamped."""
    var read = _decode(_edit('"since": 1', '"since": 9223372036854775808'))
    assert_equal(read.instances[0].since.as_millis(), 9223372036854775807)
    var most = _decode(_edit('"since": 1', '"since": 18446744073709551615'))
    assert_equal(most.instances[0].since.as_millis(), 9223372036854775807)


def test_the_other_objects_of_the_file_are_refused_as_they_are_in_rust() raises:
    """The cooldowns, the goes and the top level refuse a key they do not know
    and a value of another type; the brakes and the offer cool-downs ignore a
    key they do not know and refuse a value of another type."""
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": [], "silent_since": {}, "missing_since": {}}',
        "expected a map",
    )
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": {"a": {"until": 1, "reason": "quota", "x": 1}}, "silent_since": {}, "missing_since": {}}',
        "unknown field `x`",
    )
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": {"a": {"until": 1, "reason": "later"}}, "silent_since": {}, "missing_since": {}}',
        "unknown variant `later`, expected one of `boot_failed`, `quota`, `denied`, `shape`",
    )
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": {"a": 1}, "silent_since": {}, "missing_since": {}}',
        "expected struct Cooldown",
    )
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": {"a": {"until": 1}}, "silent_since": {}, "missing_since": {}}',
        "missing field `reason`",
    )
    _rejects(_with_top('"go": {"a": {"at": 1, "settled": 2, "x": 3}}, '), "unknown field `x`")
    _rejects(_with_top('"go": {"a": 4}, '), "expected struct Go")
    _rejects(_with_top('"go": {"a": {"at": 1}}, '), "missing field `settled`")
    _rejects(_with_top('"pool_kinds": {"a": 1}, '), "expected a string")
    _rejects(_with_top('"pool_kinds": 1, '), "expected a map")
    _rejects(_with_top('"brake": {"a": 1}, '), "expected struct Brake")
    _rejects(_with_top('"brake": {"a": {"failures": "x"}}, '), "expected u32")
    _rejects(_with_top('"brake": 1, '), "expected a map")
    _rejects(_with_top('"last_step": "x", '), "expected u64")
    _rejects(_with_top('"cooled_offers": 1, '), "expected a sequence")
    _rejects(_with_top('"cooled_offers": [1], '), "expected struct OfferCooldown")
    _rejects(
        '{"version": 2, "instances": [], "cooldowns": {}, "silent_since": [], "missing_since": {}}',
        "expected a map",
    )
    _rejects(_with_top('"go": null, '), "expected a map")
    var cooled = '"cooled_offers": [{"provider": "p", "offer": "o", "until": 1, "pool": "q", "host": "h", "failed": '
    _rejects(_with_top(cooled + '"cpu"}], '), "expected a sequence")
    _rejects(_with_top(cooled + "[1]}], "), "expected a string")
    _rejects(_with_top(cooled + '["bad"]}], '), "unknown variant `bad`, expected one of `accelerator_model`")
    _rejects(_with_top('"cooled_offers": [{"provider": "p"}], '), "missing field `failed`")
    var read = _decode(_with_top(cooled + '["memory"], "zone": null, "extra": 1}], "brake": {"a": {"extra": 1, "failures": 3}}, '))
    assert_equal(len(read.cooled_offers), 1)
    assert_false(Bool(read.cooled_offers[0].zone))
    assert_equal(read.brake.get(String("a")).value().failures, 3)
    _rejects('{"version": 1, "instances": [], "cooldowns": []}', "expected a map")
    _rejects('{"version": 1, "instances": 4, "cooldowns": {}}', "expected a sequence")
    _rejects('{"version": 1, "cooldowns": {}}', "missing field `instances`")
    _rejects('{"version": 2, "instances": [], "cooldowns": {}, "missing_since": {}}', "missing field `silent_since`")


def test_the_version_is_judged_before_the_rest_of_the_file() raises:
    """A root that is not an object, a version that is missing, a float, a
    string, a negative number, `-0` or one too large for a `u64` names no
    version; one past the range names it; the last of a repeated `version`
    counts."""
    assert_equal(_refusal("[]"), "records: version None, this reader reads 1 to 2")
    assert_equal(_refusal('{"version": "2"}'), "records: version None, this reader reads 1 to 2")
    assert_equal(_refusal('{"version": 2.0}'), "records: version None, this reader reads 1 to 2")
    assert_equal(_refusal('{"version": -1}'), "records: version None, this reader reads 1 to 2")
    assert_equal(_refusal('{"version": -0}'), "records: version None, this reader reads 1 to 2")
    assert_equal(
        _refusal('{"version": 18446744073709551616}'),
        "records: version None, this reader reads 1 to 2",
    )
    assert_equal(_refusal('{"version": 7}'), "records: version Some(7), this reader reads 1 to 2")
    assert_equal(
        _refusal('{"version": 1, "version": 0}'),
        "records: version Some(0), this reader reads 1 to 2",
    )
    assert_true(has(_refusal('{"version": 0, "version": 2}'), "missing field"))


def main() raises:
    test_a_file_that_is_not_records_of_this_version_is_refused()
    test_seen_live_is_kept_and_an_old_file_without_it_reads_true()
    test_seen_live_reads_from_a_version_1_file_with_and_without_it()
    test_a_stated_isa_level_crosses_the_records_file_both_ways()
    test_the_go_and_pool_kinds_keys_are_read_and_written_back()
    test_the_failure_brake_round_trips_and_an_older_file_reads_without_it()
    test_a_brake_with_an_unknown_field_and_no_failures_reads()
    test_an_offer_cooldown_round_trips_through_the_records_file()
    test_a_record_with_no_optional_key_reads_with_the_defaults()
    test_a_record_is_refused_for_each_thing_wrong_with_it()
    test_a_number_above_the_largest_instant_reads_as_the_largest_instant()
    test_the_other_objects_of_the_file_are_refused_as_they_are_in_rust()
    test_the_version_is_judged_before_the_rest_of_the_file()
    print("test_records_file: PASS")
