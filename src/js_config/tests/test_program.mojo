# =============================================================================
# test_program.mojo: the start of the server up to the serve (`configure`) and
# the refusals it prints (`Refused`, `refused_start`).
#
# The ported cases of `run_words` and `Config::from_cli`
# (crates/js-lease-server/src/lib.rs, config.rs): `--pool-config` and the
# removed `--curve-max-wait-seconds` refused first, a flag beside `--config`
# refused with where the file takes its place (`flags.rs` `beside_config`),
# the file read when `--config` is given, the flags read when it is not, and
# the text and status of each refusal as the process prints and exits with.
# The files are in memory, as in test_config_file.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.config import ServerConfig
from js_config.config_file import load_config_file
from js_config.keys import pool_file_keys, server_keys
from js_config.program import Refused, configure, refused_start
from js_config.refusal import BadValue, StartupError
from js_config.secret import SecretFiles
from js_config.text import joined

comptime PATH = "/etc/js/js.toml"
comptime CLIENT_TOKEN = "/etc/js/client-token"
comptime TOKEN = "abcdefghijklmnopqrstuvwxyz012345"
comptime TOKEN_B = "ABCDEFGHIJKLMNOPQRSTUVWXYZ012345"
comptime TOKEN_C = "0123456789abcdefghijklmnopqrstuv"
comptime LOOSE = " must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000"
comptime NOT_SERVED = " is not served by this release yet; the Rust release of js-lease-server serves it"
comptime CLEAR = " is not a loopback address, so server.tls_cert and server.tls_key are required: a bearer token never crosses a network in clear"
comptime HTTP_REFUSED = "server.advertise_url: http:// is refused by agents; use https (or loopback)"
comptime AGENT_PORT = "server.agent_listen: required with an elastic pool; must differ from server.listen"
comptime TLS = 'tls_cert = "/etc/js/cert.pem"\ntls_key = "/etc/js/key.pem"\n'
comptime NO_POOL = "pool: required: add a [[pool]] whose hosts register agents (a joined or an elastic pool)"
comptime AGENTLESS = 'the agentless hosts-file pool was removed: run js-agent on each listed host and use --agent-pool-config, or a [[pool]] of kind = "joined" (with its shape and max_machines)'
comptime JOB_LISTEN = 'job_listen = "127.0.0.1:7302"\n'


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """The files of one test: a path and its text each, the paths that are
    there with the wrong mode, and the paths whose plain read fails with a
    given reason."""

    var paths: List[String]
    var texts: List[String]
    var loose: List[String]
    var broken: List[String]
    var reasons: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.texts = List[String]()
        self.loose = List[String]()
        self.broken = List[String]()
        self.reasons = List[String]()

    def add(mut self, path: String, text: String):
        """Puts `text` at `path`, in place of what was there."""
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                self.texts[i] = text.copy()
                return
        self.paths.append(path.copy())
        self.texts.append(text.copy())

    def loosen(mut self, path: String):
        """Makes the file at `path` one with mode 0644 owned by uid 1000."""
        self.loose.append(path.copy())

    def break_plain(mut self, path: String, reason: String):
        """Makes the plain read of `path` fail with `reason`."""
        self.broken.append(path.copy())
        self.reasons.append(reason.copy())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.loose)):
            if self.loose[i] == path:
                raise BadValue(path + LOOSE)
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                var out = List[UInt8]()
                for b in self.texts[i].as_bytes():
                    out.append(b)
                return out^
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.broken)):
            if self.broken[i] == path:
                raise BadValue(self.reasons[i])
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.texts[i].copy()
        raise BadValue("No such file or directory (os error 2)")


def _files(text: String) -> MemoryFiles:
    """The files of a start: the configuration file `text` and the token of
    `server.client_token_file`."""
    var files = MemoryFiles()
    files.add(PATH, text)
    files.add(CLIENT_TOKEN, String(TOKEN) + "\n")
    return files^


