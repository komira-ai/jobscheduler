# =============================================================================
# test_codec_rootfs_fields.mojo: the file-system fields of a job row: the layers,
# mounts and host ports (tags 54 to 56), the agent's code of a refused start (57),
# the code of an input that failed (58), and the format byte of a job without an
# image; their round trips, what a job without them writes, and every way their
# values can fail to parse; the provider kind of a layer and of a mount source.
#
# The port of crates/js-jobs/src/codec/rootfs_fields_tests.rs.
#
# Differences from the Rust tests:
# - Tags are written as numbers (the tags of crates/js-jobs/src/codec/
#   rootfs_fields.rs), not through the tag constants, so a renumbering done
#   consistently in the encoder and the decoder still fails here.
# - `plain_job` is the fixture of `js_jobs.codec.fixtures`; `field_of`, `with`,
#   `without` and `rearranged` are private helpers of this file, on `Fields` and
#   `Writer`.
# - A js_wire `MountSource` is made by `MountSource.from_host_path` and
#   `MountSource.from_provider`, a `Layer` by `Layer.from_*`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_wire import JobMount, Layer, MountMode, MountSource, Propagation
from js_jobs._utf8 import is_utf8, text_of as utf8_text_of
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u32, items_of
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import bare_job, full_job, plain_job
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.rootfs_fields import FORMAT_NO_IMAGE
from js_jobs.record_rows import JobRecord
from js_jobs.states import JobState, StartFailure


