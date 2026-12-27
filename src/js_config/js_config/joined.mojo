# =============================================================================
# joined.mojo: the `joined` kind of `[[pool]]`: a fixed set of machines that
# run `js-agent` and join by hand.
#
# The port of `crates/js-lease-server/src/file/joined.rs`. The pool launches
# nothing, so it has no provider, no scaler, no spend caps and no network
# mode; it books one shape for every host, and the hosts register with their
# host certificates.
#
#     [[pool]]
#     kind  = "joined"
#     name  = "nodes"
#     class = "whole-node"
#     exec  = "container"                    # optional; absent or "none"
#     max_machines = 6                       # required; 1 to 262144
#     join_token_file = "/etc/js/join-token" # optional; accepted, not read
#     share_class = "share"                  # optional
#     heartbeat_interval = "10s"             # optional
#     grace              = "1m"              # optional
#     lost_retention     = "24h"             # optional
#     prepare_timeout    = "20m"             # optional; class whole-node only
#     shape = { cpu_millis = 16000, memory_bytes = 68719476736 }
#     capabilities = { os = "linux", arch = "x86_64" }   # optional
#
# Differences from the Rust code:
#
#   - Durations are milliseconds (`UInt64`), as everywhere in this package, so
#     the Rust test that hand-builds a `prepare_timeout` of 999 microseconds is
#     a hand-built one of 0 milliseconds here: the same refusal.
#   - The registry's `PoolConfig` is `PoolSettings` (pool_settings.mojo): the
#     registry's own checks as plain data.
#   - `read_joined` returns the pool and the notes in `JoinedRead`; Rust's
#     `Read` also carries `Pool::Elastic(Registering{..})`, which the file
#     reader (config_file.mojo) builds from the `pool` field.
# =============================================================================

from toml import TomlKind, TomlValue

from js_types import (
    ClassId,
    ExecMode,
    MemoryPercent,
    ProviderId,
    Resources,
    Shape,
    TextMap,
)

from js_config.keys import joined_keys, joined_shape_keys, launching_keys
from js_config.numbers import retired_ignored
from js_config.pool_settings import (
    CAPABILITIES_TOO_LONG,
    MAX_CPU_MILLIS,
    MAX_GPUS,
    MAX_MACHINES,
    MAX_MEMORY_BYTES,
    PoolSettings,
    WholeNode,
    capabilities_fit,
    share_class,
    shipped_class,
)
from js_config.refusal import StartupError
from js_config.section import Section
from js_config.text import quoted, sorted_words

comptime LAUNCHES_NOTHING = "a joined pool launches nothing: its machines are started by hand and join with js-agent"
"""Why a joined pool refuses the key of a pool that launches."""

comptime ID_RULE = "must be 1 to 63 characters of [a-z0-9._-]"
"""The rule of a pool's name and class."""

comptime PREPARES_NOTHING = "needs class whole-node: a pool of any other class prepares no host for a lease"
"""Why a pool of a class other than whole-node refuses `prepare_timeout`."""

comptime KIND_MUST = 'must be "joined"; a pool that launches names its kind under provider'
"""The reason of a `kind` other than `joined`."""

comptime EXEC_MUST = "must be container, sandbox-exec or none"
"""The reason of an `exec` that names no mode."""

comptime DEFAULT_HEARTBEAT_INTERVAL_MS: UInt64 = 5000
"""How often a host heartbeats unless the pool says (the wire's default)."""

comptime DEFAULT_GRACE_MS: UInt64 = 15000
"""How long a silent host stays registered unless the pool says (the wire's
default)."""

comptime DEFAULT_LOST_RETENTION_MS: UInt64 = 86400000
"""How long a lost host that holds no lease is remembered unless the pool
says (the registry's default, 24 hours)."""

comptime PATH_GRACE_MS: UInt64 = 15000
"""The platform's path grace, the `regain_grace` of a whole-node pool."""


