# =============================================================================
# record.mojo: the scaler's records: one per machine it has launched or found,
# and the cooldowns of its pools.
#
# The port of the first half of crates/js-scaler/src/record.rs (the phases of
# a machine, the shape of its offer and the record of it) and of `block.rs`'
# methods of `Record`, which a Mojo struct must hold itself. The cooldowns, the
# go, the brake and `Records` are in `records`; the file's text is in
# `records_json`. They are the scaler's memory across a restart and the only
# thing about a machine that outlives the process, so they are written before
# the call they describe.
#
# Differences from Rust: the serde derives are the functions of
# `records_json`, since the records and their text name each other and a Mojo
# package may not; the enums are structs of one tag with a `comptime` member
# for each variant, written as the variant's name, with `name` and `parse` for
# the spelling of the file.
# =============================================================================

from js_elastic import AcquireId, Offer, PriceUnit
from js_types import (
    Accelerator,
    ExecMode,
    IsaLevel,
    Model,
    ProviderId,
    accelerator_of,
    normalise_arch,
)
from js_types.accel_vocab import same_optional

from .millis import Millis


@fieldwise_init
struct Phase(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Where one machine is in its life (section 6.2 of the design).

    The transitions, each also in `may_become`: Planned to Launching; Launching
    to Planned (the provider said wait), Booting, Refused, Unresolved or Failed;
    Unresolved to Booting or Failed; Booting to Registered or Releasing
    (`boot_timeout`, lost); Registered and Draining to each other and to
    Releasing; Failed to Releasing (listed late); Releasing to Gone; Orphan to
    Gone (two lists, `unknown_hold` apart, no longer show it).

    The design's "Failed (Refused)" is `Phase.Refused` here: no machine
    exists, nothing is counted, and the record is dropped at the end of the
    step that made it. `Phase.Failed` is an acquire that was never seen; it
    stays counted until two clean lists."""

    var _v: UInt8

    # A launch was decided and the provider said to wait; nothing was sent.
    comptime Planned = Phase(_v=0)
    # The record is written and the acquire is out or about to go.
    comptime Launching = Phase(_v=1)
    # The acquire got no answer, so a machine may exist.
    comptime Unresolved = Phase(_v=2)
    # The provider has the machine; the agent has not said hello.
    comptime Booting = Phase(_v=3)
    # The agent said hello and the host is the registry's.
    comptime Registered = Phase(_v=4)
    # The host is marked and holds no work; it is released or taken back.
    comptime Draining = Phase(_v=5)
    # The machine is being terminated; the answer is read back until it is gone.
    comptime Releasing = Phase(_v=6)
    # The provider refused the acquire. No machine exists; the record goes at
    # the end of the step.
    comptime Refused = Phase(_v=7)
    # The acquire was never seen after `unknown_hold`. Counted until two clean
    # lists.
    comptime Failed = Phase(_v=8)
    # The machine is gone, confirmed by a read by id (or, for an orphan, by two
    # clean lists). Kept until its billed time has left the day window.
    comptime Gone = Phase(_v=9)
    # The provider lists a machine of ours that no record knows, or a launch
    # answer named a machine it could not confirm released. Counted and
    # reported, never released by default.
    comptime Orphan = Phase(_v=10)

    @staticmethod
    def all() -> List[Phase]:
        """Every phase, in declaration order."""
        var out = List[Phase]()
        for i in range(11):
            out.append(Phase(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The phase as the records file spells it (snake case)."""
        var names = List[String]()
        names.append("planned")
        names.append("launching")
        names.append("unresolved")
        names.append("booting")
        names.append("registered")
        names.append("draining")
        names.append("releasing")
        names.append("refused")
        names.append("failed")
        names.append("gone")
        names.append("orphan")
        return names[Int(self._v)].copy()

    @staticmethod
    def parse(text: String) -> Optional[Phase]:
        """The phase `text` names, exactly as `name` writes it."""
        for each in Self.all():
            if each.name() == text:
                return Optional[Phase](each)
        return Optional[Phase]()

    def may_become(self, to: Self) -> Bool:
        """Whether the machine may move from this phase to `to`. Every
        transition of the state machine is here; one not here is refused and
        counted."""
        if self == Self.Planned:
            return to == Self.Launching
        if self == Self.Launching:
            return (
                to == Self.Planned
                or to == Self.Booting
                or to == Self.Refused
                or to == Self.Unresolved
                or to == Self.Failed
            )
        if self == Self.Unresolved:
            return to == Self.Booting or to == Self.Failed
        if self == Self.Booting:
            return to == Self.Registered or to == Self.Releasing
        if self == Self.Registered:
            return to == Self.Draining or to == Self.Releasing
        if self == Self.Draining:
            return to == Self.Registered or to == Self.Releasing
        if self == Self.Releasing:
            return to == Self.Gone
        if self == Self.Failed:
            return to == Self.Releasing
        if self == Self.Orphan:
            return to == Self.Gone
        return False

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name, capitalised as the Rust `Debug` does."""
        var names = List[String]()
        names.append("Planned")
        names.append("Launching")
        names.append("Unresolved")
        names.append("Booting")
        names.append("Registered")
        names.append("Draining")
        names.append("Releasing")
        names.append("Refused")
        names.append("Failed")
        names.append("Gone")
        names.append("Orphan")
        writer.write(names[Int(self._v)])


@fieldwise_init
struct StoredExec(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The mode a machine runs jobs in, as the records file spells it."""

    var _v: UInt8

    # In a container.
    comptime Container = StoredExec(_v=0)
    # Natively under a `sandbox-exec` profile.
    comptime SandboxExec = StoredExec(_v=1)

    def name(self) -> String:
        """The mode as the records file spells it (kebab case)."""
        if self == Self.Container:
            return String("container")
        return String("sandbox-exec")

    @staticmethod
    def parse(text: String) -> Optional[StoredExec]:
        """The mode `text` names, exactly as `name` writes it."""
        if text == "container":
            return Optional[StoredExec](Self.Container)
        if text == "sandbox-exec":
            return Optional[StoredExec](Self.SandboxExec)
        return Optional[StoredExec]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self == Self.Container:
            writer.write("Container")
        else:
            writer.write("SandboxExec")


def _class_of(accelerator: Accelerator) -> String:
    """How an agent spells `accelerator`: its variant, else its model."""
    if accelerator.variant:
        return accelerator.variant.value().as_str()
    return accelerator.model.as_str()


@fieldwise_init
struct StoredOffer(Copyable, Movable, Equatable):
    """The shape of the offer a machine was launched from, kept so the machine
    can be matched to demand and its hello compared with it after the catalog
    has changed. The price is kept on the `Record`."""

    # The provider's id for the offer.
    var id: String
    # The zone.
    var zone: Optional[String]
    # CPU in thousandths of a core.
    var cpu_millis: UInt64
    # Memory in bytes.
    var memory_bytes: UInt64
    # Disk in bytes.
    var disk_bytes: UInt64
    # GPUs.
    var gpus: UInt32
    # The GPU class, as the agent spells it.
    var gpu_class: Optional[String]
    # The operating system.
    var os: String
    # The CPU architecture.
    var arch: String
    # The highest ISA level the offer stated, by its name (`x86-64-v3`), kept
    # while the scaler runs so that a machine on its way covers the request it
    # was launched for. It is read from the file when present and never
    # written: the reader of the release before this one refuses an unknown
    # key, so a file this release writes stays one that release reads. A
    # record read back after a restart holds no level.
    var isa_level: Optional[String]
    # The accelerator the offer stated, when `gpus` and `gpu_class` cannot
    # rebuild all of it: a model the alias table does not know keeps the memory
    # per device, the vendor, the interconnect and the form factor the offer
    # measured or stated. It is None when the spelling rebuilds the whole
    # accelerator. It is never written or read, so the records file is
    # unchanged. Equality includes it.
    var accelerator_facts: Optional[Accelerator]
    # The execution mode.
    var exec: StoredExec

    @staticmethod
    def from_offer(offer: Offer) -> Self:
        """The shape of `offer`."""
        var gpus = UInt32(0)
        var gpu_class = Optional[String]()
        if offer.accelerator:
            gpus = offer.accelerator.value().count
            gpu_class = Optional[String](_class_of(offer.accelerator.value()))
        var isa_level = Optional[String]()
        if offer.isa_level:
            isa_level = Optional[String](offer.isa_level.value().name())
        var exec = StoredExec.Container
        if offer.exec == ExecMode.SandboxExec:
            exec = StoredExec.SandboxExec
        var stored = Self(
            id=offer.id.copy(),
            zone=offer.zone.copy(),
            cpu_millis=offer.cpu_millis,
            memory_bytes=offer.memory_bytes,
            disk_bytes=offer.disk_bytes,
            gpus=gpus,
            gpu_class=gpu_class^,
            os=offer.os.copy(),
            arch=offer.arch.copy(),
            isa_level=isa_level^,
            accelerator_facts=Optional[Accelerator](),
            exec=exec,
        )
        var rebuilt = stored.accelerator()
        if offer.accelerator:
            var stated = offer.accelerator.value().copy()
            if not same_optional(rebuilt, Optional[Accelerator](stated.copy())):
                stored.accelerator_facts = Optional[Accelerator](stated^)
        return stored^

    def is_recorded(self) -> Bool:
        """Whether this shape is an offer that was recorded, and not
        `StoredOffer.nothing` (the stand-in for a machine found with no offer
        to read it from). A hello is judged against a recorded offer only: a
        shape that offers nothing would read every hello as "more than the
        offer" and say nothing about the machine."""
        return self != Self.nothing(self.id, self.zone.copy())

    @staticmethod
    def nothing(id: String, zone: Optional[String]) -> Self:
        """A shape that offers nothing, for a machine found with no offer to
        read it from."""
        return Self(
            id=id.copy(),
            zone=zone.copy(),
            cpu_millis=0,
            memory_bytes=0,
            disk_bytes=0,
            gpus=0,
            gpu_class=Optional[String](),
            os=String(""),
            arch=String(""),
            isa_level=Optional[String](),
            accelerator_facts=Optional[Accelerator](),
            exec=StoredExec.Container,
        )

    def accelerator(self) -> Optional[Accelerator]:
        """The accelerator the stored count and class spell, with the memory
        the alias table states for the variant. A class that is not a model
        name (a file edited by hand) states none."""
        if not self.gpu_class:
            return Optional[Accelerator]()
        try:
            var model = Model.parse(self.gpu_class.value())
            return Optional[Accelerator](
                accelerator_of(model, self.gpus, Optional[UInt64]())
            )
        except:
            return Optional[Accelerator]()

    def accelerator_with(self, listed: Optional[Accelerator]) -> Optional[Accelerator]:
        """The accelerator of the offer this shape was taken from: the one
        held, else the one `listed` (what the catalog states now for the same
        offer and zone) when it spells the stored class and count, else the one
        the stored count and class rebuild."""
        if self.accelerator_facts:
            return self.accelerator_facts.copy()
        if listed:
            var same_class = same_optional(
                Optional[String](_class_of(listed.value())), self.gpu_class
            )
            if listed.value().count == self.gpus and same_class:
                return listed.copy()
        return self.accelerator()

    def to_offer(self, price: UInt64) -> Offer:
        """The offer this shape was taken from, priced at `price`, available.
        The architecture is read in the one spelling, so a record written when
        offers spelt Arm `aarch64` rebuilds an `arm64` offer. The ISA level is
        the one held; a held name that is not a level (a file edited by hand)
        states none. The accelerator is the one held when there is one, else
        the one the count and class spell."""
        var level = Optional[IsaLevel]()
        if self.isa_level:
            try:
                level = Optional[IsaLevel](IsaLevel.parse(self.isa_level.value()))
            except:
                level = Optional[IsaLevel]()
        var exec = ExecMode.Container
        if self.exec == StoredExec.SandboxExec:
            exec = ExecMode.SandboxExec
        return Offer(
            id=self.id.copy(),
            zone=self.zone.copy(),
            cpu_millis=self.cpu_millis,
            memory_bytes=self.memory_bytes,
            disk_bytes=self.disk_bytes,
            accelerator=self.accelerator_with(Optional[Accelerator]()),
            os=self.os.copy(),
            arch=normalise_arch(self.arch),
            isa_level=level^,
            exec=exec,
            price_cents_per_hour=Optional[UInt64](price),
            price_unit=PriceUnit.UsCents,
            available=True,
            purchase=None,
            quota=None,
            block=None,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and same_optional(self.zone, other.zone)
            and self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and self.gpus == other.gpus
            and same_optional(self.gpu_class, other.gpu_class)
            and self.os == other.os
            and self.arch == other.arch
            and same_optional(self.isa_level, other.isa_level)
            and same_optional(self.accelerator_facts, other.accelerator_facts)
            and self.exec == other.exec
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Record(Copyable, Movable, Equatable):
    """One machine the scaler has launched or found."""

    # The pool it belongs to.
    var pool: String
    # The id of the acquire that launched it. None for an orphan whose marks
    # carry no usable one.
    var acquire: Optional[AcquireId]
    # The name it was given, which it registers under. Empty for an orphan with
    # no name.
    var name: String
    # The shape of its offer.
    var offer: StoredOffer
    # The price per hour when it was launched. A later catalog change does not
    # move it.
    var price_cents_per_hour: UInt64
    # Where it is in its life.
    var phase: Phase
    # When it entered `phase`.
    var since: Millis
    # When it was launched (found, for an orphan). The day window and the billed
    # time count from here.
    var launched_at: Millis
    # No longer set: it was when the launch's join token expired. Kept so
    # records written by an earlier release still read; a launch now leaves it
    # unset.
    var token_expires: Optional[Millis]
    # The provider's id for it, once known.
    var cloud_id: Optional[String]
    # For `Planned`: when the provider allows the launch.
    var retry_at: Optional[Millis]
    # How many times the launch has been retried after a `Deferred` answer. The
    # call for each attempt carries its number, so a replayed answer for an
    # earlier one is known.
    var attempt: UInt32
    # When it was confirmed gone.
    var gone_at: Optional[Millis]
    # Whether its agent said hello.
    var registered: Bool
    # Whether its hello did not match its offer: the machine is released at the
    # step that judged the hello, and the host is never taken back for a
    # request.
    var condemned: Bool
    # For `Failed` and `Orphan`: how many clean lists have shown no instance of
    # it. A list that shows an orphan starts the count over.
    var clean_lists: UInt8
    # For `Failed` and `Orphan`: when the last of them was taken.
    var last_clean: Optional[Millis]
    # Whether the registry has ever shown its host live and heard from, on a
    # step of the scaler. It is set once and never cleared. New records start
    # False; files written before the field existed read it as True.
    var seen_live: Bool
    # The end of the machine's reserved block of time, as the provider's last
    # answer or listing stated it; None for a machine in no block. It is never
    # written.
    var ends_at: Optional[Millis]
    # The machine provider it was launched by, as pass 2 names it, when its pool
    # has more than one; None for a machine of the pool's first provider in a
    # pool that has one. It is written only when set.
    var provider: Optional[String]

    def provider_id(self) -> Optional[ProviderId]:
        """The machine provider it names (`provider`), when that is a valid
        id."""
        if not self.provider:
            return Optional[ProviderId]()
        try:
            return Optional[ProviderId](ProviderId.new(self.provider.value()))
        except:
            return Optional[ProviderId]()

    def counts(self) -> Bool:
        """Whether the machine counts toward `max_instances` and
        `max_spend_per_hour`: it exists or may exist. A refused acquire, a gone
        machine and a failed acquire that two clean lists have settled do
        not."""
        if self.phase == Phase.Gone or self.phase == Phase.Refused:
            return False
        if self.phase == Phase.Failed:
            return self.clean_lists < 2
        return True

    def go(mut self, to: Phase, now: Millis) -> Bool:
        """Moves to `to` and says so, or does nothing and answers False when
        the state machine does not allow it."""
        var allowed = self.phase.may_become(to)
        if allowed:
            self.phase = to
            self.since = now
        return allowed

    def block_running(self, now: Millis) -> Bool:
        """Whether the machine is in a block that has not ended at `now`. The
        block is paid for whether the machine is used or not, so such a machine
        is never released as idle and never retired at `max_age`."""
        if not self.ends_at:
            return False
        return now < self.ends_at.value()

    def block_ended(self, now: Millis) -> Bool:
        """Whether the machine is in a block that has ended at `now` (the end
        itself counts). The cloud takes such a machine back as planned, so its
        going is no loss."""
        if not self.ends_at:
            return False
        return now >= self.ends_at.value()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.pool == other.pool
            and same_optional(self.acquire, other.acquire)
            and self.name == other.name
            and self.offer == other.offer
            and self.price_cents_per_hour == other.price_cents_per_hour
            and self.phase == other.phase
            and self.since == other.since
            and self.launched_at == other.launched_at
            and same_optional(self.token_expires, other.token_expires)
            and same_optional(self.cloud_id, other.cloud_id)
            and same_optional(self.retry_at, other.retry_at)
            and self.attempt == other.attempt
            and same_optional(self.gone_at, other.gone_at)
            and self.registered == other.registered
            and self.condemned == other.condemned
            and self.clean_lists == other.clean_lists
            and same_optional(self.last_clean, other.last_clean)
            and self.seen_live == other.seen_live
            and same_optional(self.ends_at, other.ends_at)
            and same_optional(self.provider, other.provider)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
