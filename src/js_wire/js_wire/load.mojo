# =============================================================================
# load.mojo: what a host measured about itself: `NodeLoad`, the optional
# per-minute load a heartbeat may carry.
#
# The port of crates/js-agent-wire/src/load.rs.
#
# The load is telemetry. A bad one never costs the beat around it, at two
# levels: decoding drops a structurally bad load (the heartbeat reads as if it
# carried none, `lenient_load`) or a structurally bad record, and
# `NodeLoad.vet` drops a record that breaks a rule and fails only for a bad
# scalar.
#
# Reading is not serde's derive: it is the hand-written reader of the Rust
# file. A member that is not a number of its type reads as absent (an
# optional) or drops the load (a required one); a list that is not an array
# is empty and one `malformed`; an element that does not decode is dropped.
# A number is a JSON integer of digits alone that fits its type, as
# `serde_json::Value::as_u64` reads one. A member named twice keeps its last
# value, as `serde_json::Map::insert` does.
#
# Minute indexes run from 0 to `TAIL_MINUTE`; the last one means "that minute
# or later".
#
# Differs from Rust: `lease_parts` returns a `LeaseParts` (term, seq), not a
# tuple; Rust's `Option` return is an `Optional`; a load has no `==` here, the
# tests compare encodings and fields.
# =============================================================================

from json import JSON_ARRAY, JSON_BOOL, JSON_NUMBER, JSON_OBJECT, JSON_STRING, JsonValue

from .check import At, in_range
from .codec import (
    DecodeError,
    Sep,
    begin_array,
    begin_object,
    end_array,
    end_object,
    item,
    member,
    put_bool,
    put_opt_u64,
    put_string,
    put_u64,
    text_of,
    write_string,
    write_u64,
)
from .error import ValidationError
from .refusal import INVALID_HEARTBEAT
from .limits import (
    MAX_LEASE_REF_LEN,
    MAX_MEMORY_BYTES,
    TAIL_MINUTE,
    MAX_LOAD_LEASES,
    MAX_LOAD_MINUTES,
    MAX_LOAD_SECONDS,
)


@fieldwise_init
struct LeaseParts(ImplicitlyCopyable, Copyable, Movable):
    """The two numbers of a lease id of the root form `term-seq`."""

    var term: UInt64
    var seq: UInt64