def _bare(extra: String) -> String:
    """A `[server]` table with the required keys and `extra` after them."""
    return (
        String(
            '[server]\nstate_file = "/var/js/state"\nboot ='
            ' "initialise"\nclient_token_file = "/etc/js/client-token"\n'
        )
        + extra
        + "\n"
    )


def _server(extra: String) -> String:
    """A `[server]` table with the agent routes on a port of their own."""
    return _bare(String('agent_listen = "127.0.0.2:7301"\n') + extra)


def _pool(name: String, class_: String, extra: String) -> String:
    """A joined `[[pool]]` named `name` of class `class_`, with `extra` lines
    after its keys."""
    return (
        String('[[pool]]\nkind = "joined"\nname = "')
        + name
        + '"\nclass = "'
        + class_
        + '"\nexec = "none"\nmax_machines = 6\nshape = { cpu_millis = 8000,'
        ' memory_bytes = 17179869184 }\ncapabilities = { arch = "x86_64"'
        " }\n"
        + extra
    )


def _hosts() -> String:
    return _pool("hosts", "whole-node", "")


def _file(server_extra: String) -> String:
    """A whole file: `[server]` with `server_extra` and the pool `hosts`."""
    return _server(server_extra) + _hosts()


def _client(name: String, token_file: String, extra: String) -> String:
    """A `[[client]]` table."""
    return (
        String('[[client]]\nname = "')
        + name
        + '"\ntoken_file = "'
        + token_file
        + '"\n'
        + extra
    )


def _refusal_in(files: MemoryFiles) -> String:
    """The message the file in `files` is refused with; `accepted` when it
    loads."""
    try:
        _ = load_config_file(PATH, files)
    except e:
        return String(e)
    return String("accepted")


def _refusal(text: String) -> String:
    return _refusal_in(_files(text))


def _expect(text: String, want: String) raises:
    assert_equal(_refusal(text), want)


def _load(text: String) raises -> ServerConfig:
    var files = _files(text)
    return load_config_file(PATH, files)


def _clients_files(text: String) -> MemoryFiles:
    """The files of a start with two client token files beside the default's."""
    var files = _files(text)
    files.add("/etc/js/ci-token", TOKEN_B)
    files.add("/etc/js/ops-token", TOKEN_C)
    return files^


def _client_refusal(clients: String) -> String:
    """The refusal of a file with the job service on, a pool and `clients`."""
    return _refusal_in(_clients_files(_server(JOB_LISTEN) + _hosts() + clients))



comptime MINIMAL_POOL = 'name = "mac"\nclass = "mac-host"\nmax_machines = 4\n[shape]\ncpu_millis = 4000\nmemory_bytes = 8589934592\n[capabilities]\narch = "x86_64"\n'
comptime FLAG_START = "--state-file /var/js/state --boot initialise --token-file /etc/js/token"
comptime POOL_PATH = "/etc/js/pool.toml"
comptime TOKEN_FILE = "/etc/js/token"


def _words(text: String) -> List[String]:
    """The arguments of a command line written as text, split at spaces; an
    empty line holds none."""
    var out = List[String]()
    for piece in text.split(" "):
        if piece.byte_length() > 0:
            out.append(String(piece))
    return out^


def _flag_files() -> MemoryFiles:
    """The files of a start on flags: the token file and the pool file."""
    var files = MemoryFiles()
    files.add(TOKEN_FILE, String(TOKEN) + "\n")
    files.add(POOL_PATH, MINIMAL_POOL)
    return files^


def _outcome(line: String, files: MemoryFiles) -> Refused:
    """What `configure` says of the command line `line`: the refusal, or an
    accepted marker with status -1."""
    try:
        _ = configure(_words(line), "1.2.3", files)
    except e:
        return e.copy()
    return Refused(-1, String("accepted"), False)


def _stderr(line: String, files: MemoryFiles, text: String) raises:
    """Asserts that `line` is refused with `text`, status 2, on stderr."""
    var refused = _outcome(line, files)
    assert_equal(refused.text, text)
    assert_equal(refused.exit_status, 2)
    assert_false(refused.to_stdout)


