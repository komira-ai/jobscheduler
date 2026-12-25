# =============================================================================
# test_config_file.mojo: the configuration file of `--config`, read to a
# `ServerConfig` (`load_config_file`) and the pools beside the first
# (`check_more`).
#
# The ported cases of the integration tests `config_refusals.rs`
# (`a_missing_file_and_a_syntax_error`,
# `an_unknown_table_or_field_is_refused_with_the_known_ones`,
# `the_server_table_is_checked_key_by_key`,
# `the_client_token_file_is_a_secret_file`,
# `a_file_needs_pools_written_as_tables`,
# `tls_files_come_together_and_a_public_listener_needs_them`,
# `an_elastic_pool_needs_an_agent_port_of_its_own`,
# `plain_http_is_refused_for_agents_off_the_loopback`), of
# `config_joined.rs` (`joined_pools_load_together_and_an_elastic_pool_beside_one_is_refused`)
# and of `config/tokens_tests.rs` (the `[[client]]` refusals of a file), with
# the refusal of each part of the file this release does not serve yet, the
# order of the checks, the warnings in the order they are said, and every
# default and every given value of the configuration the file builds.
#
# The files are in memory: `MemoryFiles` answers the reads of the secret files
# and of the configuration file itself, and can refuse them as the system
# does.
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


# ---- the file itself --------------------------------------------------------


def test_a_missing_file_is_refused_with_the_system_reason() raises:
    var files = MemoryFiles()
    assert_equal(
        _refusal_in(files),
        "--config /etc/js/js.toml: cannot read: No such file or directory (os"
        " error 2)",
    )


def test_a_file_that_cannot_be_read_says_the_reason_of_the_read() raises:
    var files = _files(_file(""))
    files.break_plain(PATH, "Is a directory (os error 21)")
    assert_equal(
        _refusal_in(files),
        "--config /etc/js/js.toml: cannot read: Is a directory (os error 21)",
    )
    var bytes = _files(_file(""))
    bytes.break_plain(PATH, "stream did not contain valid UTF-8")
    assert_equal(
        _refusal_in(bytes),
        "--config /etc/js/js.toml: cannot read: stream did not contain valid"
        " UTF-8",
    )
    var denied = _files(_file(""))
    denied.break_plain(PATH, "Permission denied (os error 13)")
    assert_equal(
        _refusal_in(denied),
        "--config /etc/js/js.toml: cannot read: Permission denied (os error"
        " 13)",
    )


def test_a_syntax_error_names_the_line_and_not_the_value() raises:
    _expect(
        '[server]\nstate_file = "PLANTED-SYNTAX-VALUE" oops\n',
        "--config /etc/js/js.toml: not valid TOML (line 2)",
    )
    _expect(
        "server = = 1\n",
        "--config /etc/js/js.toml: not valid TOML (line 1)",
    )
    _expect(
        "[server]\na = 1\na = 2\n",
        "--config /etc/js/js.toml: not valid TOML (line 3)",
    )


def test_an_empty_file_has_no_server_table() raises:
    _expect("", "server: required: add a [server] table")


def test_an_unknown_root_table_is_refused_with_the_known_ones() raises:
    var known = (
        "unknown field; known: server, client, pool, budget,"
        " machine_provider, platform, logs"
    )
    _expect(_file("") + "\n[extra]\nx = 1\n", String("extra: ") + known)
    _expect(
        _file("") + "\n[zeta]\nx = 1\n\n[extra]\nx = 1\n",
        String("extra: ") + known,
    )


def test_the_server_table_is_required_and_a_table() raises:
    _expect(_hosts(), "server: required: add a [server] table")
    _expect(String("server = 5\n") + _hosts(), "server: must be a table")
    _expect(
        String("server = [1]\n") + _hosts(), "server: must be a table"
    )