def _canonical_u64(text: String) -> Optional[UInt64]:
    """A canonical decimal `u64`: digits alone, no leading zero except `0`
    itself, that fits."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    if n == 0 or n > 20:
        return None
    if n > 1 and bytes[0] == 0x30:
        return None
    var acc: UInt64 = 0
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return None
        var d = UInt64(b - 0x30)
        if acc > (UInt64.MAX - d) // 10:
            return None
        acc = acc * 10 + d
    return acc


def lease_parts(text: String) -> Optional[LeaseParts]:
    """Reads a lease id of the root form `term-seq`: two canonical decimal
    `u64` joined by a dash, with no sign, space, leading zero (except `0`
    itself) or other character. Returns its two numbers, or none for anything
    else. This is the only parser of a lease id on the wire."""
    if text.byte_length() > MAX_LEASE_REF_LEN:
        return None
    var dash = text.find("-").or_else(-1)
    if dash < 0:
        return None
    var term = _canonical_u64(String(text[byte=0:dash]))
    var seq = _canonical_u64(String(text[byte = dash + 1 :]))
    if term and seq:
        return LeaseParts(term.value(), seq.value())
    return None


struct LoadDrops(Copyable, Movable, Equatable):
    """How many records decoding and `NodeLoad.vet` dropped, by reason."""

    # Records that did not decode, and lists that were not arrays.
    var malformed: UInt32
    # Records that broke a rule.
    var invalid: UInt32
    # Records that repeated an earlier one.
    var duplicate: UInt32
    # Records past the cap of their list.
    var over_cap: UInt32

    def __init__(out self, malformed: UInt32 = 0, invalid: UInt32 = 0, duplicate: UInt32 = 0, over_cap: UInt32 = 0):
        self.malformed = malformed
        self.invalid = invalid
        self.duplicate = duplicate
        self.over_cap = over_cap

    def __eq__(self, other: Self) -> Bool:
        return (
            self.malformed == other.malformed
            and self.invalid == other.invalid
            and self.duplicate == other.duplicate
            and self.over_cap == other.over_cap
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def total(self) -> UInt32:
        """Every drop, summed without overflow."""
        return sat_add(sat_add(sat_add(self.malformed, self.invalid), self.duplicate), self.over_cap)


def sat_add(a: UInt32, b: UInt32) -> UInt32:
    """`a + b`, stopping at `UInt32.MAX`."""
    var sum = UInt64(a) + UInt64(b)
    if sum > 4294967295:
        return UInt32.MAX
    return UInt32(sum)


@fieldwise_init
struct LeaseMinute(Copyable, Movable):
    """One closed minute of one lease."""

    # The lease, in the form `lease_parts` reads.
    var lease_id: String
    # The minute since the lease's start, 0 to `TAIL_MINUTE` (the last means
    # that minute or later).
    var minute: UInt16
    # Mean CPU over the observed span, in thousandths of a core. Not above the
    # peak.
    var cpu_mean_millis: UInt32
    # The highest CPU rate of any window in the minute, in thousandths of a
    # core.
    var cpu_peak_window_millis: UInt32
    # The largest working set seen in the minute, in bytes. At most
    # `MAX_MEMORY_BYTES`.
    var ws_max_bytes: UInt64

    def write_json(self, mut buf: List[UInt8]):
        """Writes the record's five members."""
        var sep = begin_object(buf)
        put_string(buf, sep, "lease_id", self.lease_id)
        put_u64(buf, sep, "minute", UInt64(self.minute))
        put_u64(buf, sep, "cpu_mean_millis", UInt64(self.cpu_mean_millis))
        put_u64(buf, sep, "cpu_peak_window_millis", UInt64(self.cpu_peak_window_millis))
        put_u64(buf, sep, "ws_max_bytes", self.ws_max_bytes)
        end_object(buf)


@fieldwise_init
struct LeaseClock(Copyable, Movable):
    """When one lease started."""

    # The lease, in the form `lease_parts` reads.
    var lease_id: String
    # The start on the agent's monotonic clock, in microseconds; not after
    # `NodeLoad.mono_usec`.
    var started_mono_usec: UInt64

    def write_json(self, mut buf: List[UInt8]):
        """Writes the record's two members."""
        var sep = begin_object(buf)
        put_string(buf, sep, "lease_id", self.lease_id)
        put_u64(buf, sep, "started_mono_usec", self.started_mono_usec)
        end_object(buf)