def _beside(flag: String, instead: String) -> String:
    """The reason a `flag` typed beside `--config` is refused with."""
    return flag + ": not allowed with --config; " + instead


def _start(reason: String) -> String:
    """The line the process prints for the refusal `reason`."""
    return String("js-lease-server: ") + reason + "\n"


def test_a_file_start_builds_the_configuration_of_the_file() raises:
    var files = _files(_file(""))
    var config = configure(_words("--config /etc/js/js.toml"), "1.2.3", files)
    assert_equal(config.listen_flag, "server.listen")
    assert_equal(config.agents.pool.name.as_str(), "hosts")
    assert_equal(String(config.agent_listen.value()), "127.0.0.2:7301")


def test_a_flag_beside_config_is_refused_with_where_the_file_takes_its_place() raises:
    var files = _files(_file(""))
    var cases = List[String]()
    var wants = List[String]()
    cases.append("--tick 5s")
    wants.append(_beside("--tick", "set server.tick"))
    cases.append("--job-listen 127.0.0.1:0")
    wants.append(_beside("--job-listen", "set server.job_listen"))
    cases.append("--token-file /etc/js/token")
    wants.append(_beside("--token-file", "set server.client_token_file"))
    cases.append("--client-token ci=/etc/js/ci-token")
    wants.append(_beside("--client-token", "add a [[client]] table"))
    cases.append("--client-class ci=release")
    wants.append(
        _beside(
            "--client-class", "set the class key of its [[client]] table"
        )
    )
    cases.append("--agent-pool-config /etc/js/pool.toml")
    wants.append(
        _beside(
            "--agent-pool-config", "add a [[pool]] with an elastic provider"
        )
    )
    cases.append("--allow-sqlite-store")
    wants.append(
        _beside("--allow-sqlite-store", "set server.allow_sqlite_store")
    )
    for i in range(len(cases)):
        _stderr(
            String("--config /etc/js/js.toml ") + cases[i],
            files,
            _start(wants[i]),
        )


def test_the_first_flag_typed_beside_config_is_the_one_named() raises:
    var files = _files(_file(""))
    _stderr(
        "--tick 5s --config /etc/js/js.toml --listen 127.0.0.1:1",
        files,
        _start(_beside("--tick", "set server.tick")),
    )
    _stderr(
        "--config /etc/js/js.toml --listen 127.0.0.1:1 --tick 5s",
        files,
        _start(_beside("--listen", "set server.listen")),
    )


def test_the_removed_pool_config_flag_is_refused_before_anything_else() raises:
    var files = _files(_file(""))
    var reason = String(
        "--pool-config: the agentless hosts-file pool was removed: run"
        " js-agent on each listed host and use --agent-pool-config, or a"
        ' [[pool]] of kind = "joined" (with its shape and max_machines)'
    )
    _stderr(
        "--config /etc/js/js.toml --pool-config /old --tick 5s",
        files,
        _start(reason),
    )
    _stderr(
        "--config /etc/js/js.toml --curve-max-wait-seconds 30 --pool-config /old",
        files,
        _start(reason),
    )


def test_the_removed_curve_wait_bound_is_refused_whatever_else_is_given() raises:
    var files = _files(_file(""))
    var reason = String(
        "--curve-max-wait-seconds: the curve wait bound was removed: a job"
        " whose class books by its curve now waits until its curve fits a"
        " host, and is never booked by its flat number instead (drop the"
        " setting)"
    )
    _stderr(
        "--config /etc/js/js.toml --curve-max-wait-seconds 30",
        files,
        _start(reason),
    )
    _stderr(
        String(FLAG_START) + " --curve-max-wait-seconds 30",
        _flag_files(),
        _start(reason),
    )


def test_a_refusal_of_the_file_is_printed_with_its_place() raises:
    var absent = MemoryFiles()
    _stderr(
        "--config /etc/js/js.toml",
        absent,
        _start(
            "--config /etc/js/js.toml: cannot read: No such file or directory"
            " (os error 2)"
        ),
    )
    var files = _files(_file('tick = "0s"'))
    _stderr(
        "--config /etc/js/js.toml",
        files,
        _start(
            "server.tick: must be a positive duration such as 600s, 10m or 1h"
        ),
    )