def test_each_required_server_key_missing_is_refused_by_name() raises:
    var state = 'state_file = "/var/js/state"\n'
    var boot = 'boot = "initialise"\n'
    var token = 'client_token_file = "/etc/js/client-token"\n'
    var agent = 'agent_listen = "127.0.0.2:7301"\n'
    _expect(
        String("[server]\n") + boot + token + agent + _hosts(),
        "server.state_file: required",
    )
    _expect(
        String("[server]\n") + state + token + agent + _hosts(),
        "server.boot: required",
    )
    _expect(
        String("[server]\n") + state + boot + agent + _hosts(),
        "server.client_token_file: required",
    )


def test_the_server_table_is_checked_key_by_key() raises:
    _expect(
        _file('tick = "soon"'),
        "server.tick: must be a positive duration such as 600s, 10m or 1h",
    )
    _expect(_file("tick = 5"), "server.tick: must be a string")
    _expect(
        _file('tick = "0s"'),
        "server.tick: must be a positive duration such as 600s, 10m or 1h",
    )
    _expect(
        _file("max_connections = 0"),
        "server.max_connections: must be from 1 to 65535",
    )
    _expect(
        _file("max_connections = 70000"),
        "server.max_connections: must be from 1 to 65535",
    )
    _expect(
        _file("max_connections = 65536"),
        "server.max_connections: must be from 1 to 65535",
    )
    _expect(
        _file("max_requests = 0"),
        "server.max_requests: must be from 1 to 4294967295",
    )
    _expect(
        _file("max_requests = 4294967296"),
        "server.max_requests: must be from 1 to 4294967295",
    )
    _expect(
        _file('max_requests = "many"'),
        "server.max_requests: must be an integer",
    )
    _expect(
        _file("max_requests = -1"), "server.max_requests: must not be negative"
    )
    _expect(
        _file('listen = "here"'),
        "server.listen: must be an address such as 127.0.0.1:7300",
    )
    _bare_expect(
        "agent_listen = 7301", "server.agent_listen: must be a string"
    )
    _expect(
        String(
            '[server]\nstate_file = "/var/js/state"\nboot = "later"\n'
            'client_token_file = "/etc/js/client-token"\n'
            'agent_listen = "127.0.0.2:7301"\n'
        )
        + _hosts(),
        "server.boot: must be initialise or resume",
    )


def _bare_expect(extra: String, want: String) raises:
    """The refusal of a file whose `[server]` table has `extra` and no other
    agent port."""
    _expect(_bare(extra) + _hosts(), want)


def test_a_range_is_held_at_its_ends() raises:
    assert_equal(_load(_file("max_connections = 1")).limits.max_connections, UInt16(1))
    assert_equal(
        _load(_file("max_connections = 65535")).limits.max_connections,
        UInt16(65535),
    )
    assert_equal(
        _load(_file("max_requests = 4294967295")).limits.max_requests,
        UInt32(4294967295),
    )
    assert_equal(
        _load(_file("max_requests = 1")).limits.max_requests, UInt32(1)
    )


def test_an_unknown_server_key_lists_every_known_key() raises:
    _expect(
        _file('status_token_file = "/x"'),
        "server.status_token_file: unknown field; known: listen,"
        " agent_listen, advertise_url, scheduler_id, state_file, boot,"
        " client_token_file, tls_cert, tls_key, agent_client_ca, tick,"
        " max_lease_wall, max_connections, handshake_timeout,"
        " header_timeout, read_timeout, write_timeout, max_requests,"
        " drain_timeout, drain_hold, agent_hello_burst,"
        " agent_hello_interval, require_host_credential, placement,"
        " estimate_feed, cpu_slack, pack_limit, backfill_bounds_enforced,"
        " backfill_margin, score_balance, score_slack_tolerance_ppm,"
        " key_share_percent, cold_cpu_millis, cold_memory_bytes,"
        " cold_memory_bytes_on, cold_cpu_millis_on, placement_curves,"
        " placement_kind_curves, curve_hosts, memory_curve_hosts,"
        " usage_db, usage_off, profile_store_bytes,"
        " history_retention_days, alert_webhook_url,"
        " alert_webhook_token_file, alert_repeat_after,"
        " max_spend_per_day_total, max_spend_per_month_total,"
        " max_spend_since_go_total, job_retention, job_feed_retention,"
        " job_allocation_retention, job_listen, max_job_wall, store,"
        " allow_sqlite_store, store_unreachable_after, log_level,"
        " silence_limit, dispatch_lease_secs, dispatch_recheck_ms,"
        " metrics_listen, ready_listen",
    )