struct NodeLoad(Copyable, Movable):
    """What a host measured, as of one reading of its monotonic clock. Build
    one with the four required counters and set the rest."""

    # The reading's sequence number, required.
    var seq: UInt64
    # The agent's monotonic clock at the reading, in microseconds, required.
    var mono_usec: UInt64
    # Cumulative CPU time of the cgroup that holds every action, in
    # microseconds, required.
    var cpu_usage_usec: UInt64
    # The whole host's cumulative CPU busy time, in microseconds. Optional.
    var host_cpu_usec: Optional[UInt64]
    # How long some task of the host waited for a CPU, in microseconds, in
    # all: the `some` total of `/proc/pressure/cpu`. Optional.
    var host_cpu_pressure_some_usec: Optional[UInt64]
    # How many times the kernel's OOM killer ran for the actions cgroup's own
    # limit since the group was made. Optional.
    var actions_oom_events: Optional[UInt64]
    # Memory in use by the actions, in bytes, required. At most
    # `MAX_MEMORY_BYTES`.
    var working_set_bytes: UInt64
    # Active file cache, in bytes. At most `MAX_MEMORY_BYTES`.
    var active_file_bytes: UInt64
    # The whole host's non-file memory, in bytes. At most `MAX_MEMORY_BYTES`.
    # Optional.
    var host_nonfile_bytes: Optional[UInt64]
    # The whole host's swap in use, in bytes. At most `MAX_MEMORY_BYTES`.
    # Optional.
    var host_swap_used_bytes: Optional[UInt64]
    # What the jobs hold, in bytes. At most `MAX_MEMORY_BYTES`. Optional.
    var jobs_memory_bytes: Optional[UInt64]
    # What the host holds outside the jobs, in bytes. At most
    # `MAX_MEMORY_BYTES`. Optional.
    var nonjob_memory_bytes: Optional[UInt64]
    # The agent process's own resident memory, in bytes. At most
    # `MAX_MEMORY_BYTES`. Optional.
    var agent_rss_bytes: Optional[UInt64]
    # Whether the actions cgroup has a CPU limit.
    var actions_cpu_limited: Bool
    # Lease ids that ran for the whole window since the previous reading. At
    # most `MAX_LOAD_LEASES`.
    var covered: List[String]
    # When each lease started, on the agent's monotonic clock. At most
    # `MAX_LOAD_LEASES`.
    var clocks: List[LeaseClock]
    # Closed lease-minutes. At most `MAX_LOAD_MINUTES`.
    var minutes: List[LeaseMinute]
    # Busy CPU of the whole host over each interval between two of the agent's
    # one-second samples, in thousandths of a core, oldest first. At most
    # `MAX_LOAD_SECONDS`.
    var second_cpu_millis: List[UInt32]
    # The share of each of those intervals in which some task of the host
    # waited for a CPU, in thousandths, at most 1000, oldest first. At most
    # `MAX_LOAD_SECONDS`.
    var second_cpu_pressure_some_permille: List[UInt16]
    # What decoding and `vet` dropped. Never on the wire.
    var dropped: LoadDrops

    def __init__(out self, seq: UInt64, mono_usec: UInt64, cpu_usage_usec: UInt64, working_set_bytes: UInt64):
        self.seq = seq
        self.mono_usec = mono_usec
        self.cpu_usage_usec = cpu_usage_usec
        self.host_cpu_usec = None
        self.host_cpu_pressure_some_usec = None
        self.actions_oom_events = None
        self.working_set_bytes = working_set_bytes
        self.active_file_bytes = 0
        self.host_nonfile_bytes = None
        self.host_swap_used_bytes = None
        self.jobs_memory_bytes = None
        self.nonjob_memory_bytes = None
        self.agent_rss_bytes = None
        self.actions_cpu_limited = False
        self.covered = List[String]()
        self.clocks = List[LeaseClock]()
        self.minutes = List[LeaseMinute]()
        self.second_cpu_millis = List[UInt32]()
        self.second_cpu_pressure_some_permille = List[UInt16]()
        self.dropped = LoadDrops()

    def node_cpu_usec(self) -> UInt64:
        """The counter a receiver reads the host's CPU busy time from:
        `host_cpu_usec` when the agent sends it, else `cpu_usage_usec`."""
        if self.host_cpu_usec:
            return self.host_cpu_usec.value()
        return self.cpu_usage_usec

    def node_memory_bytes(self) -> Tuple[UInt64, UInt64]:
        """The memory a receiver reads as the host's in use, and the active
        file pages in it: `host_nonfile_bytes` and none when the agent sends
        it, else `working_set_bytes` and `active_file_bytes`."""
        if self.host_nonfile_bytes:
            return (self.host_nonfile_bytes.value(), UInt64(0))
        return (self.working_set_bytes, self.active_file_bytes)

    def vet(mut self) raises ValidationError:
        """Drops the records that break a rule and counts them in `dropped`.
        Fails only for a scalar out of range; the receiver then discards the
        load and keeps the heartbeat. Calling it twice changes nothing the
        second time."""
        var at = At("heartbeat.load", INVALID_HEARTBEAT)
        var max = MAX_MEMORY_BYTES
        in_range(at.at("heartbeat.load.working_set_bytes"), self.working_set_bytes, 0, max)
        in_range(at.at("heartbeat.load.active_file_bytes"), self.active_file_bytes, 0, max)
        if self.host_nonfile_bytes:
            in_range(at.at("heartbeat.load.host_nonfile_bytes"), self.host_nonfile_bytes.value(), 0, max)
        if self.host_swap_used_bytes:
            in_range(at.at("heartbeat.load.host_swap_used_bytes"), self.host_swap_used_bytes.value(), 0, max)
        if self.jobs_memory_bytes:
            in_range(at.at("heartbeat.load.jobs_memory_bytes"), self.jobs_memory_bytes.value(), 0, max)
        if self.nonjob_memory_bytes:
            in_range(at.at("heartbeat.load.nonjob_memory_bytes"), self.nonjob_memory_bytes.value(), 0, max)
        if self.agent_rss_bytes:
            in_range(at.at("heartbeat.load.agent_rss_bytes"), self.agent_rss_bytes.value(), 0, max)
        var mono = self.mono_usec

        var kept = _cut(len(self.second_cpu_millis), MAX_LOAD_SECONDS, self.dropped)
        while len(self.second_cpu_millis) > kept:
            _ = self.second_cpu_millis.pop()

        # A pressure value is a share of the interval, so one above 1000 is a
        # broken sender, and the list goes whole: a list with a hole in it
        # pairs with nothing.
        var hole = False
        for p in self.second_cpu_pressure_some_permille:
            if p > 1000:
                hole = True
        if hole:
            self.second_cpu_pressure_some_permille.clear()
            self.dropped.invalid = sat_add(self.dropped.invalid, 1)
        kept = _cut(len(self.second_cpu_pressure_some_permille), MAX_LOAD_SECONDS, self.dropped)
        while len(self.second_cpu_pressure_some_permille) > kept:
            _ = self.second_cpu_pressure_some_permille.pop()

        var seen = List[String]()
        kept = _cut(len(self.minutes), MAX_LOAD_MINUTES, self.dropped)
        var minutes = List[LeaseMinute]()
        for i in range(kept):
            var m = self.minutes[i].copy()
            var key = m.lease_id + "/" + String(m.minute)
            if (
                not _lease_ok(m.lease_id)
                or m.minute > TAIL_MINUTE
                or m.ws_max_bytes > max
                or m.cpu_mean_millis > m.cpu_peak_window_millis
            ):
                self.dropped.invalid = sat_add(self.dropped.invalid, 1)
            elif _contains(seen, key):
                self.dropped.duplicate = sat_add(self.dropped.duplicate, 1)
            else:
                seen.append(key)
                minutes.append(m^)
        self.minutes = minutes^

        seen = List[String]()
        kept = _cut(len(self.clocks), MAX_LOAD_LEASES, self.dropped)
        var clocks = List[LeaseClock]()
        for i in range(kept):
            var c = self.clocks[i].copy()
            if not _lease_ok(c.lease_id) or c.started_mono_usec > mono:
                self.dropped.invalid = sat_add(self.dropped.invalid, 1)
            elif _contains(seen, c.lease_id):
                self.dropped.duplicate = sat_add(self.dropped.duplicate, 1)
            else:
                seen.append(c.lease_id.copy())
                clocks.append(c^)
        self.clocks = clocks^

        seen = List[String]()
        kept = _cut(len(self.covered), MAX_LOAD_LEASES, self.dropped)
        var covered = List[String]()
        for i in range(kept):
            var id = self.covered[i].copy()
            if not _lease_ok(id):
                self.dropped.invalid = sat_add(self.dropped.invalid, 1)
            elif _contains(seen, id):
                self.dropped.duplicate = sat_add(self.dropped.duplicate, 1)
            else:
                seen.append(id.copy())
                covered.append(id^)
        self.covered = covered^

    @staticmethod
    def from_value(v: JsonValue) -> Optional[Self]:
        """Reads a load from JSON already parsed, or none when it is not an
        object or lacks a required scalar. Bad records are dropped and
        counted."""
        if v.kind != JSON_OBJECT:
            return None
        var seq = _number(v, "seq")
        var mono = _number(v, "mono_usec")
        var cpu = _number(v, "cpu_usage_usec")
        var ws = _number(v, "working_set_bytes")
        if not (seq and mono and cpu and ws):
            return None
        var out = Self(seq.value(), mono.value(), cpu.value(), ws.value())
        out.covered = _read_covered(v, out.dropped)
        out.clocks = _read_clocks(v, out.dropped)
        out.minutes = _read_minutes(v, out.dropped)
        out.second_cpu_millis = _read_millis(v, out.dropped)
        out.second_cpu_pressure_some_permille = _read_permille(v, out.dropped)
        out.host_cpu_usec = _number(v, "host_cpu_usec")
        out.host_cpu_pressure_some_usec = _number(v, "host_cpu_pressure_some_usec")
        out.actions_oom_events = _number(v, "actions_oom_events")
        var active = _number(v, "active_file_bytes")
        if active:
            out.active_file_bytes = active.value()
        out.host_nonfile_bytes = _number(v, "host_nonfile_bytes")
        out.host_swap_used_bytes = _number(v, "host_swap_used_bytes")
        out.jobs_memory_bytes = _number(v, "jobs_memory_bytes")
        out.nonjob_memory_bytes = _number(v, "nonjob_memory_bytes")
        out.agent_rss_bytes = _number(v, "agent_rss_bytes")
        var at = _find(v, "actions_cpu_limited")
        if at >= 0 and v.children[at].kind == JSON_BOOL:
            out.actions_cpu_limited = v.children[at].bool_val
        return out^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """`from_value`, refusing what it reads as none."""
        var got = Self.from_value(v)
        if not got:
            raise DecodeError("invalid load")
        return got.take()

    def write_json(self, mut buf: List[UInt8]):
        """Writes the load as serde writes it: members in declaration order,
        an absent optional and an empty list left out, `dropped` never."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "seq", self.seq)
        put_u64(buf, sep, "mono_usec", self.mono_usec)
        put_u64(buf, sep, "cpu_usage_usec", self.cpu_usage_usec)
        put_opt_u64(buf, sep, "host_cpu_usec", self.host_cpu_usec)
        put_opt_u64(buf, sep, "host_cpu_pressure_some_usec", self.host_cpu_pressure_some_usec)
        put_opt_u64(buf, sep, "actions_oom_events", self.actions_oom_events)
        put_u64(buf, sep, "working_set_bytes", self.working_set_bytes)
        put_u64(buf, sep, "active_file_bytes", self.active_file_bytes)
        put_opt_u64(buf, sep, "host_nonfile_bytes", self.host_nonfile_bytes)
        put_opt_u64(buf, sep, "host_swap_used_bytes", self.host_swap_used_bytes)
        put_opt_u64(buf, sep, "jobs_memory_bytes", self.jobs_memory_bytes)
        put_opt_u64(buf, sep, "nonjob_memory_bytes", self.nonjob_memory_bytes)
        put_opt_u64(buf, sep, "agent_rss_bytes", self.agent_rss_bytes)
        put_bool(buf, sep, "actions_cpu_limited", self.actions_cpu_limited)
        if len(self.covered) > 0:
            member(buf, sep, "covered")
            var inner = begin_array(buf)
            for id in self.covered:
                item(buf, inner)
                write_string(buf, id)
            end_array(buf)
        if len(self.clocks) > 0:
            member(buf, sep, "clocks")
            var inner = begin_array(buf)
            for c in self.clocks:
                item(buf, inner)
                c.write_json(buf)
            end_array(buf)
        if len(self.minutes) > 0:
            member(buf, sep, "minutes")
            var inner = begin_array(buf)
            for m in self.minutes:
                item(buf, inner)
                m.write_json(buf)
            end_array(buf)
        if len(self.second_cpu_millis) > 0:
            member(buf, sep, "second_cpu_millis")
            var inner = begin_array(buf)
            for n in self.second_cpu_millis:
                item(buf, inner)
                write_u64(buf, UInt64(n))
            end_array(buf)
        if len(self.second_cpu_pressure_some_permille) > 0:
            member(buf, sep, "second_cpu_pressure_some_permille")
            var inner = begin_array(buf)
            for n in self.second_cpu_pressure_some_permille:
                item(buf, inner)
                write_u64(buf, UInt64(n))
            end_array(buf)
        end_object(buf)

    def encode(self) -> String:
        """The load as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)