def test_an_unknown_flag_is_refused_as_the_parser_words_it() raises:
    var refused = _outcome("--bogus", MemoryFiles())
    assert_equal(refused.exit_status, 2)
    assert_false(refused.to_stdout)
    assert_true(
        refused.text.startswith(
            "error: unexpected argument '--bogus' found\n\nUsage:"
            " js-lease-server"
        )
    )


def test_help_and_version_print_on_standard_output_with_status_zero() raises:
    var version = _outcome("--version", MemoryFiles())
    assert_equal(version.exit_status, 0)
    assert_true(version.to_stdout)
    assert_true(version.text.find("1.2.3").or_else(-1) >= 0)
    var help = _outcome("--help", MemoryFiles())
    assert_equal(help.exit_status, 0)
    assert_true(help.to_stdout)
    assert_true(help.text.find("Usage: js-lease-server").or_else(-1) >= 0)


def test_the_flags_are_required_unless_a_file_is_given() raises:
    var refused = _outcome("", MemoryFiles())
    assert_equal(refused.exit_status, 2)
    assert_false(refused.to_stdout)
    assert_true(
        refused.text.startswith(
            "error: the following required arguments were not provided:\n"
        )
    )
    assert_true(refused.text.find("--state-file <STATE_FILE>").or_else(-1) >= 0)
    assert_true(refused.text.find("--boot <BOOT>").or_else(-1) >= 0)
    assert_true(refused.text.find("--token-file <TOKEN_FILE>").or_else(-1) >= 0)


def test_a_value_the_flag_does_not_take_is_refused_before_the_file_is_read() raises:
    var refused = _outcome(
        "--config /etc/js/js.toml --tick soon", _files(_file(""))
    )
    assert_equal(refused.exit_status, 2)
    assert_false(refused.to_stdout)
    assert_true(
        refused.text.startswith("error: invalid value 'soon' for '--tick <")
    )


def test_a_start_on_flags_builds_the_configuration_of_the_flags() raises:
    var files = _flag_files()
    var config = configure(
        _words(String(FLAG_START) + " --agent-pool-config /etc/js/pool.toml"),
        "1.2.3",
        files,
    )
    assert_equal(config.listen_flag, "--listen")
    assert_equal(config.state_file, "/var/js/state")
    assert_equal(config.boot.name(), "initialise")
    assert_equal(config.agents.pool.name.as_str(), "mac")
    assert_equal(len(config.token.bytes), 32)
    assert_equal(len(config.clients.each), 1)


def test_a_start_on_flags_needs_an_agent_pool_config() raises:
    _stderr(
        FLAG_START,
        _flag_files(),
        _start(
            "--agent-pool-config: required: a server serves the hosts that run"
            " js-agent and register"
        ),
    )


def test_a_flag_for_the_agents_needs_an_agent_pool_config() raises:
    _stderr(
        String(FLAG_START) + " --cpu-slack 1.2",
        _flag_files(),
        _start("--cpu-slack: requires --agent-pool-config"),
    )


def test_a_token_file_of_a_start_on_flags_is_a_secret_file() raises:
    var line = String(FLAG_START) + " --agent-pool-config /etc/js/pool.toml"
    var absent = MemoryFiles()
    absent.add(POOL_PATH, MINIMAL_POOL)
    _stderr(
        line,
        absent,
        _start(
            "--token-file: /etc/js/token: No such file or directory (os error"
            " 2)"
        ),
    )
    var short = _flag_files()
    short.add(TOKEN_FILE, "short")
    _stderr(
        line,
        short,
        _start(
            "--token-file: /etc/js/token holds a token of 5 bytes; a token"
            " must have at least 32 (use a random one)"
        ),
    )
    var loose = _flag_files()
    loose.loosen(TOKEN_FILE)
    _stderr(
        line, loose, _start(String("--token-file: ") + TOKEN_FILE + LOOSE)
    )
    # The token is read before the pool file is asked for.
    _stderr(
        FLAG_START,
        absent,
        _start(
            "--token-file: /etc/js/token: No such file or directory (os error"
            " 2)"
        ),
    )