def test_the_removed_curve_wait_bound_is_refused_by_name() raises:
    _expect(
        _file("curve_max_wait_seconds = 30"),
        "server.curve_max_wait_seconds: the curve wait bound was removed: a"
        " job whose class books by its curve now waits until its curve fits"
        " a host, and is never booked by its flat number instead (drop the"
        " setting)",
    )


def test_the_removed_registry_placement_is_refused_by_name() raises:
    _expect(
        _file('placement = "registry"'),
        "server.placement: the registry placement mode was removed; js-sched"
        " is the only placement (drop the key)",
    )
    _expect(
        _file('placement = "elsewhere"'), "server.placement: must be js-sched"
    )


def test_a_ceiling_above_thirty_days_is_refused_naming_the_key() raises:
    _expect(
        _file('max_lease_wall = "2592001s"'),
        "server.max_lease_wall: must not be longer than 30 days",
    )
    assert_equal(
        _load(_file('max_lease_wall = "2592000s"')).max_lease_wall_ms.value(),
        UInt64(2592000000),
    )


def test_the_log_level_is_one_of_the_five_names() raises:
    _expect(
        _file('log_level = "verbose"'),
        "server.log_level: must be error, warn, info, debug or trace",
    )
    _expect(
        _file("log_level = 3"), "server.log_level: must be a string"
    )
    _expect(
        _file('log_level = "INFO"'),
        "server.log_level: must be error, warn, info, debug or trace",
    )


# ---- the client token file --------------------------------------------------


def test_a_client_token_file_of_the_wrong_mode_is_refused_naming_it() raises:
    var files = _files(_file(""))
    files.loosen(CLIENT_TOKEN)
    assert_equal(
        _refusal_in(files),
        String("server.client_token_file: ") + CLIENT_TOKEN + LOOSE,
    )


def test_a_token_shorter_than_32_bytes_is_refused() raises:
    var files = _files(_file(""))
    files.add(CLIENT_TOKEN, "PLANTED-SHORT")
    assert_equal(
        _refusal_in(files),
        "server.client_token_file: /etc/js/client-token holds a token of 13"
        " bytes; a token must have at least 32 (use a random one)",
    )
    var edge = _files(_file(""))
    edge.add(CLIENT_TOKEN, "abcdefghijklmnopqrstuvwxyz01234")
    assert_equal(
        _refusal_in(edge),
        "server.client_token_file: /etc/js/client-token holds a token of 31"
        " bytes; a token must have at least 32 (use a random one)",
    )
    var enough = _files(_file(""))
    enough.add(CLIENT_TOKEN, String(TOKEN) + "\r\n\n")
    assert_equal(_refusal_in(enough), "accepted")


def test_a_token_file_that_is_empty_or_has_a_space_is_refused() raises:
    var empty = _files(_file(""))
    empty.add(CLIENT_TOKEN, " \r\n")
    assert_equal(
        _refusal_in(empty),
        "server.client_token_file: /etc/js/client-token is empty",
    )
    var spaced = _files(_file(""))
    spaced.add(CLIENT_TOKEN, "abcdefghijklmnop qrstuvwxyz0123456789")
    assert_equal(
        _refusal_in(spaced),
        "server.client_token_file: /etc/js/client-token must hold one token"
        " of printable ASCII with no space or line break inside it",
    )


