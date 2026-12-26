# =============================================================================
# memory_retry.mojo: whether a job the kernel killed at its own memory limit
# (or ended for its host's memory) runs again with more memory, and how much
# more (`docs/design/job-retry-and-completion-callback.md`, section 3.3, and
# `docs/design/memory-over-time.md`, build step 1d).
#
# The port of crates/js-jobs/src/memory_retry.rs.
#
# The job service sizes the memory of a job that names none from the history
# of its class. An attempt killed at its own limit was booked too little: the
# service runs the job again at once, whatever its retry policy and outside its
# `max_attempts`, and the next attempt books at least `after_kill` of the one
# killed (`JobRecord.retry_memory_bytes`). The rule has no setting:
#
# - What it was killed at. The most memory the attempt held is where the kernel
#   stopped it, not what it needed. The next attempt books twice the larger of
#   that and its booking. Doubling is the step whose ladder wastes least in the
#   worst case; it is also the rule by which a kill raises its class's floor.
# - What the hosts have. The placement books at most the memory of the largest
#   host, so a step past it books all of that host.
# - The bound. A retry follows only when the attempt held at least its booking
#   when it was killed, and was booked at least what the kill before it asked
#   for. Each retry therefore books at least twice the one before, and none
#   books more than the largest host. This package does not know the hosts, so
#   the booking that reaches the largest host runs once more at the same size,
#   and that attempt, booked less than its kill asked for, ends the job
#   `Failed` with the reason `Memory` (`MemoryEnd`).
#
# A job that names its memory, or books the whole host, is booked as its client
# asked: the service changes no booking a client gave, and such a job ends at
# its first kill.
#
# Differences from the Rust code:
# - `MemoryEnd`, `MemoryRetry` and `HostMemoryRetry` are tagged structs: a tag
#   byte, the union of the payload fields of every variant (zero or empty when
#   the variant does not use it), a static constructor per variant named after
#   it in snake_case, and an `is_<variant>` predicate. Equality compares the
#   tag and every payload field. `write_to` writes the Rust `Debug` text.
# - Rust matches `Needs` and `Booked` by variant; here the two private helpers
#   `_needs_memory` and `_booked_memory` read the memory out of them (nothing
#   for the whole host), and are the only code that depends on how those two
#   records are shaped.
# =============================================================================

from ._eq import _opt_eq
from ._time import sat_mul
from .record import Booked, Needs
from .record_rows import JobRecord


def after_kill(booked: UInt64, held: Optional[UInt64]) -> UInt64:
    """The least memory the attempt after one killed at its own limit books:
    twice the larger of what the killed attempt booked (`booked`) and the most
    it held (`held`, when its host reported it), saturating."""
    var most = booked
    if held is not None and held.value() > most:
        most = held.value()
    return sat_mul(most, 2)


