# =============================================================================
# report.mojo: what a flush or a prune found, as the log lines the server writes.
#
# The port of `report` and `log_minute` of crates/js-lease-server/src/usage_hub.rs
# and of the `error!` line of its `Usage::tick`: one info line for each node
# minute a flush closed, one warning for each node and minute that had readings
# dropped, and the failure if the sink had one.
#
# A line renders as `<LEVEL> <message>` and then ` <name>=<value>` for each
# field, the message first and the fields in the order given, as
# `js_jobs._log.render_line` writes them.
#
# Differences from the Rust code: Mojo code has no global subscriber, so the
# functions return the lines and the caller writes them wherever the server's
# log goes; a test reads them back by value. `js_jobs`'s log levels are two
# (warn, info); this module has the third the Rust lines use (error).
# =============================================================================

from js_usage import DroppedReadings, Flushed, PruneRan, drop_name


struct LineLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How loudly a line speaks: `LineLevel.Info`, `LineLevel.Warn` or
    `LineLevel.Error`."""

    var _v: UInt8

    comptime Info = LineLevel(_v=0)
    comptime Warn = LineLevel(_v=1)
    comptime Error = LineLevel(_v=2)

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    def name(self) -> String:
        """`INFO`, `WARN` or `ERROR`, as tracing writes the level."""
        if self._v == 0:
            return "INFO"
        if self._v == 1:
            return "WARN"
        return "ERROR"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name()`."""
        writer.write(self.name())


@fieldwise_init
struct Line(Copyable, Movable, Equatable, Writable):
    """One log line: its level and its text (the message and its fields)."""

    # How loudly the line speaks.
    var level: LineLevel
    # The message and ` <name>=<value>` for each field.
    var text: String

    def rendered(self) -> String:
        """`<LEVEL> <message> <name>=<value>...`."""
        return self.level.name() + " " + self.text

    def __eq__(self, other: Self) -> Bool:
        return self.level == other.level and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `rendered()`."""
        writer.write(self.rendered())


def _dropped_line(readings: DroppedReadings) -> Line:
    """The warning of the readings dropped in one wall minute of one host."""
    var total = UInt32(0)
    var why = String()
    for i in range(len(readings.reasons)):
        var count = readings.reasons.value_at(i)
        total += count
        if i > 0:
            why += ","
        why += drop_name(readings.reasons.key_at(i)) + "=" + String(count)
    return Line(
        LineLevel.Warn,
        "node readings dropped host="
        + String(readings.host)
        + " minute="
        + String(readings.minute)
        + " dropped="
        + String(total)
        + " reasons="
        + why,
    )


def report(flushed: Flushed) -> List[Line]:
    """The lines of what a flush found: one info line for each node minute it
    closed (`node minute`), the error of the sink's failure (`cannot write the
    usage rows`) when it had one, and one warning for each node and minute that
    had readings dropped (`node readings dropped`), the reasons in the order of
    their names' variants."""
    var out = List[Line]()
    if flushed.fault:
        out.append(
            Line(
                LineLevel.Error,
                "cannot write the usage rows error="
                + String(flushed.fault.value()),
            )
        )
    else:
        for i in range(len(flushed.closed)):
            ref closed = flushed.closed[i]
            out.append(
                Line(
                    LineLevel.Info,
                    "node minute host="
                    + String(closed.host)
                    + " minute="
                    + String(closed.minute.minute)
                    + " cpu_millis="
                    + String(closed.minute.cpu_millis)
                    + " ws_bytes="
                    + String(closed.minute.ws_max_bytes)
                    + " leases="
                    + String(closed.minute.leases),
                )
            )
    for i in range(len(flushed.dropped)):
        out.append(_dropped_line(flushed.dropped[i]))
    return out^


def prune_line(ran: PruneRan) -> Optional[Line]:
    """The error of a prune that failed (`cannot prune the usage store`), or
    nothing for one that did not."""
    if not ran.fault:
        return None
    return Optional[Line](
        Line(
            LineLevel.Error,
            "cannot prune the usage store error=" + String(ran.fault.value()),
        )
    )