@fieldwise_init
struct JoinedPool(Copyable, Movable):
    """A pool of hand-joined agents, as the configuration describes it."""

    var name: String
    """The pool's name: what a host names as `pool` in its hello."""
    var class_: String
    """The pool's class, such as `whole-node`."""
    var max_machines: UInt64
    """The most machines the pool admits."""
    var cpu_millis: UInt64
    """The CPU every host books, in thousandths of a core."""
    var memory_bytes: UInt64
    """The memory every host books, in bytes, before `memory_percent` cuts
    it."""
    var memory_percent: MemoryPercent
    """The share of `memory_bytes` the pool books; 100 unless set."""
    var gpus: UInt64
    """The GPUs every host books."""
    var gpu_class: Optional[String]
    """The class of those GPUs; present exactly when `gpus` is above zero."""
    var capabilities: TextMap
    """What every host offers besides its size; each host's hello must report
    the same values."""
    var exec: Optional[ExecMode]
    """The execution mode the hosts must report, or none for no host
    contract."""
    var heartbeat_interval_ms: UInt64
    """How often a host heartbeats, in milliseconds."""
    var grace_ms: UInt64
    """How long a silent host stays registered before it is lost, in
    milliseconds."""
    var lost_retention_ms: UInt64
    """How long a lost host that holds no lease is remembered, in
    milliseconds."""
    var join_token_file: Optional[String]
    """The retired file of a shared pool token: accepted and not read."""
    var share_class: Optional[String]
    """A class that books part of a host, served beside `class_`, when the
    pool has one."""
    var prepare_timeout_ms: Optional[UInt64]
    """How long a whole-node lease may take to become ready, in milliseconds,
    when the pool sets it; none is the registry's default of ten minutes."""

    @staticmethod
    def from_table(var table: TomlValue) raises StartupError -> JoinedPool:
        """Reads the pool from the table of one `[[pool]]`, then checks it with
        `validate`. It reads the types of the keys and refuses the keys of a
        pool that launches, naming the key.
        """
        var head = _head_of(table)
        var s = Section(table^, head^)
        var kind = s.string("kind")
        if kind:
            if kind.value() != "joined":
                raise s.fail("kind", KIND_MUST)
        var launching = launching_keys()
        for key in launching:
            if s.has(key):
                raise s.fail(key, LAUNCHES_NOTHING)
        s.only(joined_keys())
        var name = s.required_string("name")
        var class_ = s.required_string("class")
        var shape = s.table("shape")
        if not shape:
            raise s.fail("shape", "required")
        var sh = Section(shape.value().copy(), s.head + "shape.")
        sh.only(joined_shape_keys())
        var cpu_millis = _needed(sh, "cpu_millis")
        var memory_bytes = _needed(sh, "memory_bytes")
        var gpus = UInt64(0)
        var given_gpus = sh.integer("gpus")
        if given_gpus:
            gpus = given_gpus.value()
        var gpu_class = sh.string("gpu_class")
        var capabilities = _capabilities_of(s)
        var most = s.integer("max_machines")
        if not most:
            raise s.fail("max_machines", "required")
        var percent = MemoryPercent.POOL_DEFAULT
        var given_percent = s.memory_percent()
        if given_percent:
            percent = given_percent.value()
        var exec = Optional[ExecMode]()
        var named = s.string("exec")
        if named and named.value() != "none":
            exec = _mode_of(named.value())
            if not exec:
                raise s.fail("exec", EXEC_MUST)
        var heartbeat = s.duration_or(
            "heartbeat_interval", DEFAULT_HEARTBEAT_INTERVAL_MS
        )
        var grace = s.duration_or("grace", DEFAULT_GRACE_MS)
        var retention = s.duration_or(
            "lost_retention", DEFAULT_LOST_RETENTION_MS
        )
        var token_file = s.path("join_token_file")
        var share = s.string("share_class")
        var prepare = s.duration("prepare_timeout")
        var pool = JoinedPool(
            name^,
            class_^,
            most.value(),
            cpu_millis,
            memory_bytes,
            percent,
            gpus,
            gpu_class^,
            capabilities^,
            exec^,
            heartbeat,
            grace,
            retention,
            token_file^,
            share^,
            prepare^,
        )
        _ = pool.validate()
        return pool^

    def validate(self) raises StartupError -> PoolSettings:
        """Checks every field and builds the registry's pool: the booked
        shape, the host contract, the timing, and the dedicated settings of a
        whole-node class with the pool's `prepare_timeout`. Nothing is read
        from disk.
        """
        var id = _provider_of(self.name)
        if not id:
            raise self._fail("name", ID_RULE)
        var class_id = _class_of(self.class_)
        if not class_id:
            raise self._fail("class", ID_RULE)
        var class_ = shipped_class(class_id.value().copy())
        if self.max_machines < 1 or self.max_machines > UInt64(MAX_MACHINES):
            raise self._fail(
                "max_machines", "must be from 1 to " + String(MAX_MACHINES)
            )
        _check_cap("cpu_millis", self.cpu_millis, UInt64(MAX_CPU_MILLIS), self)
        _check_cap(
            "memory_bytes", self.memory_bytes, UInt64(MAX_MEMORY_BYTES), self
        )
        _check_cap("gpus", self.gpus, UInt64(MAX_GPUS), self)
        var booked = Resources.default()
        try:
            booked = Resources.new(
                self.cpu_millis,
                self.memory_bytes,
                self.gpus,
                self.gpu_class.copy(),
            )
        except e:
            raise self._fail("shape", String(e))
        if not capabilities_fit(self.capabilities):
            raise self._fail("capabilities", String(CAPABILITIES_TOO_LONG))
        var shape = Shape.new(booked^, self.capabilities.copy())
        var pool = PoolSettings.new(
            id.value().copy(),
            class_.copy(),
            shape^,
            Optional[UInt64](self.max_machines),
        )
        pool = pool.copy().with_memory_percent(self.memory_percent)
        if self.exec:
            pool = pool.copy().with_exec(self.exec.value())
        if class_.admission().is_whole():
            var whole = WholeNode.dedicated(Optional[UInt64](self.max_machines))
            whole.regain_grace_ms = PATH_GRACE_MS
            try:
                pool = pool.copy().with_whole_node(whole)
            except e:
                raise self._fail("class", String(e))
        if self.share_class:
            try:
                var other = share_class(self.share_class.value())
                pool = pool.copy().with_share_class(other^)
            except e:
                raise self._fail("share_class", String(e))
        if self.prepare_timeout_ms:
            var current = pool.whole_node.copy()
            if not current:
                raise self._fail("prepare_timeout", String(PREPARES_NOTHING))
            var changed = current.value().copy()
            changed.prepare_timeout_ms = self.prepare_timeout_ms.value()
            try:
                pool = pool.copy().with_whole_node(changed)
            except e:
                raise self._fail("prepare_timeout", String(e))
        try:
            pool = pool.copy().with_timing(self.heartbeat_interval_ms, self.grace_ms)
        except e:
            raise self._fail("grace", "with heartbeat_interval: " + String(e))
        try:
            pool = pool.copy().with_lost_retention(self.lost_retention_ms)
        except e:
            raise self._fail("lost_retention", String(e))
        return pool^

    def _fail(self, key: String, reason: String) -> StartupError:
        """The refusal of `key` of this pool, under the head `pool "name": `."""
        return StartupError.at("pool " + quoted(self.name) + ": " + key, reason)


