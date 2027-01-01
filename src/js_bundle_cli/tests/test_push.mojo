# =============================================================================
# test_push.mojo: `js-bundle push` against a registry in this process: what it
# prints, what the registry then holds, that the same bundle again changes
# nothing, that a held tag is refused, and every flag it refuses before
# anything is sent.
#
# The port of crates/js-bundle-cli/tests/push.rs (5 tests), every assertion
# kept, run in process over `run_with` and `FakeServices`, whose registry is
# komira's `FakeOciRegistry` (it replaces the Rust test's loopback server, so no
# socket is opened: the connect-time address guard and the plain-http dial are
# held by the tests of src/js_oci). The registry's name carries a port the
# fake never listens on; the plain-http entry needs one written.
#
# The stdin half of the password test cannot feed a child's standard input, so
# it asserts that `--password-file /dev/stdin` asks the services for the file
# `/dev/stdin` untouched and takes its text as the password; the real read of
# standard input is the same `read_text` call as for any file.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from http_core.codec.types import HTTP_METHOD_POST, HTTP_METHOD_PUT
from oci import FakeOciRegistry

from js_bundle_cli.testing import (
    REGISTRY_HOST,
    FakeServices,
    Scratch,
    blob_path,
    fs_write,
    fs_write_bytes,
    json_string,
    packed,
    run_fake,
    words,
)

comptime _REPO = "team/bundle"


def _services() -> FakeServices:
    var services = FakeServices()
    services.serve(FakeOciRegistry(String(REGISTRY_HOST)))
    return services^


def _push_args(layout: String, tag: String, extra: List[String]) -> List[String]:
    """`js-bundle push <layout> --to <host>/team/bundle:<tag> --plain-http` and `extra`."""
    var args = words("push", layout, "--to", String(REGISTRY_HOST) + "/team/bundle:" + tag, "--plain-http")
    args.extend(extra.copy())
    return args^


def _calls(services: FakeServices) -> Int:
    return services.registry.value().call_count()


def test_push_puts_the_bundle_under_its_tag_and_a_second_push_changes_nothing() raises:
    """The first push prints `pushed <host>/team/bundle:1@<digest>` (stderr
    empty); the registry then names the manifest under the tag and under its
    digest and holds the config and the layer blob; a second push says
    `unchanged` and sends no upload (no POST, no PUT)."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var services = _services()
    var first = run_fake(_push_args(made.layout, "1", List[String]()), services)
    assert_equal(first.status, 0, first.err)
    var reference = String(REGISTRY_HOST) + "/team/bundle:1@" + made.digest
    assert_equal(first.out, "pushed " + reference + "\n")
    assert_equal(first.err, "")
    assert_equal(services.registry.value().tag_digest(_REPO, "1"), made.digest)
    assert_true(services.registry.value().has_manifest(_REPO, made.digest))
    var manifest = blob_path(made.layout, made.digest)
    var config = json_string(manifest, "/config/digest")
    var layer = json_string(manifest, "/layers/0/digest")
    assert_true(services.registry.value().has_blob(_REPO, config))
    assert_true(services.registry.value().has_blob(_REPO, layer))
    assert_equal(len(services.opened_hosts), 1)
    assert_equal(services.opened_hosts[0], String(REGISTRY_HOST))
    assert_true(services.opened_plain[0])

    var posts = services.registry.value().count_calls(HTTP_METHOD_POST, "")
    var puts = services.registry.value().count_calls(HTTP_METHOD_PUT, "")
    var before = _calls(services)
    var again = run_fake(_push_args(made.layout, "1", List[String]()), services)
    assert_equal(again.status, 0, again.err)
    assert_equal(again.out, "unchanged " + reference + "\n")
    assert_true(_calls(services) > before, "the second push looked the tag up")
    assert_equal(services.registry.value().count_calls(HTTP_METHOD_POST, ""), posts)
    assert_equal(services.registry.value().count_calls(HTTP_METHOD_PUT, ""), puts)
    work.remove()


def test_push_of_another_bundle_under_a_held_tag_is_refused() raises:
    """A different bundle under a tag that names one exits 1, prints nothing,
    names both digests on stderr word for word, and leaves the tag as it was."""
    var work = Scratch()
    var first = packed(work, "first", "one")
    var second = packed(work, "second", "two")
    var services = _services()
    var pushed = run_fake(_push_args(first.layout, "1", List[String]()), services)
    assert_equal(pushed.status, 0, pushed.err)
    var refused = run_fake(_push_args(second.layout, "1", List[String]()), services)
    assert_equal(refused.status, 1)
    assert_equal(refused.out, "")
    assert_equal(
        refused.err,
        "js-bundle: the tag 1 names "
        + first.digest
        + ", not "
        + second.digest
        + ": a tag is never moved to another manifest; publish under a new tag\n",
    )
    assert_equal(services.registry.value().tag_digest(_REPO, "1"), first.digest)
    assert_false(services.registry.value().has_manifest(_REPO, second.digest))
    work.remove()


def test_the_password_comes_from_a_file_or_standard_input_without_its_line_end() raises:
    """A password file holding `s3cret` and a carriage return and line feed is
    taken; so is `/dev/stdin` answering `s3cret` and a line feed, which the
    services are asked for by that exact path: one line end is dropped, and a
    password that kept it would be refused as holding a control character."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var file = work.join("password")
    fs_write(file, "s3cret\r\n")
    var services = _services()
    var from_file = run_fake(
        _push_args(made.layout, "1", words("--user", "pusher", "--password-file", file)), services
    )
    assert_equal(from_file.status, 0, from_file.err)

    services.answer("/dev/stdin", "s3cret\n")
    var from_stdin = run_fake(
        _push_args(made.layout, "2", words("--user", "pusher", "--password-file", "/dev/stdin")), services
    )
    assert_equal(from_stdin.status, 0, from_stdin.err)
    assert_true(from_stdin.out.startswith("pushed "), from_stdin.out)
    var log = services.read_log()
    assert_equal(log[len(log) - 1], "/dev/stdin")
    work.remove()


