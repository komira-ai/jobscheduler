# =============================================================================
# test_config_values.mojo: what a configuration file gives once it loads: the
# `[[client]]` tables with their refusals, and every default and every given
# key of the `ServerConfig` and its `AgentSetup`.
#
# The ported cases of `config/tokens_tests.rs` (the `[[client]]` refusals of a
# file) and the values the Rust `Config::from_config_file` builds from the
# keys of `[server]`. The files are in memory, as in test_config_file.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.config import ServerConfig
from js_config.config_file import load_config_file
from js_config.refusal import BadValue
from js_config.secret import SecretFiles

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


# ---- the [[client]] tables --------------------------------------------------


def test_the_client_tables_need_the_job_service() raises:
    assert_equal(
        _refusal_in(
            _clients_files(_file("") + _client("ci", "/etc/js/ci-token", ""))
        ),
        "client: needs server.job_listen, the job service it serves",
    )
    _expect(
        String("client = 5\n") + _server("") + _hosts(),
        "client: must be an array of tables, written [[client]]",
    )


def test_a_client_name_may_not_be_used_twice_or_be_the_defaults() raises:
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", "")
            + _client("ci", "/etc/js/ops-token", "")
        ),
        'client "ci": name: also the name of [[client]] "ci"',
    )
    assert_equal(
        _client_refusal(_client("default", "/etc/js/ci-token", "")),
        'client "default": name: also the name of the client of'
        " server.client_token_file",
    )


def test_a_client_name_is_one_to_forty_bytes_of_the_alphabet() raises:
    var must = (
        "name: must be 1 to 40 bytes of letters, digits, '.', '_' and '-'"
    )
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", "")
            + _client("bad name", "/etc/js/ops-token", "")
        ),
        String("client #2: ") + String(must),
    )
    var forty = String("a") * 40
    var forty_one = String("a") * 41
    assert_equal(
        _client_refusal(_client(forty_one, "/etc/js/ci-token", "")),
        String("client #1: ") + String(must),
    )
    assert_equal(
        _client_refusal(_client(forty, "/etc/js/ci-token", "")), "accepted"
    )
    assert_equal(
        _client_refusal(_client("", "/etc/js/ci-token", "")),
        String("client #1: ") + String(must),
    )


def test_a_client_needs_a_name_that_is_a_string() raises:
    assert_equal(
        _client_refusal('[[client]]\ntoken_file = "/etc/js/ci-token"\n'),
        "client #1: name: required",
    )
    assert_equal(
        _client_refusal(
            '[[client]]\nname = 7\ntoken_file = "/etc/js/ci-token"\n'
        ),
        "client #1: name: must be a string",
    )


def test_a_client_needs_a_token_file_and_knows_only_its_keys() raises:
    assert_equal(
        _client_refusal('[[client]]\nname = "ci"\n'),
        'client "ci": token_file: required',
    )
    assert_equal(
        _client_refusal(_client("ci", "/etc/js/ci-token", 'token = "x"\n')),
        'client "ci": token: unknown field; known: name, token_file, role,'
        " class, trusted",
    )


def test_a_client_token_is_read_as_a_secret_file() raises:
    var short = _clients_files(
        _server(JOB_LISTEN) + _hosts() + _client("ci", "/etc/js/ci-token", "")
    )
    short.add("/etc/js/ci-token", "CONCEAL-SHO")
    assert_equal(
        _refusal_in(short),
        'client "ci": token_file: /etc/js/ci-token holds a token of 11 bytes;'
        " a token must have at least 32 (use a random one)",
    )
    var loose = _clients_files(
        _server(JOB_LISTEN) + _hosts() + _client("ci", "/etc/js/ci-token", "")
    )
    loose.loosen("/etc/js/ci-token")
    assert_equal(
        _refusal_in(loose),
        String('client "ci": token_file: /etc/js/ci-token') + LOOSE,
    )
    var absent = _files(
        _server(JOB_LISTEN) + _hosts() + _client("ci", "/etc/js/gone", "")
    )
    assert_equal(
        _refusal_in(absent),
        'client "ci": token_file: /etc/js/gone: No such file or directory (os'
        " error 2)",
    )