def _cut(length: Int, cap: Int, mut drops: LoadDrops) -> Int:
    """How many records of a list of `length` stay under `cap`; the excess is
    counted as `over_cap`."""
    if length <= cap:
        return length
    var excess = UInt32.MAX
    if length - cap < 4294967295:
        excess = UInt32(length - cap)
    drops.over_cap = sat_add(drops.over_cap, excess)
    return cap


def _lease_ok(id: String) -> Bool:
    """Whether `id` is a lease id of the root form."""
    if lease_parts(id):
        return True
    return False


def _contains(seen: List[String], key: String) -> Bool:
    """Whether `key` is among `seen`."""
    for s in seen:
        if s == key:
            return True
    return False


def lenient_load(v: JsonValue) -> Optional[NodeLoad]:
    """Decodes a heartbeat's `load` leniently: anything that is not a
    well-formed load reads as none, so a bad load never fails the heartbeat
    around it."""
    return NodeLoad.from_value(v)


# ---- reading ---------------------------------------------------------------


def _find(obj: JsonValue, key: StringSlice) -> Int:
    """The index of the last member named `key`, or -1."""
    var found = -1
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            found = i
    return found


def _as_u64(v: JsonValue) -> Optional[UInt64]:
    """`v` as a `u64`, as `serde_json::Value::as_u64` reads it: a JSON number
    of digits alone that fits."""
    if v.kind != JSON_NUMBER:
        return None
    var bytes = v.text.as_bytes()
    if len(bytes) == 0:
        return None
    var acc: UInt64 = 0
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return None
        var d = UInt64(b - 0x30)
        if acc > (UInt64.MAX - d) // 10:
            return None
        acc = acc * 10 + d
    return acc


