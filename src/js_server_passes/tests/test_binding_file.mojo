# =============================================================================
# test_binding_file.mojo: the bindings kept in a file beside the state file:
# what is written reads back as the same bindings, a taint and a cordon
# survive the file, text that needs escaping is written escaped, the keys the
# build does not know are ignored, every way a file can be wrong is refused
# with a reason that repeats nothing of the entry, and the file is read and
# replaced on disk.
#
# The port of crates/js-lease-server/src/agent_state_unit_tests.rs: the tests
# bindings_survive_the_file, a_taint_survives_the_file,
# a_taint_without_a_reason_is_refused, unknown_keys_are_ignored,
# a_file_that_cannot_be_read_as_written_is_refused and
# a_taint_commit_over_a_file_writes_nothing.
#
# Differences from the Rust tests: the file is written without an owner-only
# mode and read without a check of its owner and mode (see binding_file), so
# a_stale_temporary_file_does_not_decide_the_mode is not ported; the tests of
# the cordon end, the escaping, non-ASCII text, `load` and `replace` on disk
# are added, since the Mojo file is written by hand.
#
# Catches a binding that comes back as another credential or without its
# instance, a file that carries the secret itself, a taint that loads as no
# taint or a taint a host did not have, a cordon end lost by the file, text
# that breaks out of its string, a non-ASCII character written as other bytes,
# a reader that refuses a file for a key it does not know or takes any TOML for
# its own, a file that loads as a smaller set of bindings, and a failed read or
# write that is taken for success.
# =============================================================================

from std.os.path import exists
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.os.path import realpath
from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding
from js_registry.credential import Credential
from js_registry.ordered import OrderedMap
from js_server_passes.binding_file import load, parse, render, replace
from js_server_passes.binding_store import BindingStore
from js_types import HostId
from js_wire import InstanceIdentity, Taint
from clock import ManualClock
from js_server_passes.testing_rig import Under

comptime _CREDENTIAL = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _bound(token: String, provider: Optional[String] = None, instance_id: Optional[String] = None) -> Binding:
    """A binding to `token`, with the instance when both are given."""
    var instance = Optional[InstanceIdentity]()
    if provider and instance_id:
        instance = Optional[InstanceIdentity](InstanceIdentity(provider.value().copy(), instance_id.value().copy()))
    return Binding(Credential.of_token(token), instance^)


def _taint(run_id: Optional[String], check: Optional[String]) -> Optional[Taint]:
    return Optional[Taint](Taint(String("residue"), run_id.copy(), check.copy()))


def _entry(id: String, credential: String, extra: String) -> String:
    return "version = 1\n[[host]]\nid = \"" + id + "\"\ncredential = \"" + credential + "\"\n" + extra


def _same(a: OrderedMap[HostId, Binding], b: OrderedMap[HostId, Binding]) raises:
    """Asserts that both maps hold the same hosts with equal bindings."""
    assert_equal(len(a), len(b))
    for i in range(len(a)):
        assert_true(a.key_at(i) == b.key_at(i), "the same host")
        assert_true(a.value_at(i) == b.value_at(i), "the same binding")


def _refusal(text: String) raises -> String:
    """The reason `parse` gives for `text`, which it must refuse."""
    try:
        _ = parse(text)
    except e:
        return e.message.copy()
    raise Error("the file was accepted")


def test_bindings_survive_the_file() raises:
    """What is written reads back as the same bindings, with and without an
    instance, and the text holds a digest and no token; a file of no host is no
    bindings."""
    var bindings = OrderedMap[HostId, Binding]()
    bindings.insert(_host("a"), _bound("token-a"))
    bindings.insert(_host("b"), _bound("token-b", Optional[String]("aws"), Optional[String]("i-0abc")))
    var text = render(bindings)
    _same(parse(text), bindings)
    assert_true("version = 1" in text, text)
    assert_true("token-a" not in text, text)
    assert_true("token-b" not in text, text)
    assert_true('instance_provider = "aws"' in text, text)
    assert_true('instance_id = "i-0abc"' in text, text)
    assert_equal(len(parse("version = 1\n")), 0)


