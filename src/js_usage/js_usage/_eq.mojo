# =============================================================================
# _eq.mojo: equality of optionals, for the `__eq__` of the package's records.
# Internal to the package (its name starts with an underscore); the root
# re-exports nothing of it.
#
# There is no Rust file this ports: Rust derives `PartialEq` for `Option`. A
# copy of the helper of src/js_jobs/js_jobs/_eq.mojo, as that one is private to
# its package.
#
# Differences from the Rust code: none.
# =============================================================================


def _opt_eq[T: Copyable & Equatable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are empty, or both hold equal values."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()
