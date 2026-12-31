# =============================================================================
# any_provider.mojo: the one type that stands for the provider a pool's kind
# chooses at run time.
#
# Rust holds a `Box<dyn CapacityProvider>`; Mojo has no dynamic dispatch, so
# `AnyProvider` is a closed variant of the three providers the server builds
# (`lambdalabs`, `ec2`, `gce`), as `Kinds` makes them. Each call is forwarded to
# the variant held, those with a default in the trait included (`checks`,
# `unresolved`, `is_gone`, `events`), so a provider's own answer is never
# replaced by the default. Its catalog future and its event stream are variants
# of the three providers' own.
#
# The type of each provider is a parameter, so a test can hold providers over
# fakes. A copy is the same provider, as a copy of any provider is.
# =============================================================================

from async_api.token import CancellationToken

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    CatalogFuture,
    CheckResult,
    EventStream,
    Held,
    Hello,
    HostRef,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    Released,
)
from js_types import ProviderId

comptime _LAMBDA: UInt8 = 0
comptime _EC2: UInt8 = 1
comptime _GCE: UInt8 = 2


struct AnyCatalog[
    L: CapacityProvider, E: CapacityProvider, G: CapacityProvider
](CatalogFuture, Movable):
    """The catalog call of the variant an `AnyProvider` holds."""

    var _tag: UInt8
    var _lambda: Optional[Self.L.Catalog]
    var _ec2: Optional[Self.E.Catalog]
    var _gce: Optional[Self.G.Catalog]

    def __init__(
        out self,
        tag: UInt8,
        var lambdalabs: Optional[Self.L.Catalog],
        var ec2: Optional[Self.E.Catalog],
        var gce: Optional[Self.G.Catalog],
    ):
        self._tag = tag
        self._lambda = lambdalabs^
        self._ec2 = ec2^
        self._gce = gce^

    def poll(
        mut self, cancel: CancellationToken
    ) raises ProviderError -> Optional[List[Offer]]:
        """Polls the variant's own future."""
        if self._tag == _LAMBDA:
            return self._lambda.value().poll(cancel)
        if self._tag == _EC2:
            return self._ec2.value().poll(cancel)
        return self._gce.value().poll(cancel)


struct AnyEvents[
    L: CapacityProvider, E: CapacityProvider, G: CapacityProvider
](EventStream, Movable):
    """The notices of the variant an `AnyProvider` holds."""

    var _tag: UInt8
    var _lambda: Optional[Self.L.Events]
    var _ec2: Optional[Self.E.Events]
    var _gce: Optional[Self.G.Events]

    def __init__(
        out self,
        tag: UInt8,
        var lambdalabs: Optional[Self.L.Events],
        var ec2: Optional[Self.E.Events],
        var gce: Optional[Self.G.Events],
    ):
        self._tag = tag
        self._lambda = lambdalabs^
        self._ec2 = ec2^
        self._gce = gce^

    def next(mut self) -> Optional[ProviderEvent]:
        """The next notice of the variant's own stream."""
        if self._tag == _LAMBDA:
            return self._lambda.value().next()
        if self._tag == _EC2:
            return self._ec2.value().next()
        return self._gce.value().next()


