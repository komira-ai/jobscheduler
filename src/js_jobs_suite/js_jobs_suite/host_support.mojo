# =============================================================================
# host_support.mojo: the assertions of the host, host-row and idempotency
# checks that compare an answer with a refusal.
#
# Not a port of one Rust file: the checks of crates/js-jobs/src/suite/
# {host_live,host_rows,hosts,idempotency}.rs compare `Result` values with
# `assert_eq!(.., Err(JobStoreError::X{..}))` and `matches!(.., Err(..))`.
#
# Differences from the Rust code: a refusal is an `Optional[JobStoreError]`
# (none when the call answered), taken by a `try` at the call site, because a
# raising call cannot be passed as a value; `expect_refused` is the
# `assert_eq!` of such a pair, and `expect_answered` the `.expect(..)`.
# =============================================================================

from js_jobs.error import JobStoreError

from .say import debug_list, debug_quoted


def debug_process(process: Optional[String]) -> String:
    """`process` as Rust's `{:?}` writes an `Option<&str>`."""
    if process is None:
        return String("None")
    return String("Some(") + debug_quoted(process.value()) + ")"


def _shown(refusal: Optional[JobStoreError]) -> String:
    if refusal is None:
        return String("Ok(..)")
    return String("Err(") + String(refusal.value()) + ")"


def expect_refused(
    got: Optional[JobStoreError],
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """Rust's `assert_eq!(result, Err(want), "{name}: {what}")`: raises
    `"<name>: <what> (left: <got>, right: <want>)"` unless the call was
    refused with exactly `want`."""
    if got is None or not (got.value() == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + _shown(got)
            + ", right: Err("
            + String(want)
            + "))"
        )


def expect_answered(
    got: Optional[JobStoreError], name: String, what: String
) raises:
    """Rust's `.expect(what)` on a call: raises `"<name>: <what>: <error>"`
    when the call was refused."""
    if got is not None:
        raise Error(name + ": " + what + ": " + String(got.value()))


def expect_any_refusal(
    got: Optional[JobStoreError], name: String, what: String
) raises:
    """Rust's `assert!(result.is_err(), "{name}: {what}")`."""
    if got is None:
        raise Error(name + ": " + what)


def expect_refusal_kind(
    got: Optional[JobStoreError], kind: UInt8, name: String, what: String
) raises:
    """Rust's `assert!(matches!(result, Err(JobStoreError::<Kind> { .. })),
    "{name}: {what}")`: raises unless the call was refused with an error of the
    kind `kind` (a `JobStoreError.<KIND>` constant), whatever its payload."""
    if got is None or got.value().kind() != kind:
        raise Error(name + ": " + what + " (got " + _shown(got) + ")")


def expect_lines(
    got: List[String], want: List[String], name: String, what: String
) raises:
    """Rust's `assert_eq!(got, want, "{name}: {what}")` of two lists of text:
    raises `"<name>: <what> (left: <got>, right: <want>)"` unless they are
    equal."""
    if not (got == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: "
            + debug_list(got)
            + ", right: "
            + debug_list(want)
            + ")"
        )