def test_a_taint_survives_the_file() raises:
    """A taint, with and without its run and check, reads back as written, a
    host without one reads back without, and so does a cordon's end."""
    var bindings = OrderedMap[HostId, Binding]()
    bindings.insert(_host("a"), _bound("t").with_taint(_taint(None, None)))
    bindings.insert(
        _host("b"),
        _bound("t").with_taint(_taint(Optional[String]("run-1-1"), Optional[String]("tmp"))).with_cordon(Optional[UInt64](1_760_000_000_000)),
    )
    bindings.insert(_host("c"), _bound("t"))
    var text = render(bindings)
    _same(parse(text), bindings)
    assert_equal(text.count("taint_reason"), 2)
    assert_true('taint_run_id = "run-1-1"' in text, text)
    assert_true('taint_check = "tmp"' in text, text)
    assert_true("cordon_until_ms = 1760000000000" in text, text)
    assert_equal(text.count("cordon_until_ms"), 1)


def test_text_that_needs_escaping_survives_the_file() raises:
    """A quote, a backslash, a newline, a return, a tab and the control
    characters are written escaped and read back as they were."""
    var odd = String('a"b\\c\nd\re\tf') + chr(1) + "g" + chr(0x7F) + "h"
    var bindings = OrderedMap[HostId, Binding]()
    bindings.insert(_host("a"), _bound("t").with_taint(_taint(None, Optional[String](odd.copy()))))
    var text = render(bindings)
    assert_true('\\"' in text, text)
    assert_true("\\\\" in text, text)
    assert_true("\\n" in text, text)
    assert_true("\\r" in text, text)
    assert_true("\\t" in text, text)
    assert_true("\\u0001" in text, text)
    assert_true("\\u007f" in text, text)
    var read = parse(text)
    assert_equal(len(read), 1)
    assert_true(read.value_at(0).taint().value().check.value() == odd, "the text is read back whole")


def test_non_ascii_text_survives_the_file_byte_for_byte() raises:
    """A taint's reason, run and check and an instance that hold an accented
    Latin letter and a CJK character are written as their own UTF-8 bytes and
    read back as the same strings."""
    var reason = String("r\u00e9sidue \u6b8b\u7559")
    var run_id = String("run-\u00e9-\u6b8b")
    var check = String("tmp/\u00e9\u6b8b")
    var bound = _bound("t", Optional[String]("fournisseur-\u00e9"), Optional[String]("i-\u6b8b"))
    var taint = Optional[Taint](Taint(reason.copy(), Optional[String](run_id.copy()), Optional[String](check.copy())))
    var bindings = OrderedMap[HostId, Binding]()
    bindings.insert(_host("a"), bound^.with_taint(taint^))
    var text = render(bindings)
    assert_true('taint_reason = "' + reason + '"' in text, text)
    assert_true('taint_run_id = "' + run_id + '"' in text, text)
    assert_true('taint_check = "' + check + '"' in text, text)
    assert_true('instance_provider = "fournisseur-\u00e9"' in text, text)
    assert_true('instance_id = "i-\u6b8b"' in text, text)
    var read = parse(text)
    _same(read, bindings)
    var held = read.value_at(0).taint().value().copy()
    assert_equal(held.reason, reason)
    assert_equal(held.run_id.value(), run_id)
    assert_equal(held.check.value(), check)


def test_a_taint_without_a_reason_is_refused() raises:
    """A run or a check of a taint with no reason is a file that cannot be read
    as written, and it is not a taint of no reason."""
    var extras = List[String]()
    extras.append('taint_run_id = "r"\n')
    extras.append('taint_check = "c"\n')
    for extra in extras:
        var reason = _refusal(_entry("a", _CREDENTIAL, extra))
        assert_true("taint" in reason, reason)


def test_a_cordon_end_below_zero_is_refused() raises:
    """A negative cordon end is not a file this build wrote."""
    var reason = _refusal(_entry("a", _CREDENTIAL, "cordon_until_ms = -1\n"))
    assert_equal(reason, "cordon_until_ms is negative")


def test_unknown_keys_are_ignored() raises:
    """A later version's keys, at the top and in an entry, are ignored whatever
    the version number says, and a file with no version at all is refused as not
    this file."""
    var text = String("version = 9\nfuture = true\n[[host]]\nid = \"a\"\ncredential = \"") + _CREDENTIAL + '"\nnote = "x"\n'
    assert_equal(len(parse(text)), 1)
    var unversioned = String('[[host]]\nid = "a"\ncredential = "') + _CREDENTIAL + '"\n'
    _ = _refusal(unversioned)


