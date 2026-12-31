# =============================================================================
# provider_rank.mojo: the machine provider a worker's host came from, and where
# its platform lists that provider.
#
# The port of `ProviderRank` of crates/js-sched/src/provider_rank.rs. Pass 1
# places on the first provider in that order that has a free capable host, and
# the score decides only among the hosts of that provider.
#
# Differences from the Rust code:
# - Not ported here: `Worker.provider_order` and `of_first_provider`, which
#   read the scheduler's `Worker`; they come with it.
# - `ProviderRank.provider()` answers a copy of the provider.
# - The struct orders as Rust's derived `Ord` does: by position, then by
#   provider (`js_placer.room` keeps its own copy of the struct).
# =============================================================================

from js_types import ProviderId


struct ProviderRank(Comparable, Copyable, Equatable, Movable):
    """A machine provider and its position in the order its platform lists the
    providers, 0 first. Ranks order by position; the provider names whose
    position it is."""

    # Where the platform lists the provider, 0 first.
    var _position: UInt32
    # The provider.
    var _provider: ProviderId

    def __init__(out self, var provider: ProviderId, position: UInt32):
        """The rank of `provider`, listed at `position` (0 first)."""
        self._position = position
        self._provider = provider^

    @staticmethod
    def new(var provider: ProviderId, position: UInt32) -> Self:
        """The rank of `provider`, listed at `position` (0 first)."""
        return Self(provider^, position)

    def position(self) -> UInt32:
        """Where the platform lists the provider, 0 first."""
        return self._position

    def provider(self) -> ProviderId:
        """The provider."""
        return self._provider.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._position == other._position
            and self._provider == other._provider
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self._position != other._position:
            return self._position < other._position
        return self._provider < other._provider

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other