def test_two_clients_may_not_hold_the_same_token() raises:
    var same = _clients_files(
        _server(JOB_LISTEN)
        + _hosts()
        + _client("ci", "/etc/js/ci-token", "")
        + _client("ops", "/etc/js/ci-copy", "")
    )
    same.add("/etc/js/ci-copy", TOKEN_B)
    assert_equal(
        _refusal_in(same),
        'client "ops": token_file: holds the same token as [[client]] "ci";'
        " each client needs its own token",
    )
    var default_token = _clients_files(
        _server(JOB_LISTEN) + _hosts() + _client("ci", "/etc/js/ci-token", "")
    )
    default_token.add("/etc/js/ci-token", TOKEN)
    assert_equal(
        _refusal_in(default_token),
        'client "ci": token_file: holds the same token as the client of'
        " server.client_token_file; each client needs its own token",
    )


def test_a_role_and_a_class_are_one_of_their_words() raises:
    var role = 'client "ci": role: must be "client", "operator" or "reader"'
    assert_equal(
        _client_refusal(_client("ci", "/etc/js/ci-token", 'role = "admin"\n')),
        role,
    )
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", 'role = "Operator"\n')
        ),
        role,
    )
    assert_equal(
        _client_refusal(_client("ci", "/etc/js/ci-token", "role = 3\n")),
        'client "ci": role: must be a string',
    )
    var class_ = (
        'client "ci": class: must be "default", "pr-check", "target",'
        ' "release" or "merge-queue"'
    )
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", 'class = "urgent"\n')
        ),
        class_,
    )
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", 'class = "Release"\n')
        ),
        class_,
    )
    assert_equal(
        _client_refusal(_client("ci", "/etc/js/ci-token", "class = 3\n")),
        'client "ci": class: must be a string',
    )
    assert_equal(
        _client_refusal(
            _client("ci", "/etc/js/ci-token", 'trusted = "yes"\n')
        ),
        'client "ci": trusted: must be true or false',
    )


def test_the_clients_of_a_file_are_read_with_their_role_class_and_trust() raises:
    var files = _clients_files(
        _server(JOB_LISTEN)
        + _hosts()
        + _client(
            "ci", "/etc/js/ci-token", 'role = "reader"\nclass = "release"\ntrusted = true\n'
        )
        + _client("ops", "/etc/js/ops-token", "")
    )
    var config = load_config_file(PATH, files)
    assert_equal(len(config.clients.each), 3)
    assert_equal(config.clients.each[0].name, "default")
    assert_equal(config.clients.each[0].role.name(), "operator")
    assert_equal(config.clients.each[1].name, "ci")
    assert_equal(config.clients.each[1].role.name(), "reader")
    assert_equal(config.clients.each[2].name, "ops")
    assert_equal(config.clients.each[2].role.name(), "client")
    assert_equal(config.clients.class_of("ci").name(), "release")
    assert_equal(config.clients.class_of("ops").name(), "default")
    assert_true(config.clients.is_trusted("ci"))
    assert_false(config.clients.is_trusted("ops"))
    assert_equal(len(config.agents.clients.each), 3)


# ---- what a file that loads gives -------------------------------------------