def test_a_file_that_cannot_be_read_as_written_is_refused() raises:
    """Every way a file can be wrong is refused with a reason that names the
    fault and repeats nothing of the entry: text that is not TOML, a bad host
    id, a credential that is not a digest, half an instance and a host listed
    twice."""
    var twice = _entry("a", _CREDENTIAL, "") + '[[host]]\nid = "a"\ncredential = "' + _CREDENTIAL + '"\n'
    var texts = List[String]()
    var names = List[String]()
    texts.append("version = [")
    names.append("")
    texts.append(_entry("Bad Id", _CREDENTIAL, ""))
    names.append("host id")
    texts.append(_entry("a", "abc", ""))
    names.append("credential")
    texts.append(_entry("a", _CREDENTIAL, 'instance_id = "i"\n'))
    names.append("instance")
    texts.append(_entry("a", _CREDENTIAL, 'instance_provider = "aws"\n'))
    names.append("instance")
    texts.append(twice)
    names.append("twice")
    for i in range(len(texts)):
        var reason = _refusal(texts[i])
        assert_true(names[i] in reason, names[i] + ": " + reason)
        assert_true("Bad Id" not in reason, reason)
        assert_true(_CREDENTIAL not in reason, reason)
    assert_equal(
        len(parse(_entry("a", _CREDENTIAL, 'instance_provider = "aws"\ninstance_id = "i"\n'))), 1
    )


def test_a_file_on_disk_is_replaced_whole_and_read_back() raises:
    """`replace` writes the text to the path and `load` reads the bindings back;
    a path with no file holds no bindings; a file that is not a valid agent state
    file is refused naming the path, and so is a path that is not a file."""
    var dir = realpath(mkdtemp())
    var path = dir + "/bindings"
    assert_equal(len(load(path)), 0)
    var bindings = OrderedMap[HostId, Binding]()
    bindings.insert(_host("a"), _bound("token-a"))
    replace(path, render(bindings))
    assert_true(exists(path), "the file is there")
    _same(load(path), bindings)
    bindings.insert(_host("b"), _bound("token-b"))
    replace(path, render(bindings))
    _same(load(path), bindings)

    var broken = dir + "/broken"
    replace(broken, "version = [")
    var said = String()
    try:
        _ = load(broken)
    except e:
        said = e.message.copy()
    assert_true(said.startswith(broken + " is not a valid agent state file: "), said)

    var unread = String()
    try:
        _ = load(dir)
    except e:
        unread = e.message.copy()
    assert_true(unread.startswith(dir + ": "), unread)

    var unwritten = String()
    try:
        replace(dir + "/missing/bindings", "version = 1\n")
    except e:
        unwritten = e.message.copy()
    assert_true(unwritten.byte_length() > 0, "the write is refused")
    assert_false(exists(dir + "/missing"))


def test_a_taint_commit_over_a_file_writes_nothing() raises:
    """A taint commit over a file writes nothing and succeeds: the file is saved
    after the registry takes the change, and no other server shares it."""
    var dir = realpath(mkdtemp())
    var path = dir + "/taint.agents"
    var store = BindingStore[Under, ManualClock](path, OrderedMap[HostId, Binding](), ManualClock())
    var change = store.change(_host("a"), _bound("token-a"))
    assert_equal(len(change.writes), 0)
    var revision = store.commit_taint(change, None)
    assert_false(Bool(revision))
    assert_false(exists(path))
    assert_false(Bool(store.stored(_host("a"))), "a file holds no stored binding to read")
    store.applied(change, None)
    assert_equal(len(store.written.bindings), 0)


def main() raises:
    test_bindings_survive_the_file()
    test_a_taint_survives_the_file()
    test_text_that_needs_escaping_survives_the_file()
    test_non_ascii_text_survives_the_file_byte_for_byte()
    test_a_taint_without_a_reason_is_refused()
    test_a_cordon_end_below_zero_is_refused()
    test_unknown_keys_are_ignored()
    test_a_file_that_cannot_be_read_as_written_is_refused()
    test_a_file_on_disk_is_replaced_whole_and_read_back()
    test_a_taint_commit_over_a_file_writes_nothing()
    print("test_binding_file: PASS")
