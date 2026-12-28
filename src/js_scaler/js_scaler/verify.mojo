# =============================================================================
# verify.mojo: verify on hello (design 5.6.1, step 6): the rule that compares
# the shape a launched machine's agent announced in its hello with the offer
# the machine was acquired for.
#
# The port of crates/js-scaler/src/verify.rs (`HelloDimension` is in `hello`).
#
# `verify_hello` is pure and judges six dimensions, each on its own, and names
# every one that failed:
#
#   - accelerator model: the offer's class is resolved through the alias table
#     (`Model.canonical`, via `AcceleratorNeed.met_by`) and compared with the
#     model the hello reports, never as raw text. A family offer
#     (`nvidia-a100`) is met by any variant of the family; a variant offer
#     (`nvidia-a100-sxm4-80gb`) only by that variant, so a 40 GB host of an 80 GB
#     offer does not match;
#   - accelerator count: at least the offer's; more matches. No tolerance
#     applies;
#   - architecture: equal after the one spelling (`normalise_arch`: `aarch64`
#     is `arm64`);
#   - CPU, memory and disk: each at least the offer's less `tolerance_percent`,
#     because an agent measures a little less than the nominal size. The bound
#     is `hello * 100 >= offer * (100 - tolerance)`, in 128-bit integers, so it
#     neither rounds nor overflows for any `UInt64`.
#
# An offer with no accelerator accepts a hello with any count and any model. A
# dimension the hello does not state is not judged: an architecture it leaves
# empty, and a disk of zero. An offer class that is not a model name (a records
# file edited by hand) states no model to compare. The operating system and the
# execution mode are not compared: the pool's floor holds the hello to them
# before the registry admits it.
#
# Differences from Rust: `Verdict` is a struct that holds the failed dimensions
# (empty for a match), with `Verdict.Match()` and `Verdict.Mismatch(failed)`.
# =============================================================================

from js_elastic import Offer
from js_types import AcceleratorNeed, Model, normalise_arch

from .hello import HelloDimension
from .record import StoredOffer


@fieldwise_init
struct Verdict(Copyable, Movable, Equatable, Writable):
    """What `verify_hello` found."""

    # The dimensions the hello failed, each once, in the order of
    # `HelloDimension`; empty for a match.
    var failed: List[HelloDimension]

    @staticmethod
    def Match() -> Self:
        """The hello meets the offer in every dimension."""
        return Self(failed=List[HelloDimension]())

    @staticmethod
    def Mismatch(var failed: List[HelloDimension]) -> Self:
        """The hello failed the dimensions `failed`."""
        return Self(failed=failed^)

    def is_match(self) -> Bool:
        """Whether the hello met the offer."""
        return len(self.failed) == 0

    def __eq__(self, other: Self) -> Bool:
        if len(self.failed) != len(other.failed):
            return False
        for i in range(len(self.failed)):
            if self.failed[i] != other.failed[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Match` or `Mismatch([Cpu, Disk])`, as the Rust `Debug` does."""
        if self.is_match():
            writer.write("Match")
            return
        writer.write("Mismatch([")
        for i in range(len(self.failed)):
            if i > 0:
                writer.write(", ")
            writer.write(self.failed[i].debug_name())
        writer.write("])")


def _within(have: UInt64, offered: UInt64, tolerance_percent: UInt8) -> Bool:
    """Whether `have` is at least `offered` less `tolerance_percent` percent of
    it. The bound is exact: `have * 100 >= offered * (100 - tolerance)`, in
    128-bit integers; a tolerance above 100 is read as 100."""
    var tolerance = UInt128(tolerance_percent)
    if tolerance > 100:
        tolerance = 100
    var kept = UInt128(100) - tolerance
    return UInt128(have) * 100 >= UInt128(offered) * kept


def _named_model(offer: StoredOffer) -> Optional[Model]:
    """The model the offer's class names, if it is a model name."""
    if not offer.gpu_class:
        return Optional[Model]()
    try:
        return Optional[Model](Model.parse(offer.gpu_class.value()))
    except:
        return Optional[Model]()


def _same_model(offer: StoredOffer, hello: Offer) -> Bool:
    """Whether `hello`'s accelerator is of the model `offer` names: the offer's
    class read as a model through the alias table and met by the hello's
    accelerator. An offer with no class, or a class that is not a model name,
    names none, and any accelerator (or none) meets it."""
    var named = _named_model(offer)
    if not named:
        return True
    var wanted = AcceleratorNeed.default()
    wanted.model = named^
    try:
        wanted.met_by(hello.accelerator.copy())
        return True
    except:
        return False


def verify_hello(offer: StoredOffer, hello: Offer, tolerance_percent: UInt8) -> Verdict:
    """Compares the shape `hello` announced with the `offer` its machine was
    acquired for, by the rule of design 5.6.1, step 6, with CPU, memory and disk
    allowed to be `tolerance_percent` below the offer (a value above 100 is
    read as 100). See the module documentation for each dimension."""
    var count = UInt32(0)
    if hello.accelerator:
        count = hello.accelerator.value().count
    var architecture = (
        hello.arch.byte_length() == 0
        or offer.arch.byte_length() == 0
        or normalise_arch(offer.arch) == normalise_arch(hello.arch)
    )
    var disk = hello.disk_bytes == 0 or _within(
        hello.disk_bytes, offer.disk_bytes, tolerance_percent
    )
    var failed = List[HelloDimension]()
    if not _same_model(offer, hello):
        failed.append(HelloDimension.AcceleratorModel)
    if not (count >= offer.gpus):
        failed.append(HelloDimension.AcceleratorCount)
    if not architecture:
        failed.append(HelloDimension.Architecture)
    if not _within(hello.cpu_millis, offer.cpu_millis, tolerance_percent):
        failed.append(HelloDimension.Cpu)
    if not _within(hello.memory_bytes, offer.memory_bytes, tolerance_percent):
        failed.append(HelloDimension.Memory)
    if not disk:
        failed.append(HelloDimension.Disk)
    return Verdict(failed=failed^)
