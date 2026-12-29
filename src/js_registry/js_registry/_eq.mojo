# =============================================================================
# _eq.mojo: equality of the optionals and of the wire `Taint`, which has no
# `__eq__` of its own, for the `__eq__` of the package's records. Internal to
# the package (its name starts with an underscore).
#
# Not a port of a Rust file: Rust derives `PartialEq` for `Option` and for
# `Taint`. A taint is equal to another when its reason, run id and check are.
# =============================================================================

from js_wire import Taint


def opt_eq[T: Copyable & Equatable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are empty, or both hold equal values."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def taint_eq(a: Taint, b: Taint) -> Bool:
    """Whether two taints agree field for field."""
    return a.reason == b.reason and opt_eq(a.run_id, b.run_id) and opt_eq(a.check, b.check)


def opt_taint_eq(a: Optional[Taint], b: Optional[Taint]) -> Bool:
    """Whether both are empty, or both hold equal taints."""
    if not a or not b:
        return not a and not b
    return taint_eq(a.value(), b.value())