def test_a_token_file_that_is_not_there_is_refused_with_the_system_reason() raises:
    var files = MemoryFiles()
    files.add(PATH, _file(""))
    assert_equal(
        _refusal_in(files),
        "server.client_token_file: /etc/js/client-token: No such file or"
        " directory (os error 2)",
    )


# ---- the pools --------------------------------------------------------------


def test_a_file_needs_pools_written_as_tables() raises:
    _expect(_server(""), NO_POOL)
    _expect(_bare(""), NO_POOL)
    for pools in ["pool = 7\n", "pool = [1]\n"]:
        _expect(
            String(pools) + _server(""),
            "pool: must be an array of tables, written [[pool]]",
        )


def test_an_elastic_pool_is_refused_by_name_after_the_agentless_check() raises:
    var elastic = (
        '[[pool]]\nname = "gpu"\nclass = "whole-node"\nmax_instances = 4\n'
        'provider = { kind = "lambdalabs" }\n'
    )
    _expect(
        _server("") + elastic,
        String('pool "gpu": provider: an elastic pool') + String(NOT_SERVED),
    )
    _expect(
        _server("") + '[[pool]]\nname = "Bad Name"\nprovider = 5\n',
        String("pool #1: provider: an elastic pool") + String(NOT_SERVED),
    )
    _expect(
        _server("") + _hosts() + "[[pool]]\nclass = \"x\"\n",
        String("pool #2: provider: an elastic pool") + String(NOT_SERVED),
    )
    _expect(
        _server("") + "[[pool]]\nname = 7\n",
        String("pool #1: provider: an elastic pool") + String(NOT_SERVED),
    )


def test_the_removed_agentless_pool_is_refused_with_its_own_reason() raises:
    _expect(
        _server("")
        + '[[pool]]\nname = "old"\nprovider = { kind = "static", hosts_file ='
        ' "/etc/js/hosts" }\n',
        'pool "old": provider.kind = "static", provider.hosts_file: '
        + String(AGENTLESS),
    )
    _expect(
        _server("")
        + '[[pool]]\nname = "old"\nprovider = { kind = "static" }\n',
        String('pool "old": provider.kind = "static": ') + String(AGENTLESS),
    )
    _expect(
        _server("")
        + '[[pool]]\nname = "Old Pool"\nprovider = { kind = "static" }\n',
        String('pool #1: provider.kind = "static": ') + String(AGENTLESS),
    )
    _expect(
        _server("")
        + '[[pool]]\nname = "old"\nprovider = { kind = "lambdalabs" }\n',
        String('pool "old": provider: an elastic pool') + String(NOT_SERVED),
    )


def test_a_provider_table_without_a_string_kind_is_an_elastic_pool_not_the_agentless_one() raises:
    _expect(
        _server("")
        + '[[pool]]\nname = "old"\nprovider = { hosts_file = "/etc/js/hosts" }\n',
        String('pool "old": provider: an elastic pool') + String(NOT_SERVED),
    )
    _expect(
        _server("") + '[[pool]]\nname = "old"\nprovider = { kind = 5 }\n',
        String('pool "old": provider: an elastic pool') + String(NOT_SERVED),
    )


def test_a_pool_name_may_not_be_used_twice() raises:
    _expect(
        _server("") + _pool("dup", "whole-node", "") + _pool("dup", "mac-host", ""),
        'pool "dup": name: also the name of an earlier pool',
    )


def test_joined_pools_load_together_and_the_later_ones_are_not_whole_node() raises:
    var two = _load(
        _server("") + _hosts() + _pool("second", "mac-host", "")
    )
    assert_equal(len(two.agents.more), 1)
    assert_equal(two.agents.pool.name.as_str(), "hosts")
    assert_equal(two.agents.more[0].name.as_str(), "second")
    var three = _load(
        _server("")
        + _hosts()
        + _pool("second", "mac-host", "")
        + _pool("third", "mac-host", "")
    )
    assert_equal(len(three.agents.more), 2)
    assert_equal(three.agents.more[1].name.as_str(), "third")
    _expect(
        _server("") + _hosts() + _pool("second", "whole-node", ""),
        'pool "second": whole-node settings are the first pool\'s alone: give'
        " this pool a class that is not whole-node, and no whole-node keys",
    )