struct AnyProvider[
    L: CapacityProvider, E: CapacityProvider, G: CapacityProvider
](CapacityProvider, Copyable, Movable):
    """One of the three providers a pool's kind may build, forwarding each call
    to it."""

    comptime Catalog = AnyCatalog[Self.L, Self.E, Self.G]
    comptime Events = AnyEvents[Self.L, Self.E, Self.G]

    var _tag: UInt8
    var _lambda: Optional[Self.L]
    var _ec2: Optional[Self.E]
    var _gce: Optional[Self.G]

    def __init__(
        out self,
        tag: UInt8,
        var lambdalabs: Optional[Self.L],
        var ec2: Optional[Self.E],
        var gce: Optional[Self.G],
    ):
        self._tag = tag
        self._lambda = lambdalabs^
        self._ec2 = ec2^
        self._gce = gce^

    @staticmethod
    def lambdalabs(var provider: Self.L) -> Self:
        """The `lambdalabs` provider."""
        return Self(_LAMBDA, Optional[Self.L](provider^), None, None)

    @staticmethod
    def ec2(var provider: Self.E) -> Self:
        """The `ec2` provider."""
        return Self(_EC2, None, Optional[Self.E](provider^), None)

    @staticmethod
    def gce(var provider: Self.G) -> Self:
        """The `gce` provider."""
        return Self(_GCE, None, None, Optional[Self.G](provider^))

    def id(self) -> ProviderId:
        if self._tag == _LAMBDA:
            return self._lambda.value().id()
        if self._tag == _EC2:
            return self._ec2.value().id()
        return self._gce.value().id()

    def can_launch(self) -> Bool:
        if self._tag == _LAMBDA:
            return self._lambda.value().can_launch()
        if self._tag == _EC2:
            return self._ec2.value().can_launch()
        return self._gce.value().can_launch()

    def capabilities(self) -> ProviderCaps:
        if self._tag == _LAMBDA:
            return self._lambda.value().capabilities()
        if self._tag == _EC2:
            return self._ec2.value().capabilities()
        return self._gce.value().capabilities()

    def catalog(self) -> Self.Catalog:
        if self._tag == _LAMBDA:
            return Self.Catalog(
                _LAMBDA, Optional[Self.L.Catalog](self._lambda.value().catalog()), None, None
            )
        if self._tag == _EC2:
            return Self.Catalog(
                _EC2, None, Optional[Self.E.Catalog](self._ec2.value().catalog()), None
            )
        return Self.Catalog(
            _GCE, None, None, Optional[Self.G.Catalog](self._gce.value().catalog())
        )

    def capacity(self) -> Capacity:
        if self._tag == _LAMBDA:
            return self._lambda.value().capacity()
        if self._tag == _EC2:
            return self._ec2.value().capacity()
        return self._gce.value().capacity()

    def checks(self) -> List[CheckResult]:
        if self._tag == _LAMBDA:
            return self._lambda.value().checks()
        if self._tag == _EC2:
            return self._ec2.value().checks()
        return self._gce.value().checks()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        if self._tag == _LAMBDA:
            return self._lambda.value().host_prep(offer)
        if self._tag == _EC2:
            return self._ec2.value().host_prep(offer)
        return self._gce.value().host_prep(offer)

    def payload_limit(self) -> Int:
        if self._tag == _LAMBDA:
            return self._lambda.value().payload_limit()
        if self._tag == _EC2:
            return self._ec2.value().payload_limit()
        return self._gce.value().payload_limit()

    def acquire(self, request: AcquireRequest) -> Acquired:
        if self._tag == _LAMBDA:
            return self._lambda.value().acquire(request)
        if self._tag == _EC2:
            return self._ec2.value().acquire(request)
        return self._gce.value().acquire(request)

    def list(self) raises ProviderError -> List[Held]:
        if self._tag == _LAMBDA:
            return self._lambda.value().list()
        if self._tag == _EC2:
            return self._ec2.value().list()
        return self._gce.value().list()

    def release(self, id: HostRef) -> Released:
        if self._tag == _LAMBDA:
            return self._lambda.value().release(id)
        if self._tag == _EC2:
            return self._ec2.value().release(id)
        return self._gce.value().release(id)

    def unresolved(self) -> List[AcquireId]:
        if self._tag == _LAMBDA:
            return self._lambda.value().unresolved()
        if self._tag == _EC2:
            return self._ec2.value().unresolved()
        return self._gce.value().unresolved()

    def observe(self, id: HostRef) -> Observed:
        if self._tag == _LAMBDA:
            return self._lambda.value().observe(id)
        if self._tag == _EC2:
            return self._ec2.value().observe(id)
        return self._gce.value().observe(id)

    def is_gone(self, id: HostRef) -> Bool:
        if self._tag == _LAMBDA:
            return self._lambda.value().is_gone(id)
        if self._tag == _EC2:
            return self._ec2.value().is_gone(id)
        return self._gce.value().is_gone(id)

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        if self._tag == _LAMBDA:
            return self._lambda.value().verify_instance(hello)
        if self._tag == _EC2:
            return self._ec2.value().verify_instance(hello)
        return self._gce.value().verify_instance(hello)

    def events(self) -> Optional[Self.Events]:
        if self._tag == _LAMBDA:
            var stream = self._lambda.value().events()
            if not stream:
                return None
            return Optional[Self.Events](
                Self.Events(_LAMBDA, stream^, None, None)
            )
        if self._tag == _EC2:
            var stream = self._ec2.value().events()
            if not stream:
                return None
            return Optional[Self.Events](Self.Events(_EC2, None, stream^, None))
        var stream = self._gce.value().events()
        if not stream:
            return None
        return Optional[Self.Events](Self.Events(_GCE, None, None, stream^))