def _number(obj: JsonValue, key: StringSlice) -> Optional[UInt64]:
    """The member `key` as a `u64`, or none."""
    var at = _find(obj, key)
    if at < 0:
        return None
    return _as_u64(obj.children[at])


def _text(obj: JsonValue, key: StringSlice) -> Optional[String]:
    """The member `key` as a string, or none."""
    var at = _find(obj, key)
    if at < 0 or obj.children[at].kind != JSON_STRING:
        return None
    return obj.children[at].text.copy()


def _small(obj: JsonValue, key: StringSlice, max: UInt64) -> Optional[UInt64]:
    """The member `key` as a `u64` of at most `max`, or none."""
    var n = _number(obj, key)
    if n and n.value() <= max:
        return n
    return None


def _read_clock(v: JsonValue) -> Optional[LeaseClock]:
    if v.kind != JSON_OBJECT:
        return None
    var id = _text(v, "lease_id")
    var started = _number(v, "started_mono_usec")
    if id and started:
        return LeaseClock(id.take(), started.value())
    return None


def _read_minute(v: JsonValue) -> Optional[LeaseMinute]:
    if v.kind != JSON_OBJECT:
        return None
    var id = _text(v, "lease_id")
    var minute = _small(v, "minute", UInt64(UInt16.MAX))
    var mean = _small(v, "cpu_mean_millis", UInt64(UInt32.MAX))
    var peak = _small(v, "cpu_peak_window_millis", UInt64(UInt32.MAX))
    var ws = _number(v, "ws_max_bytes")
    if id and minute and mean and peak and ws:
        return LeaseMinute(
            id.take(),
            UInt16(minute.value()),
            UInt32(mean.value()),
            UInt32(peak.value()),
            ws.value(),
        )
    return None