def test_a_later_pool_books_the_first_pools_share_of_memory() raises:
    _expect(
        _server("")
        + _hosts()
        + _pool("second", "mac-host", "memory_schedulable_percent = 50\n"),
        'pool "second": memory_schedulable_percent must be the first pool\'s'
        " (100): the placement engine books one share of every host's"
        " memory",
    )
    _expect(
        _server("")
        + _pool("first", "whole-node", "memory_schedulable_percent = 50\n")
        + _pool("second", "mac-host", "memory_schedulable_percent = 80\n"),
        'pool "second": memory_schedulable_percent must be the first pool\'s'
        " (50): the placement engine books one share of every host's"
        " memory",
    )
    var same = _load(
        _server("")
        + _pool("first", "whole-node", "memory_schedulable_percent = 50\n")
        + _pool("second", "mac-host", "memory_schedulable_percent = 50\n")
    )
    assert_equal(len(same.agents.more), 1)


def test_an_elastic_pool_beside_a_joined_one_is_refused_by_name() raises:
    _expect(
        _server("")
        + _hosts()
        + '[[pool]]\nname = "second"\nclass = "whole-node"\nprovider = { kind'
        ' = "lambdalabs" }\n',
        String('pool "second": provider: an elastic pool') + String(NOT_SERVED),
    )


def test_a_pool_that_names_a_join_token_file_is_noted_in_the_warnings() raises:
    var config = _load(
        _server("")
        + _pool("hosts", "whole-node", 'join_token_file = "/etc/js/join"\n')
    )
    assert_equal(len(config.warnings), 1)
    assert_equal(
        config.warnings[0],
        'pool "hosts": join_token_file is ignored: agents are admitted by'
        " host certificate only (drop it)",
    )


# ---- the parts of the file this release does not serve ----------------------


def test_a_budget_table_is_refused_by_name_after_its_shape() raises:
    _expect(
        _file("") + "\n[budget.lambdalabs]\nmax_spend_per_day_total = \"1.00\"\n",
        String("budget: the [budget] table") + String(NOT_SERVED),
    )
    _expect(
        _file("") + "\n[budget]\n",
        String("budget: the [budget] table") + String(NOT_SERVED),
    )
    _expect(String("budget = 5\n") + _file(""), "budget: must be a table")


def test_a_machine_provider_or_a_platform_is_refused_by_name() raises:
    _expect(
        _file("") + '\n[[machine_provider]]\nname = "m"\nkind = "aws"\n',
        String("machine_provider: a [[machine_provider]]") + String(NOT_SERVED),
    )
    _expect(
        _file("") + '\n[[platform]]\nname = "p"\nkind = "k"\n',
        String("platform: a [[platform]]") + String(NOT_SERVED),
    )
    _expect(
        String("machine_provider = 7\n") + _file(""),
        "machine_provider: must be an array of tables, written"
        " [[machine_provider]]",
    )
    _expect(
        String("platform = [1]\n") + _file(""),
        "platform: must be an array of tables, written [[platform]]",
    )
    _expect(
        _file("")
        + '\n[[platform]]\nname = "p"\n\n[[machine_provider]]\nname = "m"\n',
        String("machine_provider: a [[machine_provider]]") + String(NOT_SERVED),
    )


