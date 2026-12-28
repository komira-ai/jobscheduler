# =============================================================================
# test_refusal.mojo: the refusal codes (refusal.mojo): the exact text of every
# code a Rust snapshot pins, the class `bundle_class` gives each code a bundle
# start can meet, and how `RefusalClass` compares and writes.
#
# Ports the Rust cases of crates/js-agent-wire/tests/wire.rs
# (`refusal_codes_snapshot`, `provider_wait_snapshot`) and
# tests/bundle_program.rs (`every_bundle_refusal_has_its_class`,
# `the_bundle_refusal_codes_are_spelled_as_published`). The expected texts are
# copied from those tests, not from refusal.mojo: a code is text a deployed
# peer matches on, so a rename here must turn a test red.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.refusal import (
    BODY_TOO_LARGE,
    BUNDLE_DENIED,
    BUNDLE_DIGEST_REQUIRED,
    BUNDLE_FETCH_FAILED,
    BUNDLE_INDEX,
    BUNDLE_NO_SPACE,
    BUNDLE_NOT_ALLOWED,
    BUNDLE_NOT_HELD,
    BUNDLE_OS_TOO_OLD,
    BUNDLE_PENDING,
    BUNDLE_REGISTRY_NOT_ALLOWED,
    BUNDLE_UNSUPPORTED,
    BUNDLE_XCODE_MISMATCH,
    CWD_IN_TREE,
    ENV_UNSUPPORTED,
    EXCLUSIVE_NOT_READY,
    EXECUTION_MISMATCH,
    FUSE_DEVICE_NOT_ALLOWED,
    FUSE_JOBS_NOT_ALLOWED,
    HOST_BOUND,
    HOST_CONTRACT,
    HOST_HELD,
    HOST_JOBS_NOT_ALLOWED,
    HOST_LISTED,
    HOST_LIVE,
    HOST_LOST,
    HOST_NOT_REGISTERED,
    HOST_PORT_LOST,
    HOST_PORT_REMAP_UNSUPPORTED_HERE,
    HOST_STOP,
    HOST_TAINTED,
    IMAGE_DIGEST_REQUIRED,
    IMAGE_NOT_ALLOWED,
    IMAGE_UNAVAILABLE,
    IMAGE_UNSUPPORTED_HERE,
    INPUT_NOT_ALLOWED,
    INPUT_UNAVAILABLE,
    INPUT_UNREADABLE,
    INVALID_BUNDLE,
    INVALID_ENV,
    INVALID_FILE,
    INVALID_HEARTBEAT,
    INVALID_HELLO,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_LOG_CREDENTIAL,
    INVALID_LOG_SINK,
    INVALID_MOUNT,
    INVALID_PROGRAM,
    INVALID_REPLY,
    INVALID_WELCOME,
    LIMITS_EXCEED_SHAPE,
    MOUNT_TARGET_UNSUPPORTED_HERE,
    NATIVE_UNSUPPORTED,
    NETWORK_ABOVE_CEILING,
    NO_CAPABLE_HOST,
    NO_CAPACITY,
    NO_FULL_DISK_ACCESS,
    NO_MATCHING_POOL,
    NOT_HELD,
    NOT_READY,
    OPEN_FILES_OVER,
    OUTPUTS_UNSUPPORTED_HERE,
    POOL_FULL,
    PORT_ABOVE_CEILING,
    PORTS_NOT_SUPPORTED,
    PLATFORM_MISMATCH,
    PROVIDER_FAILED,
    PROVIDER_REFUSED,
    PROVIDER_WAIT,
    QUOTA_UNAVAILABLE,
    RATE_LIMITED,
    RESERVED_LABEL,
    ROOTFS_UNSUPPORTED_HERE,
    RUN_UNSUPPORTED,
    SESSION_MISMATCH,
    SESSION_UNAVAILABLE,
    SHAPE_NOT_ACCEPTED,
    SILENCE_STOP,
    STALE_EPOCH,
    TOO_MANY_INPUTS_HERE,
    TREE_INVALID,
    TREE_PLACEMENT_UNSUPPORTED,
    TREE_READ_FAILED,
    TREE_STALLED,
    TREE_UNAVAILABLE,
    TREE_UNSUPPORTED_HERE,
    UNKNOWN_HOST,
    UNKNOWN_POOL,
    UNSUPPORTED_PROTOCOL,
    VM_UNAVAILABLE,
    WALL_TIME_NOT_POSITIVE,
    RefusalClass,
    bundle_class,
)


def _joined(codes: List[StaticString]) -> String:
    """The codes in order, one space between each, as Rust's `join(" ")`."""
    var out = String()
    for i in range(len(codes)):
        if i > 0:
            out += " "
        out += codes[i]
    return out