def _b(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    """The UTF-8 bytes of `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """`a` followed by `b`."""
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _repeat(piece: String, count: Int) -> String:
    """`piece` written `count` times."""
    var out = String()
    for _ in range(count):
        out += piece
    return out^


def _nul_text() -> String:
    """The text `x`, a NUL, `y`, a NUL."""
    return utf8_text_of(_b(0x78, 0, 0x79, 0)).value()


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """`items` framed as a list value: each item's length (`u32`, big-endian),
    then its bytes."""
    var out = List[UInt8]()
    for i in range(len(items)):
        out.extend(Span(be_u32(UInt32(len(items[i])))))
        out.extend(Span(items[i]))
    return out^


def _one(a: List[UInt8]) -> List[UInt8]:
    """A list value of one item."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    return _framed(items)


def _two(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """A list value of two items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    return _framed(items)


def _write(fields: Fields) raises -> List[UInt8]:
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _field_of(row: List[UInt8], tag: Int) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, FORMAT_NO_IMAGE)
        return fields.take_raw(UInt16(tag))
    except:
        return None


def _with(row: List[UInt8], tag: Int, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, FORMAT_NO_IMAGE)
    fields.insert_raw(UInt16(tag), value.copy())
    return _write(fields)


def _without(row: List[UInt8], tag: Int) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, FORMAT_NO_IMAGE)
    _ = fields.take_raw(UInt16(tag))
    return _write(fields)


def _rearranged(row: List[UInt8]) raises -> List[UInt8]:
    """`row` with its fields in descending tag order."""
    var fields = Fields.parse(row, FORMAT_NO_IMAGE)
    var out = List[UInt8]()
    out.append(fields.format)
    var tags = fields.tags()
    var i = len(tags) - 1
    while i >= 0:
        var value = fields.get_raw(tags[i]).value().copy()
        out.append(UInt8(tags[i] >> 8))
        out.append(UInt8(tags[i] & 0xFF))
        out.extend(Span(be_u32(UInt32(len(value)))))
        out.extend(Span(value))
        i -= 1
    return out^


def _is(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    if not found:
        return False
    return found.value() == expected


def _has(row: List[UInt8], tag: Int) -> Bool:
    return Bool(_field_of(row, tag))


def _job_row(job: JobRecord) raises -> List[UInt8]:
    return encode_job(job)


def _err(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a job")
    assert_equal(why.value(), expected, what)


def _imageless_job() -> JobRecord:
    """`full_job` with no image: a root of layers alone."""
    var job = full_job()
    job.spec.image = None
    return job^


def _parts() -> List[List[UInt8]]:
    """The parts of a read-only host-path mount of `/srv/a` at `/work/a`, with no
    option set."""
    var parts = List[List[UInt8]]()
    parts.append(_cat(_b(0), _text("/srv/a")))
    parts.append(_text("/work/a"))
    parts.append(_b(0))
    parts.append(List[UInt8]())
    parts.append(_b(0))
    parts.append(_b(0))
    return parts^


def _parts_with(at: Int, part: List[UInt8]) -> List[List[UInt8]]:
    """The parts with the part at `at` replaced by `part`."""
    var parts = _parts()
    parts[at] = part.copy()
    return parts^


def _mount_value(parts: List[List[UInt8]]) -> List[UInt8]:
    """The value of a mounts list holding one mount of `parts`."""
    return _one(_framed(parts))


def _check_row_with(
    row: List[UInt8], tag: Int, value: List[UInt8], expected: DecodeError, what: String
) raises:
    _expect(_err(_with(row, tag, value)), expected, what)


def test_every_rootfs_field_reads_back_as_written() raises:
    """A job with two layers of each kind, a copy-on-write mount with a sub_path
    and no_exec, a read-write one with neither, two host ports, a refused start's
    code and an input failure reads back as written. Catches a field written and
    not read back, or read into another."""
    var job = full_job()
    assert_true(len(job.spec.layers) > 0 and len(job.spec.mounts) > 0, "layers and mounts")
    assert_true(len(job.spec.host_ports) > 0 and Bool(job.start_failure_detail), "ports and a code")
    assert_true(decode_job(_job_row(job)) == job, "the job reads back")


def test_a_job_without_the_fields_writes_the_row_it_wrote_before() raises:
    """The row of a job without them is the full row without tags 54 to 58, and a
    bare job writes none of them. Catches a job that names none of the fields
    writing a tag for them, so that its row would not be the bytes a build before
    them wrote."""
    var stripped = _job_row(full_job())
    for tag in range(54, 59):
        stripped = _without(stripped, tag)
    assert_true(stripped == _job_row(plain_job()), "the full row without tags 54 to 58")
    var bare = _job_row(bare_job())
    for tag in range(54, 59):
        assert_false(_has(bare, tag), "tag " + String(tag))


def test_a_row_from_before_the_fields_reads_with_none() raises:
    """Such a row reads with no layer, mount or host port, no refused start's code
    and no input failure. Catches a row of a build from before the fields read
    with any of them."""
    var row = _job_row(plain_job())
    assert_true(decode_job(row) == plain_job(), "the plain job")
    var refused = plain_job()
    refused.state = JobState.failed_to_start(StartFailure.AgentRefused)
    var read = decode_job(_job_row(refused))
    assert_false(Bool(read.start_failure_detail), "no code")


def test_a_job_without_an_image_is_written_with_the_second_format_byte() raises:
    """The row of a job without an image has the second format byte, no tag 2, and
    reads back; a job with an image has the first. Catches the row of a job
    without an image written with the format byte a build before the field reads
    as its own (it would then fail the row, and a listing with it, as corrupt)."""
    var job = _imageless_job()
    var row = _job_row(job)
    assert_equal(row[0], FORMAT_NO_IMAGE)
    assert_equal(FORMAT_NO_IMAGE, 2)
    assert_false(_has(row, 2), "no image tag")
    assert_true(decode_job(row) == job, "reads back")
    assert_equal(_job_row(full_job())[0], FORMAT)


def test_only_the_second_format_byte_may_lack_an_image() raises:
    """A format-1 row without an image is `Missing`, a second-format row that holds
    an image reads, and a field rewritten in a second-format row keeps its format
    byte. Catches a format-1 row without an image read as a job without one, and a
    field rewritten in a second-format row losing its format byte."""
    var row = _without(_job_row(full_job()), 2)
    assert_equal(row[0], FORMAT)
    _expect(_err(row), DecodeError.missing(2), "a format-1 row without an image")
    var second = _job_row(full_job())
    second[0] = FORMAT_NO_IMAGE
    assert_true(decode_job(second) == full_job(), "a second-format row with an image")
    var imageless = _job_row(_imageless_job())
    var edited = _with(imageless, 57, _text("input-unavailable"))
    assert_equal(edited[0], FORMAT_NO_IMAGE)
    assert_true(
        decode_job(_rearranged(imageless)) == _imageless_job(), "a row in descending tag order"
    )


def test_a_kind_value_or_option_this_build_does_not_know_is_newer() raises:
    """A layer kind, a mount source kind, a mode, a propagation, a protocol, a
    mount with more parts and a host port with more bytes than this build reads are
    each `Newer`. Catches a kind, a mode, a propagation or a protocol of a later
    build read as one this build knows, and an option this build does not read
    taken without it."""
    var row = _job_row(plain_job())
    var newer = DecodeError.newer()
    _check_row_with(row, 54, _one(_cat(_b(3), _text("/srv/a"))), newer, "layer kind 3")
    var image_source = _parts_with(0, _cat(_b(1), _text("/srv/a")))
    _check_row_with(row, 55, _mount_value(image_source), newer, "mount source kind 1")
    var kind3_source = _parts_with(0, _cat(_b(3), _text("/srv/a")))
    _check_row_with(row, 55, _mount_value(kind3_source), newer, "mount source kind 3")
    _check_row_with(row, 55, _mount_value(_parts_with(2, _b(3))), newer, "mode 3")
    _check_row_with(row, 55, _mount_value(_parts_with(5, _b(1))), newer, "propagation 1")
    var seven = _parts()
    seven.append(_b(0))
    _check_row_with(row, 55, _mount_value(seven), newer, "seven parts")
    _check_row_with(row, 56, _one(_b(0, 80, 0, 0, 1)), newer, "protocol 1")
    _check_row_with(row, 56, _one(_b(0, 80, 0, 0, 0, 0)), newer, "six bytes")


def test_a_malformed_value_is_refused_by_its_tag() raises:
    """An empty layer, a mount of too few parts, a sub_path or no_exec of a value no
    build writes, a part that is not one byte, a host port that is too short, text
    that is not UTF-8, and a list that ends inside an item each name their tag.
    Catches a malformed value read as something."""
    var row = _job_row(plain_job())
    var bad_layers = DecodeError.bad_value(54)
    var bad_mounts = DecodeError.bad_value(55)
    _check_row_with(row, 54, _one(List[UInt8]()), bad_layers, "an empty layer")
    _check_row_with(row, 54, _one(_b(0, 0xFF)), DecodeError.not_utf8(54), "a layer that is not UTF-8")
    _check_row_with(row, 54, _b(0, 0, 0, 9, 0), bad_layers, "a list that ends inside an item")
    var five = List[List[UInt8]]()
    for i in range(5):
        five.append(_parts()[i].copy())
    _check_row_with(row, 55, _mount_value(five), bad_mounts, "five parts")
    _check_row_with(row, 55, _one(_b(0, 0, 0, 9)), bad_mounts, "a mount that ends inside a part")
    _check_row_with(row, 55, _mount_value(_parts_with(0, List[UInt8]())), bad_mounts, "an empty source")
    _check_row_with(
        row, 55, _mount_value(_parts_with(1, _b(0xFF))), DecodeError.not_utf8(55), "a target that is not UTF-8"
    )
    _check_row_with(
        row, 55, _mount_value(_parts_with(2, _b(0, 0))), DecodeError.bad_length(55), "a mode of two bytes"
    )
    _check_row_with(
        row, 55, _mount_value(_parts_with(3, _cat(_b(2), _text("lib")))), bad_mounts, "a sub_path of kind 2"
    )
    _check_row_with(row, 55, _mount_value(_parts_with(4, _b(2))), bad_mounts, "no_exec 2")
    _check_row_with(
        row, 55, _mount_value(_parts_with(5, List[UInt8]())), DecodeError.bad_length(55), "no propagation byte"
    )
    _check_row_with(row, 56, _one(_b(0, 80, 0, 0)), DecodeError.bad_length(56), "four bytes of a port")
    _check_row_with(row, 57, _b(0xFF), DecodeError.not_utf8(57), "a code that is not UTF-8")
    _check_row_with(row, 58, _b(0xFF), DecodeError.not_utf8(58), "an input failure that is not UTF-8")


def test_an_empty_sub_path_and_an_absent_job_port_read_back_as_written() raises:
    """An empty sub_path is told from an absent one, and a job port of 0 (absent)
    is not read as a port: each reads back as written. Catches an empty sub_path
    told from an absent one wrongly, and a job port of 0 read as a port."""
    var job = full_job()
    job.spec.mounts[0].sub_path = Optional[String]("")
    job.spec.mounts[1].sub_path = None
    job.spec.host_ports[0].container_port = None
    var row = _job_row(job)
    assert_true(decode_job(row) == job, "reads back")
    var ports = _field_of(row, 56).value().copy()
    assert_true(List[UInt8](ports[4:9]) == _b(0x1B, 0x9E, 0, 0, 0), "the first host port")


def test_an_input_failure_is_read_only_beside_a_result() raises:
    """An input failure with no result reads as no result, and is kept through a
    rewrite all the same. Catches an input failure read without a result (it is a
    result field, read only beside the reason), or dropped on a rewrite."""
    var row = _with(_job_row(bare_job()), 58, _text("input-unreadable"))
    var job = decode_job(row)
    assert_false(Bool(job.result), "no result")
    assert_true(_is(_field_of(_job_row(job), 58), _text("input-unreadable")), "kept through a rewrite")


def test_the_rootfs_fields_are_pinned_byte_for_byte() raises:
    """The values of tags 54 to 58 are written out here with literal tags and bytes,
    independent of the codec. Catches a change to the bytes of tags 54 to 58: a
    tag's number, a kind, mode or option byte, the order of a mount's parts, the
    width of a host port, or the framing of a list."""
    var image = _cat(_b(1), _cat(_text("team/base@sha256:"), _text(_repeat("d", 64))))
    var sdk = _cat(_b(0), _text("/srv/trees/sdk"))
    var src = List[List[UInt8]]()
    src.append(_cat(_b(0), _text("/srv/trees/src")))
    src.append(_text("/work"))
    src.append(_b(2))
    src.append(_cat(_b(1), _text("lib")))
    src.append(_b(1))
    src.append(_b(0))
    var cache = List[List[UInt8]]()
    cache.append(_cat(_b(0), _text("/srv/cache")))
    cache.append(_text("/work/cache"))
    cache.append(_b(1))
    cache.append(List[UInt8]())
    cache.append(_b(0))
    cache.append(_b(0))
    var tags = List[Int]()
    var values = List[List[UInt8]]()
    tags.append(54)
    values.append(_two(image, sdk))
    tags.append(55)
    values.append(_two(_framed(src), _framed(cache)))
    tags.append(56)
    values.append(_two(_b(0x1B, 0x9E, 0x1C, 0x03, 0), _b(0x23, 0x28, 0x23, 0x28, 0)))
    tags.append(57)
    values.append(_text("input-not-allowed"))
    tags.append(58)
    values.append(_text("input-unreadable"))
    var row = _job_row(full_job())
    for i in range(len(tags)):
        assert_true(_is(_field_of(row, tags[i]), values[i]), "tag " + String(tags[i]))
        var rebuilt = _with(_job_row(plain_job()), tags[i], values[i])
        assert_true(_is(_field_of(rebuilt, tags[i]), values[i]), "rebuilt, tag " + String(tags[i]))
    var all_five = _job_row(plain_job())
    for i in range(len(tags)):
        var value = _field_of(_job_row(full_job()), tags[i]).value().copy()
        all_five = _with(all_five, tags[i], value)
    assert_true(decode_job(all_five) == full_job(), "the five tags read as the full job")


def _provider_layer(provider: String, reference: String) -> Layer:
    """A provider's layer, as a job names it."""
    return Layer.from_provider(provider, reference)


def _provider_mount(provider: String, reference: String, target: String) -> JobMount:
    """A mount of the provider `provider`'s `reference` at `target`, with no option
    set."""
    return JobMount(
        source=MountSource.from_provider(provider, reference),
        target=target,
        mode=MountMode.ReadOnly,
        sub_path=None,
        no_exec=False,
        propagation=Propagation.Private,
    )


def _provider_job(var layers: List[Layer], var mounts: List[JobMount]) -> JobRecord:
    """`plain_job` with `layers` and `mounts`."""
    var job = plain_job()
    job.spec.layers = layers^
    job.spec.mounts = mounts^
    return job^


def test_a_provider_layer_and_mount_read_back_as_written() raises:
    """A job with provider layers and mounts among host-path and image ones reads
    back as written, with a ref of 200 bytes (a list's length prefix would then not
    be UTF-8), one with non-ASCII letters, one that is empty and one with a NUL,
    which the first separator keeps whole. Catches a provider source written and
    not read back, a name and a ref run together or split in the wrong place, and a
    ref that does not survive its length."""
    var long = _repeat("r", 200)
    var layers = List[Layer]()
    layers.append(Layer.from_host_path("/srv/a"))
    layers.append(_provider_layer("tierstore", long))
    layers.append(_provider_layer("scratch-2", "café/中"))
    layers.append(_provider_layer("a", ""))
    layers.append(_provider_layer("b", _nul_text()))
    var mounts = List[JobMount]()
    mounts.append(_provider_mount("tierstore", long, "/data"))
    mounts.append(_provider_mount("scratch-2", "cache", "/data/cache"))
    var job = _provider_job(layers^, mounts^)
    job.spec.mounts[1].mode = MountMode.ReadWrite
    job.spec.mounts[1].sub_path = Optional[String]("lib")
    job.spec.mounts[1].no_exec = True
    assert_true(decode_job(_job_row(job)) == job, "reads back")


def test_a_provider_source_is_pinned_byte_for_byte() raises:
    """A layer is the kind byte 2, the name, a NUL and the ref; a mount is the six parts with
    that as the first. Catches a change to the bytes of a provider source: its kind
    byte, the byte between the name and the ref, or the place of a mount's
    source."""
    var layers = List[Layer]()
    layers.append(_provider_layer("tierstore", "toolchains/clang-18"))
    var mounts = List[JobMount]()
    mounts.append(_provider_mount("tierstore", "datasets/v3", "/data"))
    var row = _job_row(_provider_job(layers^, mounts^))
    var layer = _cat(_b(2), _cat(_text("tierstore"), _cat(_b(0), _text("toolchains/clang-18"))))
    assert_true(_is(_field_of(row, 54), _one(layer)), "the layer")
    var parts = List[List[UInt8]]()
    parts.append(_cat(_b(2), _cat(_text("tierstore"), _cat(_b(0), _text("datasets/v3")))))
    parts.append(_text("/data"))
    parts.append(_b(0))
    parts.append(List[UInt8]())
    parts.append(_b(0))
    parts.append(_b(0))
    assert_true(_is(_field_of(row, 55), _one(_framed(parts))), "the mount")


def test_a_malformed_provider_source_is_refused_by_its_tag() raises:
    """A provider source of no separator, an empty text of a kind and a source that
    is not text each name their tag. Catches a provider source of no separator read
    as one, an empty text of a kind read as one, and a source that is not text read
    as one."""
    var row = _job_row(plain_job())
    var bad_layers = DecodeError.bad_value(54)
    var bad_mounts = DecodeError.bad_value(55)
    _check_row_with(row, 54, _one(_cat(_b(2), _text("tierstore"))), bad_layers, "no separator")
    _check_row_with(row, 54, _one(_b(2)), bad_layers, "an empty provider")
    _check_row_with(
        row, 54, _one(_cat(_b(2), _cat(_text("a"), _b(0, 0xFF)))), DecodeError.not_utf8(54), "a ref that is not UTF-8"
    )
    _check_row_with(
        row,
        55,
        _mount_value(_parts_with(0, _cat(_b(2), _text("tierstore")))),
        bad_mounts,
        "a mount source without a separator",
    )
    _check_row_with(
        row,
        55,
        _mount_value(_parts_with(0, _cat(_b(2), _cat(_text("a"), _b(0, 0xFF))))),
        DecodeError.not_utf8(55),
        "a mount source that is not UTF-8",
    )


def _previous_build_reads(tag: UInt16, item: List[UInt8]) -> Optional[DecodeError]:
    """The error the build before the provider kind gave an item of the layers or
    the source part of a mount, its `layer_of` and `mount_of` as they were: the
    kind byte, the rest as text (a fault in it before the kind is looked at), and a
    kind that is not a host path or, for a layer, an image is a later build's.
    Nothing when it reads the item."""
    if len(item) == 0:
        return DecodeError.bad_value(tag)
    if not is_utf8(List[UInt8](item[1:])):
        return DecodeError.not_utf8(tag)
    var kind = item[0]
    if kind == 0 or (tag == 54 and kind == 1):
        return None
    return DecodeError.newer()


def test_a_build_before_the_provider_kind_reads_a_provider_row_as_newer() raises:
    """That build reads each item of the layers, and the source of each mount, as a
    kind and a text, and a kind it does not know is `Newer`, so the store answers
    the row as an unknown one instead of failing it as corrupt. The refs here are
    of every length around the 128 bytes at which a list's length prefix stops
    being UTF-8, and each is read as `Newer`. Catches a provider source a build from
    before kind 2 would not take for a later build's row."""
    var lengths = List[Int]()
    lengths.append(0)
    lengths.append(1)
    lengths.append(127)
    lengths.append(128)
    lengths.append(200)
    lengths.append(255)
    lengths.append(256)
    lengths.append(1024)
    for n in range(len(lengths)):
        var reference = _repeat("r", lengths[n])
        var layers = List[Layer]()
        layers.append(_provider_layer("tierstore", reference))
        var mounts = List[JobMount]()
        mounts.append(_provider_mount("tierstore", reference, "/data"))
        var row = _job_row(_provider_job(layers^, mounts^))
        var layer_items = items_of(54, _field_of(row, 54).value().copy())
        for i in range(len(layer_items)):
            var why = _previous_build_reads(54, layer_items[i])
            assert_true(Bool(why) and why.value() == DecodeError.newer(), "layer, ref of " + String(lengths[n]))
        var mount_items = items_of(55, _field_of(row, 55).value().copy())
        for i in range(len(mount_items)):
            var parts = items_of(55, mount_items[i])
            var why = _previous_build_reads(55, parts[0])
            assert_true(Bool(why) and why.value() == DecodeError.newer(), "mount, ref of " + String(lengths[n]))
    assert_false(Bool(_previous_build_reads(54, _cat(_b(0), _text("/srv/a")))), "a host path layer")
    assert_false(Bool(_previous_build_reads(54, _cat(_b(1), _text("img@sha256:x")))), "an image layer")
    assert_false(Bool(_previous_build_reads(55, _cat(_b(0), _text("/srv/a")))), "a host path mount")
    var image_mount = _previous_build_reads(55, _cat(_b(1), _text("/srv/a")))
    assert_true(Bool(image_mount) and image_mount.value() == DecodeError.newer(), "an image mount")
    var empty = _previous_build_reads(54, List[UInt8]())
    assert_true(Bool(empty) and empty.value() == DecodeError.bad_value(54), "an empty layer")
    var bad_text = _previous_build_reads(54, _b(0, 0xFF))
    assert_true(Bool(bad_text) and bad_text.value() == DecodeError.not_utf8(54), "a layer that is not UTF-8")


def test_a_job_without_a_provider_writes_no_provider_kind() raises:
    """A job with host-path and image sources only writes no kind 2 byte at the
    start of any layer or of a mount's source. Catches a row of a job with host-path
    and image sources only changing with the provider kind."""
    var row = _job_row(full_job())
    var layer_items = items_of(54, _field_of(row, 54).value().copy())
    for i in range(len(layer_items)):
        assert_true(layer_items[i][0] != 2, "a layer of kind 2")
    var mount_items = items_of(55, _field_of(row, 55).value().copy())
    for i in range(len(mount_items)):
        var parts = items_of(55, mount_items[i])
        assert_true(parts[0][0] != 2, "a mount source of kind 2")


def main() raises:
    test_every_rootfs_field_reads_back_as_written()
    test_a_job_without_the_fields_writes_the_row_it_wrote_before()
    test_a_row_from_before_the_fields_reads_with_none()
    test_a_job_without_an_image_is_written_with_the_second_format_byte()
    test_only_the_second_format_byte_may_lack_an_image()
    test_a_kind_value_or_option_this_build_does_not_know_is_newer()
    test_a_malformed_value_is_refused_by_its_tag()
    test_an_empty_sub_path_and_an_absent_job_port_read_back_as_written()
    test_an_input_failure_is_read_only_beside_a_result()
    test_the_rootfs_fields_are_pinned_byte_for_byte()
    test_a_provider_layer_and_mount_read_back_as_written()
    test_a_provider_source_is_pinned_byte_for_byte()
    test_a_malformed_provider_source_is_refused_by_its_tag()
    test_a_build_before_the_provider_kind_reads_a_provider_row_as_newer()
    test_a_job_without_a_provider_writes_no_provider_kind()
    print("test_codec_rootfs_fields: PASS")
