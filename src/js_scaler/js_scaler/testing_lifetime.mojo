# =============================================================================
# testing_lifetime.mojo: the helpers the tests of the lifetime of a machine
# share.
#
# The port of `bounded` and `has` of crates/js-scaler/tests/lifetime.rs
# (`bounded` is also what the cloud's own bill reads its lifetime from). A test
# file cannot export a function, so they live in a public module of the
# package; nothing of the library reads it.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from .fixtures import settings
from .millis import MINUTE_NS
from .settings import Settings
from .state import Action


def bounded() -> Settings:
    """Live settings with a `max_age` of an hour, a lease ceiling of 30 minutes
    and the default prepare timeout (10), `unknown_hold` (30) and margin (10):
    140 minutes of cloud lifetime."""
    var made = settings("gpu")
    made.max_age = Optional[UInt64](60 * MINUTE_NS)
    made.max_lease_wall = Optional[UInt64](30 * MINUTE_NS)
    return made^


def contains(actions: List[Action], expected: Action) -> Bool:
    """Whether `expected` is among `actions`."""
    for action in actions:
        if action == expected:
            return True
    return False