def _to_args(layout: String, to: String) -> List[String]:
    return words("push", layout, "--to", to, "--plain-http")


def _with_file(layout: String, file: String) -> List[String]:
    var args = _to_args(layout, String(REGISTRY_HOST) + "/team/bundle:1")
    args.extend(words("--user", "u", "--password-file", file))
    return args^


def test_push_refuses_bad_flags_before_it_sends_anything() raises:
    """Seven flags `push` refuses exit 1 with exactly `js-bundle: <reason>` on
    stderr and the registry is never asked: a `--to` with no tag, a name with no
    registry or tag, a tag the distribution spec does not allow, a name that is
    no registry reference, a password file that is missing, not text or holds a
    control character; `--user` without `--password-file` is a usage error."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var services = _services()
    var not_text = work.join("not-text")
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFE)
    fs_write_bytes(not_text, bytes)
    var control = work.join("control")
    fs_write(control, "a" + chr(7) + "b\n")
    var missing = work.join("missing")
    var host = String(REGISTRY_HOST)

    var args = List[List[String]]()
    var reasons = List[String]()
    args.append(_to_args(made.layout, host + "/team/bundle"))
    reasons.append('--to "' + host + '/team/bundle" is not REGISTRY/REPOSITORY:TAG')
    args.append(_to_args(made.layout, "bundle"))
    reasons.append('--to "bundle" is not REGISTRY/REPOSITORY:TAG')
    args.append(_to_args(made.layout, host + "/team/bundle:-1"))
    reasons.append(
        '"-1" is not a tag: ASCII letters, digits, `_`, `.` and `-`, not starting with `.` or `-`, at most 128 characters'
    )
    args.append(_to_args(made.layout, "bundle:1"))
    reasons.append('"bundle" is not a well formed registry reference')
    args.append(_with_file(made.layout, missing))
    reasons.append(missing + ": No such file or directory (os error 2)")
    args.append(_with_file(made.layout, not_text))
    reasons.append(not_text + ": the password file is not UTF-8 text")
    args.append(_with_file(made.layout, control))
    reasons.append("registry credentials: the password is empty or holds a control character")
    for k in range(len(args)):
        var refused = run_fake(args[k], services)
        assert_equal(refused.status, 1, reasons[k])
        assert_equal(refused.err, "js-bundle: " + reasons[k] + "\n")

    var usage = run_fake(
        words("push", made.layout, "--to", "127.0.0.1:1/team/bundle:1", "--user", "u"), services
    )
    assert_equal(usage.status, 2, usage.err)
    assert_true(usage.err.find("--password-file").or_else(-1) >= 0, usage.err)
    assert_equal(_calls(services), 0)
    work.remove()


def test_push_without_plain_http_does_not_reach_a_registry_on_loopback() raises:
    """Without `--plain-http` the registry on the loopback address is refused
    before any request: exit 1 and exactly `js-bundle: 127.0.0.1 resolves to
    127.0.0.1, a loopback address`."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var services = _services()
    var args = words("push", made.layout, "--to", String(REGISTRY_HOST) + "/team/bundle:1")
    var refused = run_fake(args, services)
    assert_equal(refused.status, 1)
    assert_equal(refused.err, "js-bundle: 127.0.0.1 resolves to 127.0.0.1, a loopback address\n")
    assert_equal(_calls(services), 0)
    work.remove()


def test_plain_http_is_dialled_only_for_a_loopback_literal_with_a_port() raises:
    """`--plain-http` on a registry that is not a loopback IP literal with a named port (a host name, or an address
    with no port) opens an https transport, so credentials never travel over plain http; with the port it opens plain."""
    var work = Scratch()
    var made = packed(work, "layout", "one")
    var file = work.join("password")
    fs_write(file, "s3cret\n")
    var targets = words("ghcr.io/team/bundle:1", "127.0.0.1/team/bundle:1", "127.0.0.1:5000/team/bundle:1")
    var plain = List[Bool]()
    plain.append(False)
    plain.append(False)
    plain.append(True)
    for k in range(len(targets)):
        var services = _services()
        var args = words("push", made.layout, "--to", targets[k], "--plain-http")
        args.extend(words("--user", "u", "--password-file", file))
        _ = run_fake(args, services)
        assert_equal(len(services.opened_plain), 1, targets[k])
        assert_equal(services.opened_plain[0], plain[k], targets[k])
    work.remove()


def main() raises:
    test_plain_http_is_dialled_only_for_a_loopback_literal_with_a_port()
    test_push_puts_the_bundle_under_its_tag_and_a_second_push_changes_nothing()
    test_push_of_another_bundle_under_a_held_tag_is_refused()
    test_the_password_comes_from_a_file_or_standard_input_without_its_line_end()
    test_push_refuses_bad_flags_before_it_sends_anything()
    test_push_without_plain_http_does_not_reach_a_registry_on_loopback()
    print("test_push: PASS")