def _array_at(obj: JsonValue, key: StringSlice, mut drops: LoadDrops) -> Int:
    """The index of the array member `key`; -1 when it is absent, or when it
    is not an array (one `malformed`)."""
    var at = _find(obj, key)
    if at < 0:
        return -1
    if obj.children[at].kind != JSON_ARRAY:
        drops.malformed = sat_add(drops.malformed, 1)
        return -1
    return at


def _read_covered(obj: JsonValue, mut drops: LoadDrops) -> List[String]:
    """The `covered` list: strings. An element past the cap is `over_cap`,
    one that is not a string `malformed`."""
    var out = List[String]()
    var at = _array_at(obj, "covered", drops)
    if at < 0:
        return out^
    for i in range(len(obj.children[at].children)):
        if len(out) >= MAX_LOAD_LEASES:
            drops.over_cap = sat_add(drops.over_cap, 1)
        elif obj.children[at].children[i].kind == JSON_STRING:
            out.append(obj.children[at].children[i].text.copy())
        else:
            drops.malformed = sat_add(drops.malformed, 1)
    return out^


def _read_clocks(obj: JsonValue, mut drops: LoadDrops) -> List[LeaseClock]:
    """The `clocks` list."""
    var out = List[LeaseClock]()
    var at = _array_at(obj, "clocks", drops)
    if at < 0:
        return out^
    for i in range(len(obj.children[at].children)):
        if len(out) >= MAX_LOAD_LEASES:
            drops.over_cap = sat_add(drops.over_cap, 1)
        else:
            var got = _read_clock(obj.children[at].children[i])
            if got:
                out.append(got.take())
            else:
                drops.malformed = sat_add(drops.malformed, 1)
    return out^