struct MemoryEnd(Copyable, Equatable, Movable, Writable):
    """Why a job the kernel killed at its own memory limit ends rather than
    runs again."""

    # The job names its memory, or books the whole host: its client sized it,
    # and the service changes no booking a client gave.
    comptime NAMED: UInt8 = 0
    # The attempt booked no memory (no host was known when it was placed), and
    # its host reported none held: there is nothing to step up from.
    comptime UNBOOKED: UInt8 = 1
    # The attempt held less than its booking when it was killed: a limit of the
    # job's own stopped it, which no booking moves.
    comptime BELOW_BOOKING: UInt8 = 2
    # The attempt was booked less than the kill before it asked for: no host
    # has that much memory to book.
    comptime NO_LARGER_HOST: UInt8 = 3

    # Which end this is.
    var _tag: UInt8
    # What the attempt booked, in bytes (`BelowBooking`, `NoLargerHost`).
    var booked: UInt64
    # The most it held, in bytes (`BelowBooking`).
    var held: UInt64
    # What the kill before it asked for, in bytes (`NoLargerHost`).
    var asked: UInt64

    def __init__(
        out self, tag: UInt8, booked: UInt64, held: UInt64, asked: UInt64
    ):
        """An end of kind `tag` with its payload."""
        self._tag = tag
        self.booked = booked
        self.held = held
        self.asked = asked

    @staticmethod
    def named() -> Self:
        """The job names its memory or books the whole host."""
        return Self(Self.NAMED, 0, 0, 0)

    @staticmethod
    def unbooked() -> Self:
        """The attempt booked no memory and held none: nothing to step up
        from."""
        return Self(Self.UNBOOKED, 0, 0, 0)

    @staticmethod
    def below_booking(booked: UInt64, held: UInt64) -> Self:
        """The attempt held `held` bytes, less than its booking `booked`."""
        return Self(Self.BELOW_BOOKING, booked, held, 0)

    @staticmethod
    def no_larger_host(booked: UInt64, asked: UInt64) -> Self:
        """The attempt booked `booked` bytes, less than the `asked` the kill
        before it asked for."""
        return Self(Self.NO_LARGER_HOST, booked, 0, asked)

    def is_named(self) -> Bool:
        """Whether this is `Named`."""
        return self._tag == Self.NAMED

    def is_unbooked(self) -> Bool:
        """Whether this is `Unbooked`."""
        return self._tag == Self.UNBOOKED

    def is_below_booking(self) -> Bool:
        """Whether this is `BelowBooking`."""
        return self._tag == Self.BELOW_BOOKING

    def is_no_larger_host(self) -> Bool:
        """Whether this is `NoLargerHost`."""
        return self._tag == Self.NO_LARGER_HOST

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.booked == other.booked
            and self.held == other.held
            and self.asked == other.asked
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Named`, `Unbooked`,
        `BelowBooking { booked: 1, held: 2 }` or
        `NoLargerHost { booked: 1, asked: 2 }`."""
        if self._tag == Self.NAMED:
            writer.write("Named")
        elif self._tag == Self.UNBOOKED:
            writer.write("Unbooked")
        elif self._tag == Self.BELOW_BOOKING:
            writer.write(
                "BelowBooking { booked: ",
                self.booked,
                ", held: ",
                self.held,
                " }",
            )
        else:
            writer.write(
                "NoLargerHost { booked: ",
                self.booked,
                ", asked: ",
                self.asked,
                " }",
            )


struct MemoryRetry(Copyable, Equatable, Movable, Writable):
    """What follows an attempt of a job that the kernel killed at its own
    memory limit (`memory_retry`)."""

    # Another attempt, which books at least `at_least` bytes.
    comptime RETRY: UInt8 = 0
    # The job ends as it is: failed, with the reason `Memory`.
    comptime END: UInt8 = 1

    # `RETRY` or `END`.
    var _tag: UInt8
    # What the killed attempt booked, in bytes (`Retry`).
    var booked: UInt64
    # The least the next attempt books, in bytes (`Retry`, `after_kill`).
    var at_least: UInt64
    # Why the job ends (`End`).
    var why: MemoryEnd

    def __init__(
        out self,
        tag: UInt8,
        booked: UInt64,
        at_least: UInt64,
        var why: MemoryEnd,
    ):
        """A result of kind `tag` with its payload."""
        self._tag = tag
        self.booked = booked
        self.at_least = at_least
        self.why = why^

    @staticmethod
    def retry(booked: UInt64, at_least: UInt64) -> Self:
        """Another attempt, booking at least `at_least` bytes."""
        return Self(Self.RETRY, booked, at_least, MemoryEnd.named())

    @staticmethod
    def end(var why: MemoryEnd) -> Self:
        """The job ends for `why`."""
        return Self(Self.END, 0, 0, why^)

    def is_retry(self) -> Bool:
        """Whether another attempt follows."""
        return self._tag == Self.RETRY

    def is_end(self) -> Bool:
        """Whether the job ends."""
        return self._tag == Self.END

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.booked == other.booked
            and self.at_least == other.at_least
            and self.why == other.why
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Retry { booked: 1, at_least: 2 }` or
        `End(<MemoryEnd>)`."""
        if self._tag == Self.RETRY:
            writer.write(
                "Retry { booked: ",
                self.booked,
                ", at_least: ",
                self.at_least,
                " }",
            )
        else:
            writer.write("End(", self.why, ")")


struct HostMemoryRetry(Copyable, Equatable, Movable, Writable):
    """What follows an attempt of a job that the kernel ended for its host's
    memory (`host_memory_retry`)."""

    # Another attempt, at once and on another host.
    comptime RETRY: UInt8 = 0
    # The job ends failed with the reason `Memory`.
    comptime END: UInt8 = 1

    # `RETRY` or `END`.
    var _tag: UInt8
    # The least the next attempt books, in bytes; nothing: the booking its
    # client gave, or none to step up from (`Retry`).
    var at_least: Optional[UInt64]
    # Why the job ends (`End`).
    var why: MemoryEnd

    def __init__(
        out self, tag: UInt8, at_least: Optional[UInt64], var why: MemoryEnd
    ):
        """A result of kind `tag` with its payload."""
        self._tag = tag
        self.at_least = at_least
        self.why = why^

    @staticmethod
    def retry(at_least: Optional[UInt64]) -> Self:
        """Another attempt, booking at least `at_least` bytes when given."""
        return Self(Self.RETRY, at_least, MemoryEnd.named())

    @staticmethod
    def end(var why: MemoryEnd) -> Self:
        """The job ends for `why`."""
        return Self(Self.END, Optional[UInt64](), why^)

    def is_retry(self) -> Bool:
        """Whether another attempt follows."""
        return self._tag == Self.RETRY

    def is_end(self) -> Bool:
        """Whether the job ends."""
        return self._tag == Self.END

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and _opt_eq(self.at_least, other.at_least)
            and self.why == other.why
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Debug` text: `Retry { at_least: Some(2) }`,
        `Retry { at_least: None }` or `End(<MemoryEnd>)`."""
        if self._tag == Self.RETRY:
            writer.write("Retry { at_least: ")
            if self.at_least:
                writer.write("Some(", self.at_least.value(), ")")
            else:
                writer.write("None")
            writer.write(" }")
        else:
            writer.write("End(", self.why, ")")