@fieldwise_init
struct JoinedRead(Copyable, Movable):
    """What the file reader takes from a joined `[[pool]]`: its name, the
    registry's pool, and a line for the start when the pool names
    `join_token_file`, which is not read."""

    var name: String
    """The pool's name."""
    var pool: PoolSettings
    """The registry's pool: it registers agents and launches nothing."""
    var ignored: List[String]
    """The lines for the start: one when `join_token_file` is named."""


def read_joined(var table: TomlValue) raises StartupError -> JoinedRead:
    """Reads the `[[pool]]` table of a joined pool for the file: the pool, and
    a line for the start when it names `join_token_file`, which is not read.
    The pool registers agents and launches nothing."""
    var joined = JoinedPool.from_table(table^)
    var pool = joined.validate()
    var ignored = List[String]()
    # Accepted and not read, with a warning, as Rust does
    # (crates/js-lease-server/src/file/joined.rs:363-367).
    if joined.join_token_file:
        var place = "pool " + quoted(joined.name) + ": join_token_file"
        ignored.append(retired_ignored(place))
    return JoinedRead(joined.name.copy(), pool^, ignored^)


def _check_cap(
    field: String, value: UInt64, most: UInt64, pool: JoinedPool
) raises StartupError:
    """Refuses a shape field above the wire's cap."""
    if value > most:
        raise pool._fail(
            "shape." + field, "is above the wire's cap of " + String(most)
        )


