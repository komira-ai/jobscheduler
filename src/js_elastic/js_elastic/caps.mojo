# =============================================================================
# caps.mojo: what a provider could ever offer, and how many machines it holds
# and could add: the answers a scheduler reads to refuse a job no machine of
# the provider could serve, and to know how far the provider can grow, without
# a call to the cloud.
#
# The port of `js_elastic::caps` (crates/js-elastic/src/caps.rs).
#
# What the port does differently from Rust:
#
#   - The three `BTreeSet`s of `ProviderCaps` are sorted `List`s with each
#     value once (the package is pure and keeps no hash container); they are
#     built by `ProviderCaps.new` and read through `os()`, `arch()` and
#     `accelerators()`.
# =============================================================================

from js_types import Model
from js_types._debug import debug_quoted
from js_types.accel_vocab import same_optional

from .ids import _bool_text
from .offer import Offer


def _insert_text(mut sorted_set: List[String], value: String):
    """Puts `value` in `sorted_set`, in order, unless it is there."""
    var at = 0
    while at < len(sorted_set) and sorted_set[at] < value:
        at += 1
    if at < len(sorted_set) and sorted_set[at] == value:
        return
    sorted_set.insert(at, value.copy())


def _insert_model(mut sorted_set: List[Model], value: Model):
    """Puts `value` in `sorted_set`, in order, unless it is there."""
    var at = 0
    while at < len(sorted_set) and sorted_set[at] < value:
        at += 1
    if at < len(sorted_set) and sorted_set[at] == value:
        return
    sorted_set.insert(at, value.copy())


def _has_text(values: List[String], value: String) -> Bool:
    for i in range(len(values)):
        if values[i] == value:
            return True
    return False


def _has_model(values: List[Model], value: Model) -> Bool:
    for i in range(len(values)):
        if values[i] == value:
            return True
    return False


def _same_texts(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _write_texts(mut writer: Some[Writer], values: List[String]):
    writer.write("{")
    for i in range(len(values)):
        if i > 0:
            writer.write(", ")
        writer.write(debug_quoted(values[i]))
    writer.write("}")


struct ProviderCaps(Copyable, Movable, Equatable, Writable):
    """What a provider could ever offer, in the strings an `Offer` carries: a
    job that needs something outside these sets can never be served by it,
    however long it waits. The sets bound the catalog: every offer the catalog
    returns is inside them (`covers`), and an offer that is unavailable now is
    inside them too."""

    # The operating systems, as `Offer.os` spells them, sorted, each once.
    var _os: List[String]
    # The CPU architectures, as `Offer.arch` spells them, sorted, each once.
    var _arch: List[String]
    # The accelerator models, canonical (the family the alias table resolves a
    # spelling to, as an `Offer.accelerator` holds it; a name the table does
    # not know as itself), sorted, each once.
    var _accelerators: List[Model]
    # Whether a job may have one of its machines whole.
    var whole_host: Bool
    # Whether a job on one of its machines may declare host ports.
    var host_ports: Bool

    def __init__(out self):
        """No operating system, architecture or accelerator, and both flags
        false."""
        self._os = List[String]()
        self._arch = List[String]()
        self._accelerators = List[Model]()
        self.whole_host = False
        self.host_ports = False

    @staticmethod
    def new(
        os: List[String],
        arch: List[String],
        accelerators: List[Model],
        whole_host: Bool,
        host_ports: Bool,
    ) -> Self:
        """The capabilities with these sets: each list is kept sorted and each
        value once."""
        var caps = Self()
        for i in range(len(os)):
            _insert_text(caps._os, os[i])
        for i in range(len(arch)):
            _insert_text(caps._arch, arch[i])
        for i in range(len(accelerators)):
            _insert_model(caps._accelerators, accelerators[i])
        caps.whole_host = whole_host
        caps.host_ports = host_ports
        return caps^

    def os(self) -> List[String]:
        """The operating systems, as `Offer.os` spells them (`linux`,
        `macos`), sorted."""
        return self._os.copy()

    def arch(self) -> List[String]:
        """The CPU architectures, as `Offer.arch` spells them (`x86_64`,
        `arm64`), sorted."""
        return self._arch.copy()

    def accelerators(self) -> List[Model]:
        """The accelerator models, canonical, sorted."""
        return self._accelerators.copy()

    def covers(self, offer: Offer) -> Bool:
        """Whether `offer` is inside these capabilities: its operating system
        and architecture are in the sets, and so is its accelerator model when
        it has one."""
        var inside = _has_text(self._os, offer.os) and _has_text(
            self._arch, offer.arch
        )
        if offer.accelerator:
            inside = inside and _has_model(
                self._accelerators, offer.accelerator.value().model
            )
        return inside

    def __eq__(self, other: Self) -> Bool:
        if not _same_texts(self._os, other._os):
            return False
        if not _same_texts(self._arch, other._arch):
            return False
        if len(self._accelerators) != len(other._accelerators):
            return False
        for i in range(len(self._accelerators)):
            if self._accelerators[i] != other._accelerators[i]:
                return False
        return (
            self.whole_host == other.whole_host
            and self.host_ports == other.host_ports
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ProviderCaps { os: {"linux"}, arch: {...}, ... }`."""
        writer.write("ProviderCaps { os: ")
        _write_texts(writer, self._os)
        writer.write(", arch: ")
        _write_texts(writer, self._arch)
        writer.write(", accelerators: {")
        for i in range(len(self._accelerators)):
            if i > 0:
                writer.write(", ")
            writer.write(debug_quoted(self._accelerators[i].as_str()))
        writer.write(
            "}, whole_host: ",
            _bool_text(self.whole_host),
            ", host_ports: ",
            _bool_text(self.host_ports),
            " }",
        )


@fieldwise_init
struct Capacity(Copyable, Movable, Equatable, Writable):
    """How many machines a provider holds for this scheduler and how many more
    it could add, from its own records: what it last listed, launched or
    released. Reading it makes no call to the cloud."""

    # The machines it holds that are not ending: launched, booting or up, and
    # not terminating, terminated or reclaimed.
    var supplied: UInt32
    # How many more machines it could launch before its own bound (such as a
    # `max_machines` setting) refuses one; None when it knows no bound. A
    # launch can still be refused for capacity or quota before the bound is
    # reached.
    var can_add: Optional[UInt32]

    def __eq__(self, other: Self) -> Bool:
        return self.supplied == other.supplied and same_optional(
            self.can_add, other.can_add
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Capacity { supplied: 0, can_add: Some(2) }`."""
        var bound = String("None")
        if self.can_add:
            bound = String("Some(", self.can_add.value(), ")")
        writer.write(
            "Capacity { supplied: ", self.supplied, ", can_add: ", bound, " }"
        )