def test_a_logs_table_is_read_and_only_the_none_sink_is_served() raises:
    _expect(
        _file("") + '\n[logs]\nsink = "object_store"\n',
        String("logs.sink: a live-log sink") + String(NOT_SERVED),
    )
    _expect(
        _file("") + '\n[logs]\nsink = "elsewhere"\n',
        "logs.sink: must be object_store or none",
    )
    _expect(_file("") + "\n[logs]\nsink = 5\n", "logs.sink: must be a string")
    _expect(
        _file("") + '\n[logs]\nurl = "https://logs.example/bucket"\n',
        'logs.url: not allowed with logs.sink = "none"',
    )
    _expect(
        _file("") + '\n[logs]\nsink = "none"\nmax_follow = 3\n',
        'logs.max_follow: not allowed with logs.sink = "none"',
    )
    _expect(
        _file("") + "\n[logs]\nsinks = 1\n",
        "logs.sinks: unknown field; known: sink, url, region, endpoint,"
        " path_style, read_key_file, credentials, sts_endpoint, role_arn,"
        " mint_key_file, signing_key_file, credential_ttl, max_follow",
    )
    _expect(String("logs = 5\n") + _file(""), "logs: must be a table")
    assert_equal(_refusal(_file("") + '\n[logs]\nsink = "none"\n'), "accepted")
    assert_equal(_refusal(_file("") + "\n[logs]\n"), "accepted")


def test_the_parts_not_served_are_refused_in_the_order_the_file_is_read() raises:
    # `[server]` before `[budget]`, `[budget]` before the client token file.
    _expect(
        _file('tick = "0s"') + "\n[budget]\n",
        "server.tick: must be a positive duration such as 600s, 10m or 1h",
    )
    var short = _files(_file("") + "\n[budget]\n")
    short.add(CLIENT_TOKEN, "short")
    assert_equal(
        _refusal_in(short), String("budget: the [budget] table") + String(NOT_SERVED)
    )
    # The token, the clients, `[logs]`, the machine providers, the pools.
    var logs_first = _files(
        _file("")
        + '\n[logs]\nsink = "object_store"\n\n[[machine_provider]]\nname ='
        ' "m"\n'
    )
    assert_equal(
        _refusal_in(logs_first),
        String("logs.sink: a live-log sink") + String(NOT_SERVED),
    )
    _expect(
        _file("")
        + '\n[[machine_provider]]\nname = "m"\n\n[[pool]]\nname = "gpu"\n',
        String("machine_provider: a [[machine_provider]]") + String(NOT_SERVED),
    )


# ---- the listeners ----------------------------------------------------------


def test_the_agent_routes_need_a_port_of_their_own() raises:
    _expect(_bare("") + _hosts(), AGENT_PORT)
    _expect(
        _bare('listen = "127.0.0.1:7301"\nagent_listen = "127.0.0.1:7301"')
        + _hosts(),
        AGENT_PORT,
    )
    _expect(
        _bare('listen = "127.0.0.1:7300"\nagent_listen = "127.0.0.1:7301"')
        + _hosts(),
        "accepted",
    )


def test_a_listener_off_the_loopback_without_tls_is_refused_naming_the_key() raises:
    _expect(
        _bare('listen = "0.0.0.0:7300"\nagent_listen = "127.0.0.2:7301"')
        + _hosts(),
        String("server.listen: 0.0.0.0:7300") + String(CLEAR),
    )
    _expect(
        _bare('agent_listen = "10.1.2.3:7301"') + _hosts(),
        String("server.agent_listen: 10.1.2.3:7301") + String(CLEAR),
    )
    _expect(
        _server('job_listen = "10.1.2.4:7302"') + _hosts(),
        String("server.job_listen: 10.1.2.4:7302") + String(CLEAR),
    )
    _expect(
        _bare('listen = "[2001:db8::1]:7300"\nagent_listen = "127.0.0.2:7301"')
        + _hosts(),
        String("server.listen: [2001:db8::1]:7300") + String(CLEAR),
    )


def test_the_tls_files_come_together() raises:
    _expect(
        _file('tls_cert = "/c"'), "server.tls_key: required with server.tls_cert"
    )
    _expect(
        _file('tls_key = "/k"'), "server.tls_cert: required with server.tls_key"
    )
    _expect(
        _file('agent_client_ca = "/ca"'),
        "server.agent_client_ca: requires server.tls_cert and server.tls_key:"
        " a certificate is asked for over TLS only",
    )


