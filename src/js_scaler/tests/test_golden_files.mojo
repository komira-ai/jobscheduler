# =============================================================================
# test_golden_files.mojo: the records files both languages read and write: the
# golden files of versions 1 and 2 (the files `crates/js-scaler/tests/records.rs`
# reads), and `records_mojo.json`, the file this writer writes and
# `crates/js-scaler/tests/mojo_record.rs` reads with the Rust reader.
#
# The port of the Rust tests of crates/js-scaler/tests/records.rs that read the
# golden files: the_records_file_has_this_text, the_golden_text_reads_back,
# a_version_1_file_is_read_and_written_back_as_version_2,
# a_version_2_file_without_the_time_of_its_last_write_reads_with_none,
# every_version_in_the_supported_range_reads and
# existing_records_files_still_load. The other tests of that file are in
# test_records_file.mojo and test_records_offer.mojo (which holds
# `test_a_phase_has_its_one_spelling`).
#
# Catches: a renamed or reordered field, a changed spelling, a field this writer
# writes that the Rust reader (which refuses an unknown key) does not know, an
# escape the Rust writer would write differently, and a version in the supported
# range with no golden file.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId
from js_types import Accelerator
from js_scaler import (
    Brake,
    Cooldown,
    CooldownReason,
    Go,
    HelloDimension,
    Millis,
    OLDEST,
    OfferCooldown,
    Phase,
    Record,
    Records,
    StoredExec,
    StoredOffer,
    VERSION,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import (
    MINUTE,
    SECOND,
    at,
    has,
    read_text,
    replace_once,
    sample,
    trim_end,
)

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


def test_the_records_file_has_this_text() raises:
    """(ported) The literal text of the records file, version 2, for a launch and
    for an orphan with every field set: names, order, the phase and reason
    spellings, the execution mode spelling and the times as milliseconds."""
    assert_equal(encode_records(sample()), trim_end(_golden()))


def test_the_golden_text_reads_back() raises:
    """(ported) The golden text reads back as the records it was written from,
    and an empty set of records reads back empty."""
    assert_true(_decode(_golden()) == sample())
    assert_true(_decode(encode_records(Records())) == Records())


def test_a_version_1_file_is_read_and_written_back_as_version_2() raises:
    """(ported) A file of version 1, written before the silent and missing times
    were kept, still reads with the times empty, is written back as version 2,
    and refuses a version 1 file with a version 2 key."""
    var old = _decode(_golden_v1())
    var expected = sample()
    expected.silent_since = Records().silent_since.copy()
    expected.missing_since = Records().missing_since.copy()
    expected.last_step = Optional[Millis]()
    assert_true(old == expected)
    var text = encode_records(old)
    assert_true(text.startswith('{\n  "version": 2,'))
    assert_true(_decode(text) == expected)

    var extra = replace_once(
        _golden_v1(), '"version": 1,', '"version": 1, "silent_since": {},'
    )
    var refused = String("")
    try:
        _ = decode_records(extra)
    except e:
        refused = String(e)
    assert_true(has(refused, "silent_since"))


def test_a_version_2_file_without_the_time_of_its_last_write_reads_with_none() raises:
    """(ported) A file of version 2 that names no time of its last write reads
    with none."""
    var old = replace_once(_golden(), ',\n  "last_step": 1000000040000', "")
    assert_false(has(old, "last_step"))
    var records = _decode(old)
    assert_false(Bool(records.last_step))
    var expected = sample()
    expected.last_step = Optional[Millis]()
    assert_true(records == expected)


def _refusal(text: String) -> String:
    """The text of the error `decode_records` raises for `text`."""
    try:
        _ = decode_records(text)
    except e:
        return String(e)
    return String("")


def test_every_version_in_the_supported_range_reads() raises:
    """(ported) Every version from `OLDEST` to `VERSION` reads, each from its own
    golden file, and is written back as `VERSION`; the versions on either side,
    and a number that only wraps into the range, are refused."""
    for version in range(Int(OLDEST), Int(VERSION) + 1):
        var text = read_text(_DIR + "records_v" + String(version) + ".json")
        var records = _decode(text)
        var again = encode_records(records)
        assert_true(again.startswith('{\n  "version": ' + String(VERSION) + ","))
        assert_true(_decode(again) == records)
    var below = UInt64(OLDEST) - 1
    var wrapped = UInt64(UInt32.MAX) + 2
    var versions = List[UInt64]()
    versions.append(below)
    versions.append(UInt64(VERSION) + 1)
    versions.append(wrapped)
    for version in versions:
        var text = replace_once(_golden(), '"version": 2', '"version": ' + String(version))
        assert_true(
            _refusal(text).startswith("records: version Some(" + String(version) + ")")
        )


def test_existing_records_files_still_load() raises:
    """(ported) The golden records files of both versions still load and are
    written back unchanged by the offer cool-downs: a file with none has no
    `cooled_offers` key, so the text of version 2 is the golden text itself."""
    var goldens = List[String]()
    goldens.append(_golden())
    goldens.append(_golden_v1())
    for golden in goldens:
        var read = _decode(golden)
        assert_equal(len(read.cooled_offers), 0)
        var text = encode_records(read)
        assert_false(has(text, "cooled_offers"))
        assert_true(_decode(text) == read)
    var v2 = _decode(_golden())
    assert_equal(encode_records(v2), trim_end(_golden()))
    for record in v2.instances:
        assert_true(record.offer.is_recorded())


# ---- the file the Mojo writer writes, the Rust reader reads ---------------------


def _a100() -> StoredOffer:
    return StoredOffer(
        id=String("gpu_8x_a100"),
        zone=Optional[String]("us-east-1a"),
        cpu_millis=96000,
        memory_bytes=1099511627776,
        disk_bytes=5497558138880,
        gpus=8,
        gpu_class=Optional[String]("nvidia-a100-sxm4-80gb"),
        os=String("linux"),
        arch=String("x86_64"),
        isa_level=Optional[String](),
        accelerator_facts=Optional[Accelerator](),
        exec=StoredExec.Container,
    )


def _cpu() -> StoredOffer:
    return StoredOffer(
        id=String("c7.large"),
        zone=Optional[String](),
        cpu_millis=2000,
        memory_bytes=4294967296,
        disk_bytes=0,
        gpus=0,
        gpu_class=Optional[String](),
        os=String("linux"),
        arch=String("arm64"),
        isa_level=Optional[String](),
        accelerator_facts=Optional[Accelerator](),
        exec=StoredExec.Container,
    )


def _mac() -> StoredOffer:
    return StoredOffer(
        id=String("mac2.metal"),
        zone=Optional[String]('z"q"'),
        cpu_millis=8000,
        memory_bytes=17179869184,
        disk_bytes=274877906944,
        gpus=0,
        gpu_class=Optional[String](),
        os=String("macos"),
        arch=String("arm64"),
        isa_level=Optional[String](),
        accelerator_facts=Optional[Accelerator](),
        exec=StoredExec.SandboxExec,
    )


def _made(
    pool: String,
    acquire: Optional[String],
    name: String,
    offer: StoredOffer,
    price: UInt64,
    phase: Phase,
    since: UInt64,
    launched: UInt64,
) raises -> Record:
    """A record with every optional field empty, and the flags clear."""
    var acquire_id = Optional[AcquireId]()
    if acquire:
        acquire_id = Optional[AcquireId](AcquireId.new(acquire.value()))
    return Record(
        pool=pool.copy(),
        acquire=acquire_id^,
        name=name.copy(),
        offer=offer.copy(),
        price_cents_per_hour=price,
        phase=phase,
        since=at(since),
        launched_at=at(launched),
        token_expires=Optional[Millis](),
        cloud_id=Optional[String](),
        retry_at=Optional[Millis](),
        attempt=0,
        gone_at=Optional[Millis](),
        registered=False,
        condemned=False,
        clean_lists=0,
        last_clean=Optional[Millis](),
        seen_live=False,
        ends_at=Optional[Millis](),
        provider=Optional[String](),
    )


def _mojo_records() raises -> Records:
    """The records of `records_mojo.json`: eleven machines in every phase, every
    field set somewhere, every cooldown reason, and the go, the kinds, the
    brakes and the offer cool-downs."""
    var records = Records()
    var planned = _made("gpu", "gpu-0001", "js-aaaaaaaaaaaa-0001", _a100(), 150, Phase.Planned, 0, 0)
    planned.retry_at = Optional[Millis](at(120000))
    planned.attempt = 2
    planned.provider = Optional[String]("second")
    records.instances.append(planned^)
    records.instances.append(
        _made("gpu", "gpu-0002", "js-aaaaaaaaaaaa-0002", _a100(), 150, Phase.Launching, 1000, 1000)
    )
    var unresolved = _made("gpu", "gpu-0003", "js-aaaaaaaaaaaa-0003", _a100(), 150, Phase.Unresolved, 2000, 2000)
    unresolved.attempt = 1
    records.instances.append(unresolved^)
    var booting = _made("cpu", "cpu-0004", "js-aaaaaaaaaaaa-0004", _cpu(), 12, Phase.Booting, 3000, 3000)
    booting.cloud_id = Optional[String]("i-0004")
    booting.provider = Optional[String]("first")
    records.instances.append(booting^)
    var registered = _made("cpu", "cpu-0005", "js-aaaaaaaaaaaa-0005", _cpu(), 12, Phase.Registered, 4000, 3500)
    registered.cloud_id = Optional[String]("i-0005")
    registered.registered = True
    registered.seen_live = True
    records.instances.append(registered^)
    var draining = _made("cpu", "cpu-0006", "js-aaaaaaaaaaaa-0006", _cpu(), 12, Phase.Draining, 5000, 3600)
    draining.token_expires = Optional[Millis](at(4000))
    draining.cloud_id = Optional[String]("i-0006")
    draining.registered = True
    draining.condemned = True
    draining.seen_live = True
    records.instances.append(draining^)
    var releasing = _made("mac", "mac-0007", "js-aaaaaaaaaaaa-0007", _mac(), 200, Phase.Releasing, 6000, 3700)
    releasing.cloud_id = Optional[String]("i-0007")
    releasing.attempt = 4
    releasing.registered = True
    releasing.seen_live = True
    records.instances.append(releasing^)
    records.instances.append(
        _made("mac", "mac-0008", "js-aaaaaaaaaaaa-0008", _mac(), 200, Phase.Refused, 7000, 7000)
    )
    var failed = _made("gpu", "gpu-0009", "js-aaaaaaaaaaaa-0009", _a100(), 150, Phase.Failed, 8000, 8000)
    failed.clean_lists = 1
    failed.last_clean = Optional[Millis](at(9000))
    records.instances.append(failed^)
    var gone = _made("gpu", "gpu-0010", "js-aaaaaaaaaaaa-0010", _a100(), 150, Phase.Gone, 10000, 500)
    gone.cloud_id = Optional[String]("i-0010")
    gone.attempt = 1
    gone.gone_at = Optional[Millis](at(10000))
    gone.registered = True
    gone.seen_live = True
    records.instances.append(gone^)
    var orphan = _made("gpu", None, "", _a100(), 150, Phase.Orphan, 11000, 11000)
    orphan.cloud_id = Optional[String]("i-stray")
    orphan.clean_lists = 2
    orphan.last_clean = Optional[Millis](at(12000))
    orphan.seen_live = True
    records.instances.append(orphan^)

    records.cooldowns.insert(String("a"), Cooldown(at(60000), CooldownReason.BootFailed))
    records.cooldowns.insert(String("b"), Cooldown(at(120000), CooldownReason.Quota))
    records.cooldowns.insert(String("c"), Cooldown(at(180000), CooldownReason.Denied))
    records.cooldowns.insert(String("d"), Cooldown(at(240000), CooldownReason.Shape))
    records.silent_since.insert(String("js-aaaaaaaaaaaa-0005"), at(30000))
    records.silent_since.insert(String('js-\u00e9-"q"\t'), at(31000))
    records.missing_since.insert(String("js-aaaaaaaaaaaa-0006"), at(40000))
    records.last_step = Optional[Millis](at(50000))
    records.go.insert(String("cpu"), Go(at(3000), 7))
    records.go.insert(String("gpu"), Go(at(1000), 0))
    records.pool_kinds.insert(String("cpu"), String("aws"))
    records.pool_kinds.insert(String("gpu"), String("lambdalabs"))
    records.pool_kinds.insert(String("mac"), String('kind "x" \u00e9'))
    records.brake.insert(String("cpu"), Brake(2, Optional[Millis]()))
    records.brake.insert(String("gpu"), Brake(0, Optional[Millis](at(45000))))
    var failed_first = List[HelloDimension]()
    failed_first.append(HelloDimension.AcceleratorModel)
    failed_first.append(HelloDimension.Disk)
    records.cooled_offers.append(
        OfferCooldown(
            provider=String("cloud"),
            offer=String("gpu_8x_h100"),
            zone=Optional[String]("z1"),
            until=at(3600000),
            pool=String("gpu"),
            host=String("js-aaaaaaaaaaaa-0003"),
            failed=failed_first^,
        )
    )
    var failed_second = List[HelloDimension]()
    failed_second.append(HelloDimension.AcceleratorCount)
    failed_second.append(HelloDimension.Architecture)
    failed_second.append(HelloDimension.Cpu)
    failed_second.append(HelloDimension.Memory)
    records.cooled_offers.append(
        OfferCooldown(
            provider=String("other"),
            offer=String("c7.large"),
            zone=Optional[String](),
            until=at(7200000),
            pool=String("cpu"),
            host=String("js-aaaaaaaaaaaa-0004"),
            failed=failed_second^,
        )
    )
    return records^


def test_the_mojo_writer_writes_the_file_the_rust_reader_reads() raises:
    """The bytes this writer writes for records with every field set are the
    bytes of `records_mojo.json`, which the Rust reader (refusing an unknown key)
    reads in `crates/js-scaler/tests/mojo_record.rs`; and this reader reads that
    file back as the same records."""
    var file = read_text(_DIR + "records_mojo.json")
    var records = _mojo_records()
    assert_equal(encode_records(records), trim_end(file))
    assert_true(_decode(file) == records)
    assert_true(has(file, '"provider": "second"'))
    assert_false(has(file, "isa_level"))
    assert_false(has(file, "ends_at"))
    assert_false(has(file, "accelerator_facts"))


def main() raises:
    test_the_records_file_has_this_text()
    test_the_golden_text_reads_back()
    test_a_version_1_file_is_read_and_written_back_as_version_2()
    test_a_version_2_file_without_the_time_of_its_last_write_reads_with_none()
    test_every_version_in_the_supported_range_reads()
    test_existing_records_files_still_load()
    test_the_mojo_writer_writes_the_file_the_rust_reader_reads()
    print("test_golden_files: PASS")
