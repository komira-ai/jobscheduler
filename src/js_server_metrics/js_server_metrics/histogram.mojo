# =============================================================================
# histogram.mojo: a histogram of durations over fixed buckets, which the
# duration families of the scrape are written from, and the bounds of each.
#
# The port of `Bound`, the bounds lists (`QUEUE_WAIT`, `JOB_PASS`,
# `SUBMIT_PHASE`, `JOB_START`, `REQUEST`) and `Histogram` of
# crates/js-lease-server/src/metrics.rs, histogram.rs, start.rs and requests.rs,
# and the text of `histogram` and `series` of render.rs and requests.rs.
#
# Differences from the Rust code:
# - A duration is nanoseconds. The bucket is the first bound with
#   `value <= bound`, compared as exact integers, and a value above every
#   bound is in the last slot, which is `+Inf`; the sum is kept in whole
#   microseconds (an observation adds its microseconds, truncated, and the sum
#   stops at `UInt64.MAX`), and written as seconds once.
# - The counters are plain integers: the recorder keeps a histogram under its
#   own lock.
# =============================================================================

from .text import family, seconds_us


@fieldwise_init
struct Bound(Copyable, Movable):
    """One histogram bucket: its upper bound, inclusive, in nanoseconds, and
    that bound as the `le` label says it."""

    var upto_ns: UInt64
    """The bound, in nanoseconds."""
    var le: String
    """The bound as the text writes it."""


def _ms(millis: UInt64, le: String) -> Bound:
    return Bound(millis * 1_000_000, le)


def _us(micros: UInt64, le: String) -> Bound:
    return Bound(micros * 1000, le)


def queue_wait_bounds() -> List[Bound]:
    """The buckets of the queue wait: from a second to a day."""
    var out = List[Bound]()
    out.append(_ms(1_000, "1"))
    out.append(_ms(5_000, "5"))
    out.append(_ms(30_000, "30"))
    out.append(_ms(60_000, "60"))
    out.append(_ms(300_000, "300"))
    out.append(_ms(900_000, "900"))
    out.append(_ms(3_600_000, "3600"))
    out.append(_ms(14_400_000, "14400"))
    out.append(_ms(86_400_000, "86400"))
    return out^


def job_pass_bounds() -> List[Bound]:
    """The buckets of a job pass: from a millisecond to five seconds."""
    var out = List[Bound]()
    out.append(_ms(1, "0.001"))
    out.append(_ms(5, "0.005"))
    out.append(_ms(10, "0.01"))
    out.append(_ms(50, "0.05"))
    out.append(_ms(100, "0.1"))
    out.append(_ms(500, "0.5"))
    out.append(_ms(1_000, "1"))
    out.append(_ms(5_000, "5"))
    return out^


def submit_phase_bounds() -> List[Bound]:
    """The buckets of a phase of a submit: from 100 microseconds to a second."""
    var out = List[Bound]()
    out.append(_us(100, "0.0001"))
    out.append(_us(250, "0.00025"))
    out.append(_us(500, "0.0005"))
    out.append(_ms(1, "0.001"))
    out.append(_us(2_500, "0.0025"))
    out.append(_ms(5, "0.005"))
    out.append(_ms(10, "0.01"))
    out.append(_ms(25, "0.025"))
    out.append(_ms(50, "0.05"))
    out.append(_ms(100, "0.1"))
    out.append(_ms(250, "0.25"))
    out.append(_ms(1_000, "1"))
    return out^


def job_start_bounds() -> List[Bound]:
    """The buckets of the time a job takes to start: from 50 milliseconds to a
    minute."""
    var out = List[Bound]()
    out.append(_ms(50, "0.05"))
    out.append(_ms(100, "0.1"))
    out.append(_ms(250, "0.25"))
    out.append(_ms(500, "0.5"))
    out.append(_ms(1_000, "1"))
    out.append(_ms(2_500, "2.5"))
    out.append(_ms(5_000, "5"))
    out.append(_ms(10_000, "10"))
    out.append(_ms(30_000, "30"))
    out.append(_ms(60_000, "60"))
    return out^


def request_bounds() -> List[Bound]:
    """The buckets of a request, and of a placement pass: from a millisecond
    to ten seconds."""
    var out = List[Bound]()
    out.append(_ms(1, "0.001"))
    out.append(_us(2_500, "0.0025"))
    out.append(_ms(5, "0.005"))
    out.append(_ms(10, "0.01"))
    out.append(_ms(25, "0.025"))
    out.append(_ms(50, "0.05"))
    out.append(_ms(100, "0.1"))
    out.append(_ms(250, "0.25"))
    out.append(_ms(500, "0.5"))
    out.append(_ms(1_000, "1"))
    out.append(_ms(2_500, "2.5"))
    out.append(_ms(5_000, "5"))
    out.append(_ms(10_000, "10"))
    return out^


struct Histogram(Copyable, Movable):
    """A histogram of durations over fixed buckets."""

    var bounds: List[Bound]
    """The buckets, smallest bound first."""
    var counts: List[UInt64]
    """The observations of each bucket, not cumulative, and after them the
    observations above every bound."""
    var sum_micros: UInt64
    """The sum of the observations, in whole microseconds."""

    def __init__(out self, var bounds: List[Bound]):
        """A histogram over `bounds` with nothing observed."""
        self.counts = List[UInt64]()
        for _ in range(len(bounds) + 1):
            self.counts.append(0)
        self.bounds = bounds^
        self.sum_micros = 0

    def observe(mut self, value_ns: UInt64):
        """Takes one observation of `value_ns` nanoseconds into its bucket and
        its sum."""
        var slot = len(self.bounds)
        for i in range(len(self.bounds)):
            if value_ns <= self.bounds[i].upto_ns:
                slot = i
                break
        self.counts[slot] += 1
        var micros = value_ns // 1000
        var room = UInt64.MAX - self.sum_micros
        if micros > room:
            self.sum_micros = UInt64.MAX
        else:
            self.sum_micros += micros

    def count(self) -> UInt64:
        """How many observations the histogram holds."""
        var total = UInt64(0)
        for i in range(len(self.counts)):
            total += self.counts[i]
        return total

    def write(self, mut out: String, name: String, help: String):
        """Appends the family `name` with no label: its buckets (cumulative),
        `+Inf`, its sum in seconds and its count."""
        family(out, name, "histogram", help)
        var seen = UInt64(0)
        for i in range(len(self.bounds)):
            seen += self.counts[i]
            out += name + '_bucket{le="' + self.bounds[i].le + '"} ' + String(seen) + "\n"
        var count = self.count()
        out += name + '_bucket{le="+Inf"} ' + String(count) + "\n"
        out += name + "_sum " + seconds_us(self.sum_micros) + "\n"
        out += name + "_count " + String(count) + "\n"

    def write_series(
        self, mut out: String, family_name: String, label_name: String, label_value: String
    ):
        """Appends the samples of one series of the family `family_name`, the
        label `label_name` set to `label_value` (already escaped): its buckets,
        `+Inf`, its sum and its count."""
        var pair = label_name + '="' + label_value + '"'
        var seen = UInt64(0)
        for i in range(len(self.bounds)):
            seen += self.counts[i]
            out += family_name + "_bucket{" + pair + ',le="' + self.bounds[i].le + '"} ' + String(seen) + "\n"
        var count = self.count()
        out += family_name + "_bucket{" + pair + ',le="+Inf"} ' + String(count) + "\n"
        out += family_name + "_sum{" + pair + "} " + seconds_us(self.sum_micros) + "\n"
        out += family_name + "_count{" + pair + "} " + String(count) + "\n"