def test_a_file_with_the_required_keys_takes_every_default() raises:
    var config = _load(_file(""))
    assert_equal(String(config.listen), "127.0.0.1:7300")
    assert_equal(config.listen_flag, "server.listen")
    assert_equal(String(config.agent_listen.value()), "127.0.0.2:7301")
    assert_true(not config.job_listen)
    assert_true(not config.metrics_listen)
    assert_true(not config.ready_listen)
    assert_true(not config.advertise_url)
    assert_equal(len(config.warnings), 0)
    assert_true(config.serves_status)
    assert_equal(config.state_file, "/var/js/state")
    assert_equal(config.boot.name(), "initialise")
    assert_equal(config.tick_ms, UInt64(5000))
    assert_equal(len(config.token.bytes), 32)
    assert_true(not config.tls)
    assert_true(not config.agent_client_ca)
    assert_equal(config.limits.max_connections, UInt16(256))
    assert_equal(config.limits.handshake_timeout_ms, UInt64(10000))
    assert_equal(config.limits.header_timeout_ms, UInt64(10000))
    assert_equal(config.limits.read_timeout_ms, UInt64(30000))
    assert_equal(config.limits.write_timeout_ms, UInt64(10000))
    assert_equal(config.limits.max_requests, UInt32(100))
    assert_equal(config.limits.drain_timeout_ms, UInt64(10000))
    assert_equal(config.limits.drain_hold_ms, UInt64(15000))
    assert_equal(config.scheduler_id, "js")
    assert_true(not config.max_lease_wall_ms)
    assert_equal(config.job_retention_ms, UInt64(604800000))
    assert_equal(config.job_feed_retention, UInt64(100000))
    assert_equal(config.job_allocation_retention_ms, UInt64(1209600000))
    assert_equal(config.max_job_wall_ms, UInt64(2592000000))
    assert_true(not config.store)
    assert_equal(config.store_unreachable_after_ms, UInt64(60000))
    assert_equal(config.log_level.name(), "info")
    assert_equal(config.usage.db.value(), "/var/js/usage.db")
    assert_equal(config.usage.profile_store_bytes, UInt64(268435456))
    assert_equal(config.usage.history_retention_days, UInt64(90))
    assert_equal(len(config.agents.more), 0)
    assert_equal(config.agents.pool.name.as_str(), "hosts")
    assert_equal(config.agents.hello_limit.burst, UInt32(60))
    assert_equal(config.agents.hello_limit.interval_ms, UInt64(1000))
    assert_equal(config.agents.load.cpu_slack.above_permille, UInt32(100))
    assert_equal(config.agents.load.pack_limit.permille, UInt32(500))
    assert_true(not config.agents.load.score_balance)
    assert_true(not config.agents.load.score_slack_tolerance_ppm)
    assert_true(not config.agents.load.key_share_percent)
    assert_equal(config.agents.cold.cpu_millis, UInt64(22000))
    assert_equal(config.agents.cold.memory_bytes, UInt64(4294967296))
    assert_equal(len(config.agents.cold_memory_on), 0)
    assert_equal(len(config.agents.cold_cpu_on), 0)
    assert_true(config.agents.backfill.bounds_enforced)
    assert_equal(config.agents.backfill.margin_ms, UInt64(60000))
    assert_equal(config.agents.backfill.max_job_wall_ms, UInt64(2592000000))
    assert_equal(config.agents.job_limits.max_queue_wait_ms, UInt64(3600000))
    assert_equal(config.agents.job_limits.start_timeout_ms, UInt64(900000))
    assert_equal(config.agents.job_limits.silence_limit_ms, UInt64(1800000))
    assert_equal(config.agents.job_limits.orphan_after_ms, UInt64(2592000000))
    assert_true(not config.agents.jobs)
    assert_equal(config.agents.dispatch.lease_secs, UInt64(10))
    assert_equal(config.agents.dispatch.recheck_ms, UInt64(500))
    assert_equal(config.agents.dispatch.hold_ms, UInt64(5000))
    assert_equal(len(config.clients.each), 1)