def _needs_memory(needs: Needs) -> Optional[UInt64]:
    """The memory a job's needs name; nothing for the whole host."""
    if needs.is_whole_host():
        return Optional[UInt64]()
    return Optional[UInt64](needs.resources().memory_bytes())


def _booked_memory(booked: Booked) -> Optional[UInt64]:
    """The memory a booking holds; nothing for the whole host."""
    if booked.is_whole_host():
        return Optional[UInt64]()
    return Optional[UInt64](booked.memory_bytes)


def _names_memory(job: JobRecord) -> Bool:
    """Whether the client sized the job: it names its memory or books the
    whole host."""
    var memory = _needs_memory(job.spec.needs)
    return not memory or memory.value() != 0


def memory_retry(
    job: JobRecord, booked: Booked, held: Optional[UInt64]
) -> MemoryRetry:
    """What follows the attempt of `job`, booked as `booked`, that the kernel
    killed at its own memory limit holding at most `held` bytes (when its host
    reported it): the module's rule. The gates every retry has (the job is
    placed, starting or running, and no cancel was asked for) are the
    caller's."""
    var shaped = _booked_memory(booked)
    if _names_memory(job) or not shaped:
        return MemoryRetry.end(MemoryEnd.named())
    var memory = shaped.value()
    if held is not None and held.value() < memory:
        return MemoryRetry.end(MemoryEnd.below_booking(memory, held.value()))
    if (
        job.retry_memory_bytes is not None
        and memory < job.retry_memory_bytes.value()
    ):
        return MemoryRetry.end(
            MemoryEnd.no_larger_host(memory, job.retry_memory_bytes.value())
        )
    var at_least = after_kill(memory, held)
    if at_least <= memory:
        # Nothing booked and nothing held, or a booking no step can pass.
        if memory == 0:
            return MemoryRetry.end(MemoryEnd.unbooked())
        return MemoryRetry.end(MemoryEnd.no_larger_host(memory, at_least))
    return MemoryRetry.retry(memory, at_least)


def host_memory_retry(
    job: JobRecord, booked: Booked, held: Optional[UInt64]
) -> HostMemoryRetry:
    """What follows the attempt of `job`, booked as `booked`, that the kernel
    ended for its host's memory holding at most `held` bytes (when its host
    reported it) (`docs/design/memory-over-time.md`, build step 1a). The kill
    was the host's, so the job is run again whatever its retry policy and
    however often its attempts were ended so; a job whose memory the service
    sizes books at least `after_kill` next time and never less than an earlier
    retry asked for, and a job that names its memory or books the whole host
    runs again as its client asked.

    The one end: an attempt that held at least all it was booked when its
    booking could not grow (its client named it, `MemoryEnd.named`, or it was
    booked less than an earlier retry asked for, `MemoryEnd.no_larger_host`).
    An attempt that held less than its booking, or whose host reported nothing
    held, was another's victim and always runs again. The gates every retry has
    are the caller's."""
    var shaped = _booked_memory(booked)
    if not shaped:
        return HostMemoryRetry.retry(Optional[UInt64]())
    var memory = shaped.value()
    var filled = Bool(held) and held.value() >= memory and memory != 0
    if _names_memory(job):
        if filled:
            return HostMemoryRetry.end(MemoryEnd.named())
        return HostMemoryRetry.retry(Optional[UInt64]())
    var asked = UInt64(0)
    if job.retry_memory_bytes:
        asked = job.retry_memory_bytes.value()
    if filled and memory < asked:
        return HostMemoryRetry.end(MemoryEnd.no_larger_host(memory, asked))
    var at_least = after_kill(memory, held)
    if asked > at_least:
        at_least = asked
    if at_least != 0:
        return HostMemoryRetry.retry(Optional[UInt64](at_least))
    return HostMemoryRetry.retry(Optional[UInt64]())
