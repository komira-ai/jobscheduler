# =============================================================================
# test_logging.mojo: no secret of the network layer is in any text the flow
# writes, and the package writes no log line or print of its own.
#
# The port of crates/js-lease-server/tests/network_logging.rs. The Rust test
# installs the process's `log` sink and a `tracing` subscriber and reads what
# the HTTP client and the crate wrote. Mojo cannot capture komira's log
# output hermetically (it goes to stderr), so the capture half is two checks:
# the first runs the flow of the Rust test and reads every text the flow
# returns (each error, and the text of the mode, the contribution), the
# second reads the package's own sources (BUCK stages them as
# network_src/*.mojo) and fails on a use of `log` or `print` in code, so that
# there is no output of the package to capture.
# =============================================================================

from clock import ManualClock
from std.os import listdir
from std.os.path import isdir
from std.testing import assert_equal, assert_false, assert_true

from js_network.testing import (
    AUTH_KEY,
    CLIENT_SECRET,
    KEY_ROUTE,
    TEN_MINUTES_NS,
    TOKEN,
    ctx,
    host,
    mode_at,
    run_check,
    run_forget,
    run_prepare,
    tailscale_server_without,
)
from js_provider_lambdalabs import Reply

comptime ROOT = "network_src"


def _echo() -> String:
    return '{"message":"' + String(CLIENT_SECRET) + " " + String(TOKEN) + " " + String(AUTH_KEY) + '"}'


def test_the_secrets_are_in_no_text_the_flow_writes() raises:
    """The first key is minted, the second is refused with an echo of every
    secret, the check passes and the delete fails with an echo: no error, mode
    or contribution text holds the client secret, the token or the key, nor an
    authorization value; the flow did send the token as a bearer."""
    var name = host()
    var server = tailscale_server_without(name.as_str(), [String(KEY_ROUTE), "DELETE /api/v2/device/d1"])
    server.on(String(KEY_ROUTE), Reply.json(200, '{"id":"k1","key":"' + String(AUTH_KEY) + '"}'))
    server.on(String(KEY_ROUTE), Reply.json(400, _echo()))
    server.on("DELETE /api/v2/device/d1", Reply.json(500, _echo()))
    var mode = mode_at(server, ManualClock(UInt64(1_000_000_000)))
    var launch = ctx(name, UInt64(600) * UInt64(1_000_000_000))

    var shown = String("")
    var first = run_prepare(server, mode, launch)
    assert_false(Bool(first.error))
    shown += String(first.contribution.value()) + "\n"
    var second = run_prepare(server, mode, launch)
    assert_true(Bool(second.error))
    shown += String(second.error.value()) + "\n"
    assert_equal(String(second.error.value()), "network: key mint failed: refused with status 400")
    var checked = run_check(server, mode)
    assert_false(Bool(checked.error))
    var forgotten = run_forget(server, mode, name)
    assert_true(Bool(forgotten.error))
    shown += String(forgotten.error.value()) + "\n"
    assert_equal(String(forgotten.error.value()), "network: device delete failed: server error, status 500")
    shown += String(mode) + "\n"

    var seen = server.seen()
    assert_true(len(seen) >= 5, String(len(seen)) + " requests")
    var carried = 0
    for one in seen:
        var auth = one.header("authorization")
        if auth and auth.value() == "Bearer " + String(TOKEN):
            carried += 1
    assert_true(carried >= 4, String(carried) + " requests carried the token")

    for secret in [String(CLIENT_SECRET), String(TOKEN), String(AUTH_KEY)]:
        assert_true(shown.find(secret) < 0, secret + " is in:\n" + shown)
    assert_true(shown.find("Bearer ") < 0, "an authorization value is in:\n" + shown)
    assert_true(shown.find("***") >= 0, "the contribution prints its secret as ***")


def _code_lines(text: String) -> List[String]:
    """The lines of `text` that are code: not a comment, and not inside a
    triple-quoted docstring."""
    var out = List[String]()
    var inside = False
    for raw in text.split("\n"):
        var line = String(raw.strip())
        var quotes = 0
        var at = 0
        while True:
            var found = line.find('"""', at)
            if found < 0:
                break
            quotes += 1
            at = found + 3
        if inside:
            if quotes % 2 == 1:
                inside = False
            out.append(String(""))
            continue
        if quotes % 2 == 1:
            inside = True
            out.append(String(""))
            continue
        if quotes > 0 or line.startswith("#"):
            out.append(String(""))
        else:
            out.append(line)
    return out^


def violations(text: String) -> List[String]:
    """Every line of code in `text` that imports `log` or calls `print`, as
    `line:text` (line from 1)."""
    var found = List[String]()
    var lines = _code_lines(text)
    for i in range(len(lines)):
        var line = lines[i]
        if line.startswith("from log import") or line.startswith("import log") or line.find("print(") >= 0:
            found.append(String(i + 1) + ":" + line)
    return found^


def _sources(dir: String, prefix: String) raises -> List[String]:
    """Every `.mojo` file under `dir`, as its path below ROOT, in path order."""
    var names = listdir(dir)
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    var files = List[String]()
    for name in names:
        var path = dir + "/" + name
        if isdir(path):
            files.extend(_sources(path, prefix + name + "/"))
        elif name.endswith(".mojo"):
            files.append(prefix + name)
    return files^


def test_the_package_sources_call_no_log_or_print() raises:
    """No source of the package imports `log` or calls `print` in code, and the
    sources that talk to the network were read."""
    var files = _sources(ROOT, "")
    for guarded in ["tailscale_api.mojo", "http.mojo", "oauth.mojo", "tailscale.mojo"]:
        var read = False
        for file in files:
            if file == guarded:
                read = True
        assert_true(read, String(guarded) + " not read")
    var found = List[String]()
    for file in files:
        with open(ROOT + "/" + file, "r") as f:
            for hit in violations(f.read()):
                found.append(file + ":" + hit)
    assert_equal(len(found), 0, String("\n").join(found))


def test_a_log_import_or_a_print_in_code_is_found() raises:
    """The scan finds an import of `log` and a call of `print` in code, and not
    one in a comment, a docstring or a longer name."""
    var text = String(
        "from log import info\n"
        "def f():\n"
        "    print(1)\n"
        "# print(2)\n"
        'def g():\n    """print(3)\n    import log\n    """\n'
        "    return 1\n"
        "import log\n"
    )
    var got = violations(text)
    assert_equal(len(got), 3)
    assert_equal(got[0], "1:from log import info")
    assert_equal(got[1], "3:print(1)")
    assert_equal(got[2], "10:import log")


def main() raises:
    test_the_secrets_are_in_no_text_the_flow_writes()
    test_the_package_sources_call_no_log_or_print()
    test_a_log_import_or_a_print_in_code_is_found()
    print("test_logging: PASS")