def test_a_file_that_gives_its_keys_builds_the_configuration_from_them() raises:
    var config = _load(
        _server(
            'listen = "127.0.0.1:7400"\n'
            + 'advertise_url = "https://js.example:7300"\n'
            + 'scheduler_id = "sched-1"\n'
            + 'tick = "10s"\nmax_lease_wall = "2h"\nmax_connections = 7\n'
            + 'handshake_timeout = "3s"\nheader_timeout = "4s"\n'
            + 'read_timeout = "5s"\nwrite_timeout = "6s"\nmax_requests = 9\n'
            + 'drain_timeout = "7s"\ndrain_hold = "8s"\n'
            + 'agent_hello_burst = 5\nagent_hello_interval = "2s"\n'
            + "cpu_slack = 1.5\npack_limit = 0.8\n"
            + "backfill_bounds_enforced = false\n"
            + 'backfill_margin = "90s"\n'
            + "score_balance = 3\nscore_slack_tolerance_ppm = 5000\n"
            + "key_share_percent = 40\n"
            + "cold_cpu_millis = 2000\ncold_memory_bytes = 8589934592\n"
            + "cold_memory_bytes_on = { macos = 4294967296 }\n"
            + "cold_cpu_millis_on = { linux = 3000 }\n"
            + 'metrics_listen = "10.0.0.1:9100"\n'
            + 'ready_listen = "127.0.0.1:9101"\n'
            + JOB_LISTEN
            + 'job_retention = "2d"\njob_feed_retention = "500"\n'
            + 'job_allocation_retention = "3d"\nmax_job_wall = "12h"\n'
            + 'store_unreachable_after = "2m"\nsilence_limit = "20m"\n'
            + "dispatch_lease_secs = 30\ndispatch_recheck_ms = 250\n"
            + 'log_level = "debug"\n'
            + 'usage_db = "/var/js/other.db"\nprofile_store_bytes = 1024\n'
            + "history_retention_days = 7\n"
        )
        + _hosts()
    )
    assert_equal(String(config.listen), "127.0.0.1:7400")
    assert_equal(config.advertise_url.value(), "https://js.example:7300")
    assert_equal(config.scheduler_id, "sched-1")
    assert_equal(config.tick_ms, UInt64(10000))
    assert_equal(config.max_lease_wall_ms.value(), UInt64(7200000))
    assert_equal(config.limits.max_connections, UInt16(7))
    assert_equal(config.limits.handshake_timeout_ms, UInt64(3000))
    assert_equal(config.limits.header_timeout_ms, UInt64(4000))
    assert_equal(config.limits.read_timeout_ms, UInt64(5000))
    assert_equal(config.limits.write_timeout_ms, UInt64(6000))
    assert_equal(config.limits.max_requests, UInt32(9))
    assert_equal(config.limits.drain_timeout_ms, UInt64(7000))
    assert_equal(config.limits.drain_hold_ms, UInt64(8000))
    assert_equal(config.agents.hello_limit.burst, UInt32(5))
    assert_equal(config.agents.hello_limit.interval_ms, UInt64(2000))
    assert_equal(config.agents.load.cpu_slack.above_permille, UInt32(500))
    assert_equal(config.agents.load.pack_limit.permille, UInt32(800))
    assert_equal(config.agents.load.score_balance.value(), UInt32(3))
    assert_equal(
        config.agents.load.score_slack_tolerance_ppm.value(), UInt32(5000)
    )
    assert_equal(config.agents.load.key_share_percent.value(), UInt32(40))
    assert_equal(config.agents.cold.cpu_millis, UInt64(2000))
    assert_equal(config.agents.cold.memory_bytes, UInt64(8589934592))
    assert_equal(len(config.agents.cold_memory_on), 1)
    assert_equal(config.agents.cold_memory_on[0].os, "macos")
    assert_equal(config.agents.cold_memory_on[0].value, UInt64(4294967296))
    assert_equal(len(config.agents.cold_cpu_on), 1)
    assert_equal(config.agents.cold_cpu_on[0].os, "linux")
    assert_equal(config.agents.cold_cpu_on[0].value, UInt64(3000))
    assert_false(config.agents.backfill.bounds_enforced)
    assert_equal(config.agents.backfill.margin_ms, UInt64(90000))
    assert_equal(config.agents.backfill.max_job_wall_ms, UInt64(43200000))
    assert_equal(config.max_job_wall_ms, UInt64(43200000))
    assert_equal(String(config.metrics_listen.value()), "10.0.0.1:9100")
    assert_equal(String(config.ready_listen.value()), "127.0.0.1:9101")
    assert_equal(String(config.job_listen.value()), "127.0.0.1:7302")
    assert_equal(config.job_retention_ms, UInt64(172800000))
    assert_equal(config.job_feed_retention, UInt64(500))
    assert_equal(config.job_allocation_retention_ms, UInt64(259200000))
    assert_equal(config.store_unreachable_after_ms, UInt64(120000))
    assert_equal(config.agents.job_limits.silence_limit_ms, UInt64(1200000))
    assert_equal(config.agents.dispatch.lease_secs, UInt64(30))
    assert_equal(config.agents.dispatch.recheck_ms, UInt64(250))
    assert_equal(config.log_level.name(), "debug")
    assert_equal(config.usage.db.value(), "/var/js/other.db")
    assert_equal(config.usage.profile_store_bytes, UInt64(1024))
    assert_equal(config.usage.history_retention_days, UInt64(7))
    var jobs = config.agents.jobs.value().copy()
    assert_equal(jobs.flag, "server.job_listen")
    assert_equal(jobs.retention_ms, UInt64(172800000))
    assert_equal(jobs.feed_retention, UInt64(500))
    assert_equal(jobs.allocation_retention_ms, UInt64(259200000))


def test_usage_off_leaves_no_usage_file() raises:
    var config = _load(_file("usage_off = true"))
    assert_true(not config.usage.db)


def test_the_tls_files_and_the_agent_client_ca_are_carried() raises:
    var config = _load(
        _file(String(TLS) + 'agent_client_ca = "/etc/js/ca.pem"\n')
    )
    assert_equal(config.tls.value().cert, "/etc/js/cert.pem")
    assert_equal(config.tls.value().key, "/etc/js/key.pem")
    assert_equal(config.agent_client_ca.value(), "/etc/js/ca.pem")


def test_a_metrics_or_ready_listener_is_held_to_its_address_class() raises:
    _expect(
        _file('metrics_listen = "8.8.8.8:9100"'),
        "server.metrics_listen: 8.8.8.8:9100 is not a private address: the"
        " metrics take no token, so they are served on a private address"
        " only",
    )
    _expect(
        _file('ready_listen = "10.0.0.1:9101"'),
        "server.ready_listen: 10.0.0.1:9101 is not a loopback address: the"
        " readiness route takes no token, so it is served on a loopback"
        " address only",
    )


