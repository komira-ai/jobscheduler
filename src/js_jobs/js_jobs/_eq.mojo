# =============================================================================
# _eq.mojo: equality of optionals and lists of values, for the `__eq__` of the
# package's records. Internal to the package (its name starts with an
# underscore); the root re-exports nothing of it.
#
# There is no Rust file this ports: Rust derives `PartialEq` for `Option` and
# `Vec`. The two helpers are the ones src/js_types/js_types/job.mojo uses.
#
# Differences from the Rust code: none.
# =============================================================================


def _opt_eq[T: Copyable & Equatable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are empty, or both hold equal values."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def _list_eq[T: Copyable & Equatable](a: List[T], b: List[T]) -> Bool:
    """Whether both lists hold equal values in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True
