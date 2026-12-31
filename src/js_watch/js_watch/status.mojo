# =============================================================================
# status.mojo: the lease server's heartbeat and expected state, read from its
# status page.
#
# The port of crates/js-watch/src/status.rs. `Status` holds what the watcher
# uses of `GET /v1/pools`: for each pool its tick time, and the machines of
# every pool (orphans left out). `serde` is the Rust crate's reader of the
# page; here the shape is checked by hand (a name, a machine list and a host
# are required; the tick time and the scaler flag may be absent), and any
# fault is the one refusal `the status page is not the pools JSON`.
# =============================================================================

from json import JsonValue, parse_json_value
from js_alert import Header, HttpAnswer, Plain, UrlError, check, http_call

# The most bytes of status page read.
comptime _PAGE_LIMIT: Int = 8 * 1024 * 1024


@fieldwise_init
struct PoolBeat(Copyable, Movable, Equatable):
    """A pool's heartbeat as the server shows it."""

    var tick_ms: Optional[UInt64]
    """The time of the server's last finished scaler tick for the pool, in the
    server's own milliseconds; none for a pool that has no scaler and, for one
    that has, only before its first tick."""
    var scaler: Bool
    """Whether the pool has a scaler, so that its tick time must move. A
    server that predates this field shows `False`, and the watcher then relies
    on having seen a tick."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both show the same tick time and scaler flag."""
        return same_tick(self.tick_ms, other.tick_ms) and self.scaler == other.scaler

    def __ne__(self, other: Self) -> Bool:
        """Whether the beats differ."""
        return not (self == other)