def _read_minutes(obj: JsonValue, mut drops: LoadDrops) -> List[LeaseMinute]:
    """The `minutes` list."""
    var out = List[LeaseMinute]()
    var at = _array_at(obj, "minutes", drops)
    if at < 0:
        return out^
    for i in range(len(obj.children[at].children)):
        if len(out) >= MAX_LOAD_MINUTES:
            drops.over_cap = sat_add(drops.over_cap, 1)
        else:
            var got = _read_minute(obj.children[at].children[i])
            if got:
                out.append(got.take())
            else:
                drops.malformed = sat_add(drops.malformed, 1)
    return out^


def _read_millis(obj: JsonValue, mut drops: LoadDrops) -> List[UInt32]:
    """The `second_cpu_millis` list: numbers that fit a `u32`."""
    var out = List[UInt32]()
    var at = _array_at(obj, "second_cpu_millis", drops)
    if at < 0:
        return out^
    for i in range(len(obj.children[at].children)):
        if len(out) >= MAX_LOAD_SECONDS:
            drops.over_cap = sat_add(drops.over_cap, 1)
        else:
            var n = _as_u64(obj.children[at].children[i])
            if n and n.value() <= UInt64(UInt32.MAX):
                out.append(UInt32(n.value()))
            else:
                drops.malformed = sat_add(drops.malformed, 1)
    return out^


def _read_permille(obj: JsonValue, mut drops: LoadDrops) -> List[UInt16]:
    """The `second_cpu_pressure_some_permille` list: numbers that fit a
    `u16`."""
    var out = List[UInt16]()
    var at = _array_at(obj, "second_cpu_pressure_some_permille", drops)
    if at < 0:
        return out^
    for i in range(len(obj.children[at].children)):
        if len(out) >= MAX_LOAD_SECONDS:
            drops.over_cap = sat_add(drops.over_cap, 1)
        else:
            var n = _as_u64(obj.children[at].children[i])
            if n and n.value() <= UInt64(UInt16.MAX):
                out.append(UInt16(n.value()))
            else:
                drops.malformed = sat_add(drops.malformed, 1)
    return out^