def test_a_listener_on_all_interfaces_is_a_warning_with_tls() raises:
    var listen = _load(
        _bare(String('listen = "0.0.0.0:7300"\nagent_listen = "127.0.0.2:7301"\n') + TLS)
        + _hosts()
    )
    assert_equal(len(listen.warnings), 1)
    assert_equal(
        listen.warnings[0],
        "server: warning: binds all interfaces (server.listen 0.0.0.0:7300);"
        " /v1/pools and /status are served only to private peers",
    )
    var agent = _load(_bare(String('agent_listen = "0.0.0.0:7301"\n') + TLS) + _hosts())
    assert_equal(len(agent.warnings), 1)
    assert_equal(
        agent.warnings[0],
        "server: warning: binds all interfaces (server.agent_listen"
        " 0.0.0.0:7301)",
    )
    var all = _load(
        _bare(
            String(
                'listen = "0.0.0.0:7300"\nagent_listen ='
                ' "0.0.0.0:7301"\njob_listen = "0.0.0.0:7302"\n'
            )
            + TLS
        )
        + _hosts()
    )
    assert_equal(len(all.warnings), 3)
    assert_equal(
        all.warnings[0],
        "server: warning: binds all interfaces (server.listen 0.0.0.0:7300);"
        " /v1/pools and /status are served only to private peers",
    )
    assert_equal(
        all.warnings[1],
        "server: warning: binds all interfaces (server.agent_listen"
        " 0.0.0.0:7301)",
    )
    assert_equal(
        all.warnings[2],
        "server: warning: binds all interfaces (server.job_listen"
        " 0.0.0.0:7302)",
    )


def test_plain_http_is_refused_for_agents_off_the_loopback() raises:
    _expect(_file('advertise_url = "http://js.example:7300"'), HTTP_REFUSED)
    for url in [
        "https://js.example:7300",
        "http://localhost:7300",
        "http://127.0.0.1:7300",
        "http://[::1]:7300",
        "not a url",
    ]:
        assert_equal(
            _refusal(_file(String('advertise_url = "') + url + '"')),
            "accepted",
        )


def test_the_listener_checks_run_in_the_order_the_server_reports_them() raises:
    # agent_listen before advertise_url before the clear-text checks.
    _expect(
        _bare(
            'listen = "0.0.0.0:7300"\nadvertise_url = "http://js.example:7300"'
        )
        + _hosts(),
        AGENT_PORT,
    )
    _expect(
        _server('listen = "0.0.0.0:7300"\nadvertise_url = "http://js.example:7300"')
        + _hosts(),
        HTTP_REFUSED,
    )
    # The pool that registers agents is required before the listeners.
    _expect(_bare('listen = "0.0.0.0:7300"'), NO_POOL)


def test_a_public_listen_address_turns_the_status_pages_off_with_a_warning() raises:
    var config = _load(_file(String('listen = "8.8.8.8:7300"\n') + String(TLS)))
    assert_false(config.serves_status)
    assert_equal(len(config.warnings), 1)
    assert_equal(
        config.warnings[0],
        "server: warning: /v1/pools and /status are not served: server.listen"
        " 8.8.8.8:7300 is not a private address",
    )
    var private = _load(_file(String('listen = "10.1.2.3:7300"\n') + String(TLS)))
    assert_true(private.serves_status)
    assert_equal(len(private.warnings), 0)


