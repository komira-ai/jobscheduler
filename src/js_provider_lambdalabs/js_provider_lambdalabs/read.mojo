# =============================================================================
# read.mojo: the read-only side of the API, for a caller that must be unable to
# spend: a handle that can list and cannot change anything at the account.
#
# The port of `read.rs` of the Rust crate js-provider-lambdalabs. A `Reader` is
# built over any `LambdaRead`, which has the two reads and nothing else, so its
# type cannot name a call that spends; this file names none. `Reader.connect`
# builds one over the real client.
# =============================================================================

from js_elastic import Claim, Held, HostStatus, SchedulerId

from .api import LambdaRead
from .error import ApiError
from .http_api import HttpApi, SetupError
from .key import ApiKey
from .kind import API_TIMEOUT_SECONDS
from .own import Owner, held_of


struct Tagged(Copyable, Movable):
    """What an account holds that carries this scheduler's marks."""

    # Wholly ours.
    var ours: List[Held]
    # Some of the marks, not all: they still bill and nothing touches them.
    var suspects: List[Held]

    def __init__(out self):
        self.ours = List[Held]()
        self.suspects = List[Held]()


struct Reader[R: LambdaRead](Movable):
    """A scheduler's view of an account through its reads only."""

    var _api: Self.R
    var _owner: Owner

    def __init__(out self, var api: Self.R, scheduler: SchedulerId):
        """A view of the account behind `api` for `scheduler`."""
        self._api = api^
        self._owner = Owner.new(scheduler)

    @staticmethod
    def connect(base_url: String, key: ApiKey, scheduler: SchedulerId) raises SetupError -> Reader[HttpApi]:
        """A view of the account at `base_url` for `scheduler`, on the real
        client with the limit of one call (30 seconds) and the bundled public
        roots. Call it as `Reader[HttpApi].connect`.

        Raises `SetupError` when the address cannot be used."""
        var api = HttpApi.connect(base_url, key, Optional[String](), API_TIMEOUT_SECONDS * 1000)
        return Reader[HttpApi](api^, scheduler)

    def tagged(self) raises ApiError -> Tagged:
        """What the account holds that carries this scheduler's marks, in
        every region and in the order listed: the wholly marked as `ours`, the
        half marked as `suspects`. Terminated instances, other schedulers' and
        unmarked ones are left out.

        Raises `ApiError` when the list cannot be had whole: never an empty
        view."""
        var found = Tagged()
        var rows = self._api.read_instances()
        for instance in rows:
            if instance.status == HostStatus.Terminated():
                continue
            var claim = self._owner.claim(instance)
            if claim == Claim.Ours:
                found.ours.append(held_of(instance))
            elif claim == Claim.Suspect:
                found.suspects.append(held_of(instance))
        return found^

    def prices(self) raises ApiError -> Dict[String, UInt64]:
        """The price in US cents per hour of each instance type, by name.

        Raises `ApiError` when the types cannot be read."""
        var prices = Dict[String, UInt64]()
        var offers = self._api.read_instance_types()
        for offer in offers:
            prices[offer.name] = offer.price_cents_per_hour
        return prices^