def _needed(mut sh: Section, key: String) raises StartupError -> UInt64:
    """The integer `key` of the shape, which the shape must give."""
    var value = sh.integer(key)
    if not value:
        raise sh.fail(key, "required")
    return value.value()


def _provider_of(name: String) -> Optional[ProviderId]:
    """The provider id `name` is, or none."""
    try:
        return Optional[ProviderId](ProviderId.new(name))
    except e:
        return None


def _class_of(name: String) -> Optional[ClassId]:
    """The class id `name` is, or none."""
    try:
        return Optional[ClassId](ClassId.new(name))
    except e:
        return None


def _provider_ok(name: String) -> Bool:
    """Whether `name` is a provider id."""
    return Bool(_provider_of(name))


def _head_of(table: TomlValue) -> String:
    """The head of the pool's messages: its name when it is a text that is a
    provider id, else `pool: `."""
    try:
        if table.has("name") and table.get("name").kind() == TomlKind.STRING:
            var name = table.get("name").as_string()
            if _provider_ok(name):
                return "pool " + quoted(name) + ": "
    except e:
        return String("pool: ")
    return String("pool: ")


def _mode_of(text: String) -> Optional[ExecMode]:
    """The mode `text` names, or none."""
    try:
        return Optional[ExecMode](ExecMode.parse(text))
    except e:
        return None


@fieldwise_init
struct _Entries(Copyable, Movable):
    """The text entries of a table of capabilities, in key order, or the
    first key whose value is not text."""

    var keys: List[String]
    var values: List[String]
    var bad: Optional[String]
    var broken: Optional[String]


def _entries(table: TomlValue) -> _Entries:
    """Reads every entry of `table` in sorted key order, stopping at the first
    value that is not text."""
    var out = _Entries(List[String](), List[String](), None, None)
    try:
        var keys = sorted_words(table.keys())
        for key in keys:
            if table.get(key).kind() != TomlKind.STRING:
                out.bad = key.copy()
                return out^
            out.keys.append(key.copy())
            out.values.append(table.get(key).as_string())
    except e:
        out.broken = String(e)
    return out^


def _capabilities_of(mut s: Section) raises StartupError -> TextMap:
    """The `capabilities` table: text values, as the agent pool file's
    `[capabilities]`."""
    var found = TextMap()
    var taken = s.table("capabilities")
    if not taken:
        return found^
    var entries = _entries(taken.value())
    if entries.broken:
        raise s.fail("capabilities", entries.broken.value())
    var at = 0
    while at < len(entries.keys):
        _ = found.insert(entries.keys[at].copy(), entries.values[at].copy())
        at += 1
    if entries.bad:
        raise s.fail("capabilities." + entries.bad.value(), "must be a string")
    return found^
