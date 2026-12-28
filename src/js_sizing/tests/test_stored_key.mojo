# =============================================================================
# test_stored_key.mojo: the stored form of a key and the record format it is
# written in (the varint, the flag, the text).
#
# The ported tests of crates/js-sizing/src/tests/stored.rs whose subject is the
# key: `a_stored_key_round_trips` and
# `a_stored_key_that_is_not_exactly_one_record_does_not_decode`. The tests of
# the stored class, memory checks, tail spans and run curves of that file are
# ported with the modules they test.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Cfg,
    Instance,
    Key,
    PlatformClass,
    Shape,
)


def _varint(value: UInt64) -> List[UInt8]:
    """The unsigned LEB128 varint of `value`, as the stored forms write it."""
    var out = List[UInt8]()
    var rest = value
    while rest >= 0x80:
        out.append(UInt8(rest & 0x7F) | 0x80)
        rest >>= 7
    out.append(UInt8(rest))
    return out^


def _b(*values: UInt8) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _cat(*parts: List[UInt8]) -> List[UInt8]:
    """The parts one after the other."""
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _text(text: List[UInt8]) -> List[UInt8]:
    """A text as the stored forms write it: its length and its bytes."""
    return _cat(_varint(UInt64(len(text))), text)


def _ascii(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _repeat(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _key_bytes(instance: List[UInt8], basis: UInt8, shape: UInt64, cfg_flag: UInt8, cfg_hash: UInt64) -> List[UInt8]:
    """A stored key's bytes from its parts as they are written, so a test can
    write what no key encodes to."""
    return _cat(
        _b(1),
        _text(instance),
        _text(_ascii("linux-x86_64")),
        _b(basis),
        _varint(shape),
        _b(cfg_flag),
        _varint(cfg_hash),
    )


def _plain_key(basis: Basis, cfg: Optional[Cfg]) -> Key:
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), cfg)


def _decodes_to(bytes: List[UInt8], key: Key) -> Bool:
    var decoded = Key.decode(bytes)
    return Bool(decoded) and decoded.value() == key


def _is_refused(bytes: List[UInt8]) -> Bool:
    return not Key.decode(bytes)


def test_a_stored_key_round_trips() raises:
    var keys = List[Key]()
    keys.append(_plain_key(Basis.Cgroup, None))
    keys.append(_plain_key(Basis.Cgroup, Cfg(0)))
    keys.append(_plain_key(Basis.MacFootprint, Cfg(UInt64(18446744073709551615))))
    keys.append(
        Key(
            Instance("kbf-\u00e9"),
            PlatformClass(""),
            Basis.MacFootprint,
            Shape(UInt64(18446744073709551615)),
            None,
        )
    )
    for i in range(len(keys)):
        var bytes = keys[i].encode()
        assert_equal(bytes, keys[i].encode())
        assert_true(_decodes_to(bytes, keys[i]))
    var written = _key_bytes(_ascii("main"), 0, 7, 0, 0)
    assert_true(_decodes_to(written, _plain_key(Basis.Cgroup, None)))
    var with_cfg = _key_bytes(_ascii("main"), 1, 7, 1, 3)
    assert_true(_decodes_to(with_cfg, _plain_key(Basis.MacFootprint, Cfg(3))))


def test_a_stored_key_that_is_not_exactly_one_record_does_not_decode() raises:
    var bytes = _key_bytes(_ascii("main"), 0, 7, 1, 3)
    assert_false(_is_refused(bytes))
    assert_true(_is_refused(List[UInt8]()))
    for length in range(len(bytes)):
        var cut = List[UInt8]()
        for i in range(length):
            cut.append(bytes[i])
        assert_true(_is_refused(cut))
    assert_true(_is_refused(_cat(bytes, _b(0))))
    var later = bytes.copy()
    later[0] = 2
    assert_true(_is_refused(later))
    assert_true(_is_refused(_key_bytes(_b(0xFF, 0xFE), 0, 7, 0, 0)))
    assert_true(_is_refused(_key_bytes(_repeat(UInt8(ord("a")), 4097), 0, 7, 0, 0)))
    assert_false(_is_refused(_key_bytes(_repeat(UInt8(ord("a")), 4096), 0, 7, 0, 0)))
    # A basis of 2 and a configuration hash with no configuration are not what
    # a key encodes to.
    assert_true(_is_refused(_key_bytes(_ascii("main"), 2, 7, 0, 0)))
    assert_true(_is_refused(_key_bytes(_ascii("main"), 0, 7, 0, 3)))
    # The shape 7 as two bytes, then as eleven bytes that all carry on, then
    # past 64 bits.
    var two = _cat(
        _b(1), _text(_ascii("m")), _text(List[UInt8]()), _b(0, 0x87, 0x00, 0, 0)
    )
    assert_true(_is_refused(two))
    var eleven = _cat(
        _b(1),
        _text(_ascii("m")),
        _text(List[UInt8]()),
        _b(0),
        _repeat(0x80, 11),
        _b(0, 0),
    )
    assert_true(_is_refused(eleven))
    var past = _cat(
        _b(1),
        _text(_ascii("m")),
        _text(List[UInt8]()),
        _b(0),
        _repeat(0xFF, 9),
        _b(0x7F, 0, 0),
    )
    assert_true(_is_refused(past))
    var most = _cat(
        _b(1),
        _text(_ascii("m")),
        _text(List[UInt8]()),
        _b(0),
        _repeat(0xFF, 9),
        _b(0x01, 0, 0),
    )
    var decoded = Key.decode(most)
    assert_true(Bool(decoded))
    assert_equal(decoded.value().shape().value, UInt64(18446744073709551615))


def main() raises:
    test_a_stored_key_round_trips()
    test_a_stored_key_that_is_not_exactly_one_record_does_not_decode()
    print("test_stored_key: PASS")