def test_a_pool_file_that_is_not_there_is_refused_naming_the_flag() raises:
    var files = MemoryFiles()
    files.add(TOKEN_FILE, String(TOKEN) + "\n")
    _stderr(
        String(FLAG_START) + " --agent-pool-config /etc/js/pool.toml",
        files,
        _start(
            "--agent-pool-config: /etc/js/pool.toml: No such file or"
            " directory (os error 2)"
        ),
    )


def test_a_startup_refusal_prints_its_place_and_reason_with_status_two() raises:
    var flag = refused_start(StartupError.new("--listen", "in use"))
    assert_equal(flag.text, "js-lease-server: --listen: in use\n")
    assert_equal(flag.exit_status, 2)
    assert_false(flag.to_stdout)
    var field = refused_start(
        StartupError.at('pool "gpu": max_instances', "required")
    )
    assert_equal(
        field.text, 'js-lease-server: pool "gpu": max_instances: required\n'
    )
    assert_equal(field.exit_status, 2)
    assert_equal(String(field), field.text)


def test_an_unknown_key_of_either_file_is_refused_with_status_two() raises:
    # The Rust release refuses an unknown key, and js-lease-server exits 2:
    # `--config` through `Section::only` (crates/js-lease-server/src/file/
    # section.rs:39-42), the pool file through serde's `deny_unknown_fields`
    # (crates/js-lease-server/src/agent_pool.rs:30). Neither warns and goes on.
    _stderr(
        "--config /etc/js/js.toml",
        _files(_file("bogus = 1")),
        _start(
            "server.bogus: unknown field; known: "
            + joined(server_keys(), ", ")
        ),
    )
    _stderr(
        "--config /etc/js/js.toml",
        _files(_file("") + "\n[extra]\nx = 1\n"),
        _start(
            "extra: unknown field; known: server, client, pool, budget,"
            " machine_provider, platform, logs"
        ),
    )
    var expected = List[String]()
    for key in pool_file_keys():
        expected.append("`" + key + "`")
    var files = MemoryFiles()
    files.add(TOKEN_FILE, String(TOKEN) + "\n")
    files.add(POOL_PATH, "speed = 1\n" + String(MINIMAL_POOL))
    _stderr(
        String(FLAG_START) + " --agent-pool-config /etc/js/pool.toml",
        files,
        _start(
            "--agent-pool-config: /etc/js/pool.toml: TOML parse error at line"
            " 1, column 1\n  |\n1 | speed = 1\n  | ^^^^^\nunknown field"
            " `speed`, expected one of "
            + joined(expected, ", ")
            + "\n"
        ),
    )


def main() raises:
    test_a_file_start_builds_the_configuration_of_the_file()
    test_a_flag_beside_config_is_refused_with_where_the_file_takes_its_place()
    test_the_first_flag_typed_beside_config_is_the_one_named()
    test_the_removed_pool_config_flag_is_refused_before_anything_else()
    test_the_removed_curve_wait_bound_is_refused_whatever_else_is_given()
    test_a_refusal_of_the_file_is_printed_with_its_place()
    test_an_unknown_flag_is_refused_as_the_parser_words_it()
    test_help_and_version_print_on_standard_output_with_status_zero()
    test_the_flags_are_required_unless_a_file_is_given()
    test_a_value_the_flag_does_not_take_is_refused_before_the_file_is_read()
    test_a_start_on_flags_builds_the_configuration_of_the_flags()
    test_a_start_on_flags_needs_an_agent_pool_config()
    test_a_flag_for_the_agents_needs_an_agent_pool_config()
    test_a_token_file_of_a_start_on_flags_is_a_secret_file()
    test_a_pool_file_that_is_not_there_is_refused_naming_the_flag()
    test_a_startup_refusal_prints_its_place_and_reason_with_status_two()
    test_an_unknown_key_of_either_file_is_refused_with_status_two()
    print("test_program: PASS")