def test_every_refusal_code_is_spelled_as_the_rust_snapshot_pins() raises:
    """The constants of `refusal_codes_snapshot`, in its order, join to its
    exact text. A deployed agent or server matches on these texts, so a
    renamed, respelled or swapped code fails here. Catches a code whose text
    differs from the Rust crate's."""
    var codes: List[StaticString] = [
        INVALID_HELLO,
        RESERVED_LABEL,
        WALL_TIME_NOT_POSITIVE,
        INVALID_JOB,
        INVALID_IMAGE,
        IMAGE_DIGEST_REQUIRED,
        INVALID_MOUNT,
        INVALID_FILE,
        HOST_LIVE,
        HOST_TAINTED,
        STALE_EPOCH,
        UNKNOWN_HOST,
        NOT_HELD,
        HOST_LOST,
        NO_CAPACITY,
        HOST_NOT_REGISTERED,
        LIMITS_EXCEED_SHAPE,
        HOST_JOBS_NOT_ALLOWED,
        FUSE_JOBS_NOT_ALLOWED,
        FUSE_DEVICE_NOT_ALLOWED,
        UNSUPPORTED_PROTOCOL,
        INVALID_HEARTBEAT,
        INVALID_WELCOME,
        INVALID_REPLY,
        UNKNOWN_POOL,
        SHAPE_NOT_ACCEPTED,
        HOST_CONTRACT,
        EXECUTION_MISMATCH,
        POOL_FULL,
        HOST_BOUND,
        SESSION_MISMATCH,
        SESSION_UNAVAILABLE,
        HOST_LISTED,
        RATE_LIMITED,
        BODY_TOO_LARGE,
        EXCLUSIVE_NOT_READY,
        NO_CAPABLE_HOST,
        NO_MATCHING_POOL,
        NOT_READY,
        INVALID_PROGRAM,
        INVALID_ENV,
        NATIVE_UNSUPPORTED,
        INVALID_BUNDLE,
        BUNDLE_DIGEST_REQUIRED,
        QUOTA_UNAVAILABLE,
        NETWORK_ABOVE_CEILING,
        PORT_ABOVE_CEILING,
        PORTS_NOT_SUPPORTED,
        PLATFORM_MISMATCH,
        IMAGE_UNSUPPORTED_HERE,
        RUN_UNSUPPORTED,
        ENV_UNSUPPORTED,
        IMAGE_NOT_ALLOWED,
        INVALID_LOG_SINK,
        INVALID_LOG_CREDENTIAL,
        VM_UNAVAILABLE,
        IMAGE_UNAVAILABLE,
        TREE_UNAVAILABLE,
        TREE_INVALID,
        TREE_READ_FAILED,
        TREE_STALLED,
        TREE_PLACEMENT_UNSUPPORTED,
        TREE_UNSUPPORTED_HERE,
        OUTPUTS_UNSUPPORTED_HERE,
        TOO_MANY_INPUTS_HERE,
        CWD_IN_TREE,
        INPUT_NOT_ALLOWED,
        INPUT_UNAVAILABLE,
        PROVIDER_REFUSED,
        PROVIDER_FAILED,
        ROOTFS_UNSUPPORTED_HERE,
        MOUNT_TARGET_UNSUPPORTED_HERE,
        HOST_PORT_REMAP_UNSUPPORTED_HERE,
        INPUT_UNREADABLE,
        HOST_PORT_LOST,
        SILENCE_STOP,
        HOST_STOP,
        OPEN_FILES_OVER,
        HOST_HELD,
        NO_FULL_DISK_ACCESS,
    ]
    var expected = (
        "invalid-hello reserved-label wall-time-not-positive invalid-job invalid-image "
        + "image-digest-required invalid-mount invalid-file host-live host-tainted stale-epoch unknown-host not-held"
        + " host-lost "
        + "no-capacity host-not-registered limits-exceed-shape host-jobs-not-allowed fuse-jobs-not-allowed"
        + " fuse-device-not-allowed "
        + "unsupported-protocol invalid-heartbeat invalid-welcome invalid-reply unknown-pool "
        + "shape-not-accepted host-contract execution-mismatch pool-full host-bound session-mismatch"
        + " session-unavailable host-listed rate-limited "
        + "body-too-large exclusive-not-ready no-capable-host no-matching-pool not-ready invalid-program"
        + " invalid-env native-unsupported invalid-bundle bundle-digest-required quota-unavailable "
        + "network-above-ceiling port-above-ceiling ports-not-supported "
        + "platform-mismatch image-unsupported-here run-unsupported env-unsupported image-not-allowed "
        + "invalid-log-sink invalid-log-credential vm-unavailable image-unavailable "
        + "tree-unavailable tree-invalid tree-read-failed tree-stalled tree-placement-unsupported "
        + "tree-unsupported-here outputs-unsupported-here too-many-inputs-here cwd-in-tree "
        + "input-not-allowed input-unavailable provider-refused provider-failed rootfs-unsupported-here "
        + "mount-target-unsupported-here host-port-remap-unsupported-here input-unreadable "
        + "host-port-lost silence-stop host-stop open-files-over host-held no-full-disk-access"
    )
    assert_equal(_joined(codes), expected)