def same_tick(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    """Whether two optional tick times are both none or both the same."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


@fieldwise_init
struct Machine(Copyable, Movable, Equatable):
    """A machine the server's records hold."""

    var host: String
    """The name the server gave it, which the cloud instance carries."""
    var provider_id: Optional[String]
    """The cloud's id for it, once the cloud has given one. Until then the
    machine is known by its name alone."""

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same machine."""
        if self.host != other.host:
            return False
        if self.provider_id and other.provider_id:
            return self.provider_id.value() == other.provider_id.value()
        return (not self.provider_id) and (not other.provider_id)

    def __ne__(self, other: Self) -> Bool:
        """Whether the machines differ."""
        return not (self == other)


struct Status(Copyable, Movable, Equatable):
    """What the status page says that the watcher uses: the heartbeat of each
    pool, by name, and the machines the server's records hold."""

    var machines: List[Machine]
    """The machines of every pool, in the order of the page; orphans left
    out."""
    var _names: List[String]
    var _beats: List[PoolBeat]

    def __init__(out self):
        """A status with no pool and no machine."""
        self.machines = List[Machine]()
        self._names = List[String]()
        self._beats = List[PoolBeat]()

    def set_beat(mut self, pool: String, beat: PoolBeat):
        """Shows `pool` with `beat`; a name repeated keeps the last."""
        var at = 0
        while at < len(self._names) and self._names[at] < pool:
            at += 1
        if at < len(self._names) and self._names[at] == pool:
            self._beats[at] = beat.copy()
            return
        self._names.insert(at, pool.copy())
        self._beats.insert(at, beat.copy())

    def add_machine(mut self, host: String, provider_id: Optional[String]):
        """Adds a machine after the ones already held."""
        self.machines.append(Machine(host.copy(), provider_id.copy()))

    def pools(self) -> List[String]:
        """The names of the pools, in ascending order."""
        return self._names.copy()

    def beat(self, pool: String) -> Optional[PoolBeat]:
        """The heartbeat of `pool`, or none when the page does not list it."""
        for i in range(len(self._names)):
            if self._names[i] == pool:
                return Optional[PoolBeat](self._beats[i].copy())
        return None

    def __eq__(self, other: Self) -> Bool:
        """Whether both show the same pools, beats and machines."""
        if self._names != other._names or len(self.machines) != len(other.machines):
            return False
        for i in range(len(self._beats)):
            if self._beats[i] != other._beats[i]:
                return False
        for i in range(len(self.machines)):
            if self.machines[i] != other.machines[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        """Whether the statuses differ."""
        return not (self == other)


@fieldwise_init
struct StatusError(Copyable, Movable, Equatable, Writable):
    """The status could not be read. The words hold no secret."""

    var message: String
    """The words."""

    def __eq__(self, other: Self) -> Bool:
        """Whether the words are equal."""
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the words differ."""
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the words."""
        writer.write(self.message)


trait StatusSource(Movable, Deinitable):
    """Where the watcher reads the server's status."""

    def read(self) raises StatusError -> Status:
        """The status now. Raises `StatusError` when the page is not reachable
        or not the pools JSON."""
        ...


def _tick(pool: JsonValue) raises -> Optional[UInt64]:
    """`last_tick_ms` of a pool: absent or null is none; anything but a
    whole number of 0 or more is a fault."""
    if not pool.has("last_tick_ms"):
        return None
    var value = pool.get("last_tick_ms")
    if value.is_null():
        return None
    if not value.is_integral_number() or value.serialize().startswith("-"):
        raise Error("the tick time is not a u64")
    return Optional[UInt64](value.as_uint64())


def _provider_id(machine: JsonValue) raises -> Optional[String]:
    """`provider_id` of a machine: absent or null is none; a string is it."""
    if not machine.has("provider_id"):
        return None
    var value = machine.get("provider_id")
    if value.is_null():
        return None
    return Optional[String](value.as_string())


def _page(body: String) raises -> Status:
    """The status of `body`, or a raise for any fault of shape."""
    var status = Status()
    var pools = parse_json_value(body).get("pools")
    if not pools.is_array():
        raise Error("pools is not a list")
    for i in range(pools.array_len()):
        var pool = pools.element_at(i)
        var name = pool.get("name").as_string()
        var machines = pool.get("machines")
        if not machines.is_array():
            raise Error("machines is not a list")
        var scaler = False
        if pool.has("scaler"):
            scaler = pool.get("scaler").as_bool()
        status.set_beat(name, PoolBeat(_tick(pool), scaler))
        for j in range(machines.array_len()):
            var machine = machines.element_at(j)
            status.add_machine(machine.get("host").as_string(), _provider_id(machine))
    return status^


def parse_status(body: String) raises StatusError -> Status:
    """The status in the body of `GET /v1/pools`. Raises `the status page is
    not the pools JSON` for a body that is not that JSON."""
    try:
        return _page(body)
    except:
        raise StatusError("the status page is not the pools JSON")


struct HttpStatus(StatusSource, Movable):
    """The status read from `GET /v1/pools` of the lease server."""

    var _url: String
    var _https: Bool
    var _limit_ns: UInt64

    def __init__(out self, url: String, limit_ns: UInt64) raises UrlError:
        """A reader of `url`; each read is bound by `limit_ns`. The page takes
        no token and the request carries none, so plain `http://` to a private
        address is allowed. Raises the `UrlError` when the URL is unusable."""
        self._https = check(url, Plain.Any)
        self._url = url.copy()
        self._limit_ns = limit_ns

    def read(self) raises StatusError -> Status:
        """Reads the page: the status, or a `StatusError` whose words are
        `the status page could not be read` (no answer, or a body past 8 MiB),
        `the status page answered <code>` (any status but 200) or `the status
        page is not the pools JSON`. None repeats what the server said."""
        var answer: HttpAnswer
        try:
            answer = http_call(self._url, self._https, self._limit_ns, List[Header](), None, _PAGE_LIMIT)
        except:
            raise StatusError("the status page could not be read")
        if answer.status != 200:
            raise StatusError(String("the status page answered ", answer.status))
        return parse_status(answer.text())
