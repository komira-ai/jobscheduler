# =============================================================================
# test_job_expiry_silence.mojo: the server's `silence_limit` (`[server]` of the
# configuration file): its default, what the file sets, and the values it
# refuses.
#
# The port of crates/js-lease-server/src/job_expiry_silence_tests.rs, with
# these differences:
# - `DEFAULT_SILENCE_LIMIT` and `JobLimits::DEFAULT` of js-lease-server are in
#   js_server_passes, which depends on this package; the default is asserted
#   against this package's own `DEFAULT_SILENCE_LIMIT_MS` and
#   `JobLimits.default()`.
# - The files are in memory, as in test_config_values.mojo.
# - Mojo has no `with_silence_limit` builder: the pool's limits of the first
#   test are `JobLimits.default()` with the field `silence_limit_ms` set, and
#   the builder of the third test is the same assignment on the limits of a
#   configuration read from flags; the limits are compared field by field.
# - Limits are in milliseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_config.config import JobLimits, ServerConfig
from js_config.config_file import load_config_file
from js_config.from_flags import config_from_flags, refuse_before_config
from js_config.flags import read_flags
from js_config.numbers import DEFAULT_SILENCE_LIMIT_MS
from js_config.refusal import BadValue
from js_config.secret import SecretFiles

comptime PATH = "/etc/js/js.toml"
comptime CLIENT_TOKEN = "/etc/js/client-token"
comptime TOKEN = "abcdefghijklmnopqrstuvwxyz012345"
comptime RANGE = "server.silence_limit: must be from 10m to 7d"
comptime DURATION = "server.silence_limit: must be a positive duration such as 600s, 10m or 1h"
comptime HOUR_MS: UInt64 = 3600000


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files served from memory: a path and its text each."""

    var paths: List[String]
    var texts: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.texts = List[String]()

    def add(mut self, path: String, text: String):
        """Serves `text` at `path`."""
        self.paths.append(path.copy())
        self.texts.append(text.copy())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                var out = List[UInt8]()
                for b in self.texts[i].as_bytes():
                    out.append(b)
                return out^
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.texts[i].copy()
        raise BadValue("No such file or directory (os error 2)")


def _file(server_lines: String) -> String:
    """A whole file: `[server]` with `server_lines` and one joined pool."""
    return (
        String(
            '[server]\nstate_file = "/var/js/state"\nboot ='
            ' "initialise"\nclient_token_file ='
            ' "/etc/js/client-token"\nagent_listen = "127.0.0.2:7301"\n'
        )
        + server_lines
        + '\n[[pool]]\nkind = "joined"\nname = "hosts"\nclass ='
        ' "whole-node"\nexec = "none"\nmax_machines = 6\nshape = {'
        ' cpu_millis = 8000, memory_bytes = 17179869184 }\ncapabilities = {'
        ' arch = "x86_64" }\n'
    )


def _files(text: String) -> MemoryFiles:
    var files = MemoryFiles()
    files.add(PATH, text)
    files.add(CLIENT_TOKEN, String(TOKEN) + "\n")
    return files^


def _config_of_file(server_lines: String) raises -> ServerConfig:
    var files = _files(_file(server_lines))
    return load_config_file(PATH, files)


def _config_of_flags() raises -> ServerConfig:
    var files = MemoryFiles()
    files.add("/p/tok", String(TOKEN) + "\n")
    files.add(
        "/p/pool.toml",
        'name = "burst"\nclass = "burst-host"\nmax_machines = 2\n'
        + "\n[shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n\n"
        + '[capabilities]\narch = "x86_64"\n',
    )
    var flags = read_flags(
        [
            "--state-file",
            "/var/js/state",
            "--boot",
            "initialise",
            "--token-file",
            "/p/tok",
            "--agent-pool-config",
            "/p/pool.toml",
        ],
        String("0.1.0"),
    )
    refuse_before_config(flags)
    return config_from_flags(flags, files)


def _limit_of(lines: String) raises -> UInt64:
    """The silence limit, in milliseconds, a file with the `[server]` lines
    `lines` gives the job pass."""
    return _config_of_file(lines).agents.job_limits.silence_limit_ms


def _refusal_of(lines: String) -> String:
    """The refusal of a file with the `[server]` lines `lines`; `accepted`
    when it loads."""
    var files = _files(_file(lines))
    try:
        _ = load_config_file(PATH, files)
    except e:
        return String(e)
    return String("accepted")


def _assert_same_but_silence(got: JobLimits, want: JobLimits) raises:
    assert_equal(got.max_queue_wait_ms, want.max_queue_wait_ms)
    assert_equal(got.start_timeout_ms, want.start_timeout_ms)
    assert_equal(got.capacity_requeues, want.capacity_requeues)
    assert_equal(got.capacity_refusal_bar_ms, want.capacity_refusal_bar_ms)
    assert_equal(got.silence_limit_ms, want.silence_limit_ms)
    assert_equal(got.orphan_after_ms, want.orphan_after_ms)


def test_the_silence_limit_is_30_minutes_unless_the_file_sets_it() raises:
    assert_equal(DEFAULT_SILENCE_LIMIT_MS, UInt64(30 * 60 * 1000))
    assert_equal(JobLimits.default().silence_limit_ms, DEFAULT_SILENCE_LIMIT_MS)
    var flags = _config_of_flags()
    assert_equal(flags.agents.job_limits.silence_limit_ms, DEFAULT_SILENCE_LIMIT_MS)
    assert_equal(_limit_of(""), DEFAULT_SILENCE_LIMIT_MS)
    assert_equal(_limit_of('silence_limit = "2h"'), UInt64(2 * 3600 * 1000))
    var set = _config_of_file('silence_limit = "45m"').agents.job_limits.copy()
    var unset = _config_of_file("").agents.job_limits.copy()
    unset.silence_limit_ms = UInt64(45 * 60 * 1000)
    _assert_same_but_silence(set, unset)


def test_a_silence_limit_outside_ten_minutes_to_seven_days_is_refused_naming_the_key() raises:
    var low = 10 * 60
    var high = 7 * 24 * 3600
    for secs in [low, low + 1, high - 1, high]:
        var line = 'silence_limit = "' + String(secs) + 's"'
        assert_equal(_limit_of(line), UInt64(secs * 1000), line)
    for secs in [1, low - 1, high + 1]:
        var line = 'silence_limit = "' + String(secs) + 's"'
        var refused = _refusal_of(line)
        assert_true(RANGE in refused, line + ": " + refused)


def test_an_embedding_server_sets_its_own_silence_limit() raises:
    var flags = _config_of_flags()
    var before = flags.agents.job_limits.copy()
    var set = flags.agents.job_limits.copy()
    set.silence_limit_ms = HOUR_MS
    var want = before.copy()
    want.silence_limit_ms = HOUR_MS
    _assert_same_but_silence(set, want)
    assert_equal(set.silence_limit_ms, HOUR_MS)
    assert_equal(before.silence_limit_ms, DEFAULT_SILENCE_LIMIT_MS)


def test_a_zero_or_mistyped_silence_limit_is_refused_naming_the_key() raises:
    var lines = ['silence_limit = "0s"', 'silence_limit = "soon"', "silence_limit = 600"]
    var said = [DURATION, DURATION, "server.silence_limit: must be a string"]
    for i in range(len(lines)):
        var refused = _refusal_of(lines[i])
        assert_true(said[i] in refused, lines[i] + ": " + refused)


def main() raises:
    test_the_silence_limit_is_30_minutes_unless_the_file_sets_it()
    test_a_silence_limit_outside_ten_minutes_to_seven_days_is_refused_naming_the_key()
    test_an_embedding_server_sets_its_own_silence_limit()
    test_a_zero_or_mistyped_silence_limit_is_refused_naming_the_key()
    print("test_job_expiry_silence: PASS")