def test_every_bundle_refusal_code_is_spelled_as_published() raises:
    """The bundle codes of `the_bundle_refusal_codes_are_spelled_as_published`,
    in its order, join to its exact text. Catches a renamed bundle code, which
    the snapshot above does not list."""
    var codes: List[StaticString] = [
        BUNDLE_UNSUPPORTED,
        BUNDLE_PENDING,
        BUNDLE_NOT_HELD,
        BUNDLE_NO_SPACE,
        BUNDLE_OS_TOO_OLD,
        BUNDLE_XCODE_MISMATCH,
        BUNDLE_NOT_ALLOWED,
        BUNDLE_DENIED,
        BUNDLE_REGISTRY_NOT_ALLOWED,
        BUNDLE_FETCH_FAILED,
        BUNDLE_INDEX,
    ]
    assert_equal(
        _joined(codes),
        "bundle-unsupported bundle-pending bundle-not-held bundle-no-space bundle-os-too-old "
        + "bundle-xcode-mismatch bundle-not-allowed bundle-denied bundle-registry-not-allowed "
        + "bundle-fetch-failed bundle-index",
    )


def test_the_provider_wait_word_is_spelled_as_published() raises:
    """`input-unavailable: provider-wait` is the detail a provider's wait
    makes, which a server reads to send the job back to the queue, as
    `provider_wait_snapshot` pins. Catches a renamed wait word."""
    assert_equal(String(INPUT_UNAVAILABLE, ": ", PROVIDER_WAIT), "input-unavailable: provider-wait")


def test_every_bundle_refusal_has_its_class() raises:
    """Each code of the Rust `every_bundle_refusal_has_its_class` lists gets its
    class: the twelve the farm is at fault for give `Farm`, the four the
    request is at fault for give `Request`, and a code outside both (an image
    refusal, `native-unsupported`, the empty text, a prefix of a bundle code)
    gives none. Catches a farm code classed as the request's fault, which a
    client would cache as the action's result, and the reverse."""
    var farm: List[StaticString] = [
        BUNDLE_UNSUPPORTED,
        BUNDLE_PENDING,
        BUNDLE_NOT_HELD,
        BUNDLE_NO_SPACE,
        BUNDLE_OS_TOO_OLD,
        BUNDLE_XCODE_MISMATCH,
        BUNDLE_NOT_ALLOWED,
        BUNDLE_DENIED,
        BUNDLE_REGISTRY_NOT_ALLOWED,
        BUNDLE_FETCH_FAILED,
        IMAGE_NOT_ALLOWED,
        NO_FULL_DISK_ACCESS,
    ]
    var request: List[StaticString] = [
        BUNDLE_DIGEST_REQUIRED,
        INVALID_BUNDLE,
        BUNDLE_INDEX,
        INVALID_ENV,
    ]
    for code in farm:
        var class_ = bundle_class(String(code))
        assert_true(Bool(class_), String(code))
        assert_true(class_.value() == RefusalClass.Farm, String(code))
    for code in request:
        var class_ = bundle_class(String(code))
        assert_true(Bool(class_), String(code))
        assert_true(class_.value() == RefusalClass.Request, String(code))
    var unclassed: List[String] = [String(INVALID_IMAGE), String(NATIVE_UNSUPPORTED), "", "bundle"]
    for code in unclassed:
        assert_false(Bool(bundle_class(code)), code)


def test_a_refusal_class_equals_itself_alone_and_writes_its_rust_name() raises:
    """`Farm` equals `Farm` and not `Request`, and the reverse, through both
    `==` and `!=`; each writes the Rust variant's name. Catches the two classes
    comparing equal or writing the same text."""
    assert_true(RefusalClass.Farm == RefusalClass.Farm)
    assert_true(RefusalClass.Request == RefusalClass.Request)
    assert_false(RefusalClass.Farm == RefusalClass.Request)
    assert_false(RefusalClass.Request == RefusalClass.Farm)
    assert_true(RefusalClass.Farm != RefusalClass.Request)
    assert_false(RefusalClass.Farm != RefusalClass.Farm)
    assert_false(RefusalClass.Request != RefusalClass.Request)
    assert_equal(String(RefusalClass.Farm), "Farm")
    assert_equal(String(RefusalClass.Request), "Request")


def main() raises:
    test_every_refusal_code_is_spelled_as_the_rust_snapshot_pins()
    test_every_bundle_refusal_code_is_spelled_as_published()
    test_the_provider_wait_word_is_spelled_as_published()
    test_every_bundle_refusal_has_its_class()
    test_a_refusal_class_equals_itself_alone_and_writes_its_rust_name()
    print("test_refusal: PASS")