def test_an_alert_webhook_is_refused_by_name() raises:
    _expect(
        _file('alert_webhook_url = "https://alerts.example/hook"'),
        String("server.alert_webhook_url: an alert webhook") + String(NOT_SERVED),
    )
    _expect(
        _file('alert_repeat_after = "1h"'),
        "server.alert_repeat_after: needs server.alert_webhook_url",
    )


def test_an_alert_webhook_is_refused_where_the_alert_sink_is_built() raises:
    # Rust reads the URL in `[server]` and builds the sink after the file is
    # loaded: any other refusal of the file is named first.
    var url = 'alert_webhook_url = "https://alerts.example/hook"\n'
    _expect(
        _file(url + 'log_level = "bogus"'),
        "server.log_level: must be error, warn, info, debug or trace",
    )
    _expect(
        _file(url) + "\n[budget]\nec2 = 5\n",
        "budget.ec2: must be a table",
    )
    _expect(
        _file(url),
        String("server.alert_webhook_url: an alert webhook") + String(NOT_SERVED),
    )


def test_an_empty_budget_table_loads_and_a_budget_is_checked_before_it_is_refused() raises:
    var served = String("budget: the [budget] table") + String(NOT_SERVED)
    assert_equal(_refusal(_file("") + "\n[budget]\n"), "accepted")
    _expect(
        _file("") + "\n[budget.azure]\nmax_spend_per_day_total = \"1.00\"\n",
        "budget.azure: not a provider kind; known: ec2, gce, lambdalabs",
    )
    _expect(
        _file("") + "\n[budget]\nec2 = 5\n", "budget.ec2: must be a table"
    )
    _expect(
        _file("") + "\n[budget.gce]\nmax_spend = \"1.00\"\n",
        "budget.gce.max_spend: unknown field; known: max_spend_per_day_total,"
        " max_spend_per_month_total, max_spend_since_go_total",
    )
    _expect(_file("") + "\n[budget.gce]\n", "budget.gce: sets no total")
    _expect(
        _file("") + "\n[budget.gce]\nmax_spend_per_day_total = \"0.00\"\n",
        "budget.gce.max_spend_per_day_total: must be above zero",
    )
    _expect(
        _file("")
        + '\n[budget.gce]\nmax_spend_per_day_total = "2.00"\n'
        + 'max_spend_per_month_total = "1.00"\n',
        "budget.gce.max_spend_per_month_total: must not be below"
        " max_spend_per_day_total",
    )
    _expect(
        _file('max_spend_per_day_total = "5.00"')
        + '\n[budget.gce]\nmax_spend_per_month_total = "4.00"\n',
        "budget.gce.max_spend_per_month_total: must not be below"
        " server.max_spend_per_day_total",
    )
    _expect(
        _file("") + '\n[budget.ec2]\nmax_spend_since_go_total = "9.00"\n',
        served,
    )
    # Every kind is checked before the first valid one is refused.
    _expect(
        _file("")
        + '\n[budget.ec2]\nmax_spend_since_go_total = "9.00"\n'
        + "\n[budget.gce]\n",
        "budget.gce: sets no total",
    )


def test_the_sqlite_gate_needs_a_store() raises:
    _expect(
        _file('allow_sqlite_store = true'),
        "server.allow_sqlite_store: needs server.store",
    )



def main() raises:
    test_the_client_tables_need_the_job_service()
    test_a_client_name_may_not_be_used_twice_or_be_the_defaults()
    test_a_client_name_is_one_to_forty_bytes_of_the_alphabet()
    test_a_client_needs_a_name_that_is_a_string()
    test_a_client_needs_a_token_file_and_knows_only_its_keys()
    test_a_client_token_is_read_as_a_secret_file()
    test_two_clients_may_not_hold_the_same_token()
    test_a_role_and_a_class_are_one_of_their_words()
    test_the_clients_of_a_file_are_read_with_their_role_class_and_trust()
    test_a_file_with_the_required_keys_takes_every_default()
    test_a_file_that_gives_its_keys_builds_the_configuration_from_them()
    test_usage_off_leaves_no_usage_file()
    test_the_tls_files_and_the_agent_client_ca_are_carried()
    test_a_metrics_or_ready_listener_is_held_to_its_address_class()
    test_an_alert_webhook_is_refused_by_name()
    test_an_alert_webhook_is_refused_where_the_alert_sink_is_built()
    test_an_empty_budget_table_loads_and_a_budget_is_checked_before_it_is_refused()
    test_the_sqlite_gate_needs_a_store()
    print("test_config_values: PASS")
