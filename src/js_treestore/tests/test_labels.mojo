# =============================================================================
# test_labels.mojo: run ids, digests and the texts of the store's errors.
#
# The ported test of crates/js-treestore/tests/treestore/ensure.rs:
#   run_ids_and_digests_are_checked.
# Also the `Display` texts of crates/js-treestore/src/error.rs, which the Rust
# tests read through `to_string()` in several files, pinned here by exact
# equality, one test for the labels and one for the errors.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_treestore import (
    BlobRef,
    Digest,
    ErrorKind,
    LabelError,
    RunId,
    Step,
    StoreError,
)


def _bad_run(text: String) -> Optional[LabelError]:
    try:
        _ = RunId.new(text)
        return None
    except e:
        return Optional[LabelError](e^)


def _bad_digest(text: String) -> Optional[LabelError]:
    try:
        _ = Digest.parse(text)
        return None
    except e:
        return Optional[LabelError](e^)


def test_run_ids_and_digests_are_checked() raises:
    """Good run ids and digests parse and read back as given, and each bad one
    is refused with the `LabelError` that names the label and quotes the text.
    Catches a run id that is not a file name, and a digest that is not
    `sha256:` and 64 lowercase hex digits."""
    for good in ["r1", "0", "a.b_c-d"]:
        assert_false(Bool(_bad_run(String(good))))
    for bad in ["", ".", "..", "-x", "_x", "A", "a/b", "a" * 129, "é"]:
        assert_true(Bool(_bad_run(String(bad))))
    assert_equal(RunId.new("r1").as_str(), "r1")
    assert_equal(String(RunId.new("r1")), "r1")
    assert_equal(String(_bad_run("A/b").value()), 'invalid run id: "A/b"')
    var ok = "sha256:" + String("a") * 64
    assert_equal(Digest.parse(ok).as_str(), ok)
    assert_equal(String(Digest.parse(ok)), ok)
    for bad in ["md5:00", "sha256:" + String("g") * 64, "sha256:" + String("A") * 64, "sha256:" + String("a") * 63]:
        assert_true(Bool(_bad_digest(String(bad))))
    assert_equal(String(_bad_digest("md5:00").value()), 'invalid digest: "md5:00"')


def test_labels_order_and_compare() raises:
    """Run ids and digests compare by their text, and a blob reference compares
    by digest and size. Catches an ordering that is not the text's."""
    var a = RunId.new("a")
    var b = RunId.new("b")
    assert_true(a < b and a <= b and b > a and b >= a and a != b and a == RunId.new("a"))
    var da = Digest.parse("sha256:" + String("a") * 64)
    var db = Digest.parse("sha256:" + String("b") * 64)
    assert_true(da < db and da <= db and db > da and db >= da and da != db and da == da)
    var one = BlobRef(da.copy(), 5)
    assert_true(one == BlobRef(da.copy(), 5))
    assert_true(one != BlobRef(da.copy(), 6))
    assert_true(one != BlobRef(db.copy(), 5))


def test_the_texts_of_the_errors_are_the_rust_display_texts() raises:
    """Every kind of error writes the text of the Rust variant, a `Cleanup`
    writes its chain, and a cleanup of a cleanup is one flat chain with the same
    text. Catches a message that changes under a port."""
    assert_equal(String(StoreError.fetch("source down")), "fetch: source down")
    assert_equal(
        String(StoreError.blob("sha256:aa", "sha256:bb", 7)),
        "blob sha256:aa arrived as 7 bytes hashing to sha256:bb",
    )
    assert_equal(
        String(StoreError.label(LabelError("run id", "A"))), 'invalid run id: "A"'
    )
    assert_equal(String(StoreError.unpack("bad layer")), "layer: bad layer")
    assert_equal(String(StoreError.seal("refused")), "seal: refused")
    assert_equal(String(StoreError.io("place tree", "ENOENT")), "place tree: ENOENT")
    assert_equal(String(StoreError.absent("sha256:aa")), "tree sha256:aa is not present")
    assert_equal(String(StoreError.busy()), "tree is pinned")
    assert_equal(String(StoreError.already_pinned()), "run already pins the tree")
    assert_equal(
        String(StoreError.no_space(1, 2, 3)), "no space: 1 bytes needed, 2 used of 3"
    )
    assert_equal(
        String(StoreError.locked("/s")), "the directory /s is held by another tree store"
    )
    assert_equal(
        String(StoreError.conflict("sha256:aa")),
        "tree sha256:aa is in place but is not one this store holds",
    )
    assert_equal(String(StoreError.crashed(Step.RENAMED)), "stopped after Renamed")
    var first = StoreError.cleanup(StoreError.busy(), StoreError.seal("x"))
    assert_true(first.kind() == ErrorKind.CLEANUP)
    assert_true(first.is_cleanup())
    assert_equal(String(first), "tree is pinned; then: seal: x")
    var second = StoreError.cleanup(first, StoreError.fetch("y"))
    assert_equal(String(second), "tree is pinned; then: seal: x; then: fetch: y")
    var nested = StoreError.cleanup(StoreError.busy(), second)
    assert_equal(
        String(nested), "tree is pinned; then: tree is pinned; then: seal: x; then: fetch: y"
    )
    assert_true(StoreError.busy().kind() == ErrorKind.BUSY)
    assert_false(StoreError.busy().is_cleanup())


def test_the_steps_are_ordered_and_named() raises:
    """The six steps compare in the order they happen and write their names.
    Catches a step list out of order."""
    var names: List[String] = [
        "Fetched", "Staged", "Unpacked", "Sealed", "Renamed", "Recorded",
    ]
    for i in range(6):
        var step = Step(_v=UInt8(i))
        assert_equal(String(step), names[i])
        assert_equal(String(step.name()), names[i])
        for j in range(6):
            var other = Step(_v=UInt8(j))
            assert_equal(step < other, i < j)
            assert_equal(step <= other, i <= j)
            assert_equal(step > other, i > j)
            assert_equal(step >= other, i >= j)
            assert_equal(step == other, i == j)
            assert_equal(step != other, i != j)
    var kinds: List[ErrorKind] = [
        ErrorKind.FETCH, ErrorKind.BLOB, ErrorKind.LABEL, ErrorKind.UNPACK,
        ErrorKind.SEAL, ErrorKind.IO, ErrorKind.ABSENT, ErrorKind.BUSY,
        ErrorKind.ALREADY_PINNED, ErrorKind.NO_SPACE, ErrorKind.LOCKED,
        ErrorKind.CONFLICT, ErrorKind.CLEANUP, ErrorKind.CRASHED,
    ]
    var texts: List[String] = [
        "Fetch", "Blob", "Label", "Unpack", "Seal", "Io", "Absent", "Busy",
        "AlreadyPinned", "NoSpace", "Locked", "Conflict", "Cleanup", "Crashed",
    ]
    for i in range(len(kinds)):
        assert_equal(String(kinds[i]), texts[i])
        assert_true(kinds[i] == kinds[i])
        assert_true((i == 0) or kinds[i] != kinds[i - 1])


def main() raises:
    test_run_ids_and_digests_are_checked()
    test_labels_order_and_compare()
    test_the_texts_of_the_errors_are_the_rust_display_texts()
    test_the_steps_are_ordered_and_named()
    print("test_labels: PASS")