def test_the_deprecated_keys_are_warned_of_in_the_order_the_server_says_them() raises:
    var config = _load(
        _server(
            'placement = "js-sched"\nrequire_host_credential = false\nestimate_feed = true\n'
        )
        + _pool("hosts", "whole-node", 'join_token_file = "/etc/js/join"\n')
    )
    assert_equal(len(config.warnings), 4)
    assert_equal(
        config.warnings[0],
        'pool "hosts": join_token_file is ignored: agents are admitted by'
        " host certificate only (drop it)",
    )
    assert_equal(
        config.warnings[1],
        "server.placement is deprecated and does nothing: js-sched is the"
        " only placement (drop the key)",
    )
    assert_equal(
        config.warnings[2],
        "server.require_host_credential is ignored: agents are admitted by"
        " host certificate only (drop it)",
    )
    assert_equal(
        config.warnings[3],
        "server.estimate_feed is deprecated and does nothing: no lease is"
        " costed by an estimate any more (drop the key)",
    )
    assert_equal(len(_load(_file("estimate_feed = false")).warnings), 0)


def test_the_estimate_feed_is_refused_beside_usage_off() raises:
    _expect(
        _file("estimate_feed = true\nusage_off = true"),
        "server.estimate_feed: not allowed with server.usage_off",
    )
    _expect(
        _file('usage_db = "/var/js/u.db"\nusage_off = true'),
        "server.usage_db: not allowed with server.usage_off",
    )



def main() raises:
    test_a_missing_file_is_refused_with_the_system_reason()
    test_a_file_that_cannot_be_read_says_the_reason_of_the_read()
    test_a_syntax_error_names_the_line_and_not_the_value()
    test_an_empty_file_has_no_server_table()
    test_an_unknown_root_table_is_refused_with_the_known_ones()
    test_the_server_table_is_required_and_a_table()
    test_each_required_server_key_missing_is_refused_by_name()
    test_the_server_table_is_checked_key_by_key()
    test_a_range_is_held_at_its_ends()
    test_an_unknown_server_key_lists_every_known_key()
    test_the_removed_curve_wait_bound_is_refused_by_name()
    test_the_removed_registry_placement_is_refused_by_name()
    test_a_ceiling_above_thirty_days_is_refused_naming_the_key()
    test_the_log_level_is_one_of_the_five_names()
    test_a_client_token_file_of_the_wrong_mode_is_refused_naming_it()
    test_a_token_shorter_than_32_bytes_is_refused()
    test_a_token_file_that_is_empty_or_has_a_space_is_refused()
    test_a_token_file_that_is_not_there_is_refused_with_the_system_reason()
    test_a_file_needs_pools_written_as_tables()
    test_an_elastic_pool_is_refused_by_name_after_the_agentless_check()
    test_the_removed_agentless_pool_is_refused_with_its_own_reason()
    test_a_provider_table_without_a_string_kind_is_an_elastic_pool_not_the_agentless_one()
    test_a_pool_name_may_not_be_used_twice()
    test_joined_pools_load_together_and_the_later_ones_are_not_whole_node()
    test_a_later_pool_books_the_first_pools_share_of_memory()
    test_an_elastic_pool_beside_a_joined_one_is_refused_by_name()
    test_a_pool_that_names_a_join_token_file_is_noted_in_the_warnings()
    test_a_budget_table_is_refused_by_name_after_its_shape()
    test_a_machine_provider_or_a_platform_is_refused_by_name()
    test_a_logs_table_is_read_and_only_the_none_sink_is_served()
    test_the_parts_not_served_are_refused_in_the_order_the_file_is_read()
    test_the_agent_routes_need_a_port_of_their_own()
    test_a_listener_off_the_loopback_without_tls_is_refused_naming_the_key()
    test_the_tls_files_come_together()
    test_a_listener_on_all_interfaces_is_a_warning_with_tls()
    test_plain_http_is_refused_for_agents_off_the_loopback()
    test_the_listener_checks_run_in_the_order_the_server_reports_them()
    test_a_public_listen_address_turns_the_status_pages_off_with_a_warning()
    test_the_deprecated_keys_are_warned_of_in_the_order_the_server_says_them()
    test_the_estimate_feed_is_refused_beside_usage_off()
    print("test_config_file: PASS")
