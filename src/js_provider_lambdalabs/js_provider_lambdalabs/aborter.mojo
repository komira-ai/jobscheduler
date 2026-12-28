# =============================================================================
# aborter.mojo: stopping everything one scheduler launched, for a tool that is
# told to.
#
# The port of `aborter.rs` of the Rust crate js-provider-lambdalabs. The stop
# goes through the release the scaler uses (`release` of account.mojo): it
# terminates only an instance whose tags and name are both the scheduler's, and
# reads it back. A tool outside this package holds an `Aborter`, not the raw
# API.
#
# What differs from the Rust crate: `Aborter` takes no clock (nothing in the
# sweep or the release reads one), so `Aborter(api, scheduler)` is the whole
# constructor; the `probed` flag the release keeps is a field of the aborter,
# which is why `stop` takes `mut self`.
# =============================================================================

from js_elastic import AcquireId, Held, HostRef, SchedulerId

from .account import release, sweep
from .api import LambdaApi
from .error import ApiError
from .http_api import HttpApi, SetupError
from .key import ApiKey
from .kind import API_TIMEOUT_SECONDS
from .own import Owner


@fieldwise_init
struct Listed(Copyable, Movable, Equatable, Writable):
    """One instance an abort names."""

    # The instance's id.
    var id: String
    # Its instance type.
    var kind: String
    # Its region; empty when it has none.
    var region: String
    # The type's price in US cents per hour, when the types could be read and
    # name it.
    var cents_per_hour: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        if self.id != other.id or self.kind != other.kind or self.region != other.region:
            return False
        if self.cents_per_hour and other.cents_per_hour:
            return self.cents_per_hour.value() == other.cents_per_hour.value()
        return (not self.cents_per_hour) and (not other.cents_per_hour)

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the line of the instance."""
        writer.write(self.id, " ", self.kind, " ", self.region)
        if self.cents_per_hour:
            writer.write(" ", self.cents_per_hour.value())


struct AbortPlan(Copyable, Movable):
    """What an abort would act on."""

    # Wholly ours and running or booting.
    var running: List[Listed]
    # Carrying some of our marks, not all: listed, never touched.
    var partial: List[Listed]

    def __init__(out self):
        self.running = List[Listed]()
        self.partial = List[Listed]()


@fieldwise_init
struct StopError(Copyable, Movable, Equatable, Writable):
    """Why an instance was not stopped. Written as its text."""

    # The reason.
    var text: String

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason."""
        writer.write(self.text)


struct Aborter[A: LambdaApi](Movable):
    """The tool that lists and stops what one scheduler launched."""

    var _api: Self.A
    var _owner: Owner
    var _probed: Bool

    def __init__(out self, var api: Self.A, scheduler: SchedulerId):
        """An aborter for the account behind `api` and `scheduler`."""
        self._api = api^
        self._owner = Owner.new(scheduler)
        self._probed = False

    @staticmethod
    def connect(base_url: String, key: ApiKey, scheduler: SchedulerId) raises SetupError -> Aborter[HttpApi]:
        """An aborter for the account at `base_url` and `scheduler`, on the
        real client with the limit of one call (30 seconds) and the bundled
        public roots. Call it as `Aborter[HttpApi].connect`.

        Raises `SetupError` when the address cannot be used."""
        var api = HttpApi.connect(base_url, key, Optional[String](), API_TIMEOUT_SECONDS * 1000)
        return Aborter[HttpApi](api^, scheduler)

    def plan(self) raises ApiError -> AbortPlan:
        """What an abort would act on: the instances of ours that are running
        (those being terminated are left out) and the partial ones, each with
        its type, region and price. With nothing booked every running instance
        of ours is an orphan to the sweep. A read of the types that fails
        leaves the prices out and never fails the plan.

        Raises `ApiError` when the list cannot be had whole."""
        var found = sweep(self._api, self._owner, List[AcquireId]())
        var prices = Dict[String, UInt64]()
        try:
            var offers = self._api.instance_types()
            for offer in offers:
                prices[offer.name] = offer.price_cents_per_hour
        except:
            prices = Dict[String, UInt64]()
        var plan = AbortPlan()
        for held in found.orphans:
            plan.running.append(_listed(held, prices))
        for held in found.suspects:
            plan.partial.append(_listed(held, prices))
        return plan^

    def stop(mut self, id: String) raises StopError:
        """Terminates the instance `id` if it is wholly the scheduler's, and
        reads it back. An instance already gone, or going, is a success.

        Raises `StopError` for an instance that is not wholly ours, and for an
        answer that shows nothing."""
        var released = release(self._api, self._owner, self._probed, HostRef(id))
        if released.is_gone() or released.is_terminating():
            return
        if released.is_refused():
            raise StopError("refused: the instance is not wholly the scheduler's (" + String(released.claim) + ")")
        raise StopError("no answer; run the abort again")


def _listed(held: Held, prices: Dict[String, UInt64]) -> Listed:
    var price = Optional[UInt64]()
    var found = prices.get(held.offer)
    if found:
        price = Optional[UInt64](found.value())
    return Listed(
        held.id.as_str(),
        held.offer.copy(),
        held.zone.value() if held.zone else String(),
        price,
    )
