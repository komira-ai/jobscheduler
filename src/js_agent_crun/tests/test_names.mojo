# =============================================================================
# test_names.mojo: the name of a lease and the tag of an agent in it, and the
# labels the crun runtime records.
#
# Ports: the pins of `agent_tag`, `container_name`, `NAME_PREFIX`, `TAG_LEN`
# and `NAME_MAX` of crates/js-agent/src/cli_runtime/mod.rs that js_agent_engine
# pins in tests/test_engine_names.mojo (the Rust tests reach them through the
# runtime tests of crates/js-agent/tests/agent/cli_runtime/), and the text of
# crates/js-agent/src/lifecycle/runtime/label.rs.
#
# Differences from the Rust tests: the Rust ones have no unit test of their
# own for the two functions; the values of `agent_tag` are computed with the
# FNV-1a 64 definition by a script and spelled out here.
#
# Catches: two agents that name a lease alike (a tag that ignores the host
# id), a tag that is not 16 lowercase digits (a name outside the grammar), a
# run id cut or accepted past 128 bytes of name, a byte outside
# `[A-Za-z0-9._-]` accepted in a name (a path separator in a lease's
# directory), and a label key that changes (a restarted agent would not know
# its own containers).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_agent_crun.labels import (
    KEYING_JOB,
    LABEL_AGENT,
    LABEL_CPU_MILLIS,
    LABEL_CREATED_MS,
    LABEL_DISK_BYTES,
    LABEL_GPUS,
    LABEL_HOST_PORTS,
    LABEL_ISOLATION,
    LABEL_KEYING,
    LABEL_LEASE,
    LABEL_MEMORY_BYTES,
    LABEL_NETWORK,
    LABEL_NETWORK_PORTS,
    LABEL_RUN,
    LABEL_SLOT,
    LABEL_WALL_MS,
)
from js_agent_crun.names import NAME_MAX, NAME_PREFIX, NameErrorKind, TAG_LEN, agent_tag, container_name


def _refused(host: String, run: String) -> String:
    """The text the refusal of `run` gives, or `accepted`."""
    try:
        _ = container_name(host, run)
    except e:
        if e.kind != NameErrorKind.BAD_RUN_ID:
            return "wrong kind"
        return e.message.copy()
    return "accepted"


# Catches: a tag that ignores the host id or is not 16 lowercase digits.
def test_the_agent_tag_is_the_fnv1a_hash_of_the_host_id() raises:
    assert_equal(agent_tag(""), "cbf29ce484222325", "the offset basis")
    assert_equal(agent_tag("a"), "af63dc4c8601ec8c")
    assert_equal(agent_tag("agent-a"), "9c3f6a8a5ba885b0")
    assert_equal(agent_tag("agent-b"), "9c3f6d8a5ba88ac9")
    assert_equal(agent_tag("agent-zz"), "2836d519bf4ce671")
    assert_equal(agent_tag("any host id at all, with spaces and é").byte_length(), TAG_LEN)
    assert_equal(TAG_LEN, 16)
    assert_equal(NAME_MAX, 128)
    assert_equal(String(NAME_PREFIX), "js-")


# Catches: two agents naming a lease alike, or a name longer than 128 bytes.
def test_a_lease_is_named_after_its_agent_and_run() raises:
    assert_equal(container_name("agent-a", "r1"), "js-9c3f6a8a5ba885b0-r1")
    assert_equal(container_name("agent-b", "r1"), "js-9c3f6d8a5ba88ac9-r1")
    assert_equal(container_name("agent-a", "a.b_c-D9"), "js-9c3f6a8a5ba885b0-a.b_c-D9")
    var longest = String("a") * 108
    var name = container_name("agent-a", longest)
    assert_equal(name.byte_length(), NAME_MAX, "the longest name is 128 bytes")
    assert_equal(name, "js-9c3f6a8a5ba885b0-" + longest)


# Catches: a byte outside the name grammar (a path separator in a lease's directory) or a run id past the limit accepted.
def test_a_run_id_that_is_no_name_is_refused() raises:
    var words = "the run id cannot be made a container name"
    var refused: List[String] = ["", "a b", "a/b", "a:b", "a=b", "aé", "..é", "a\nb", String("a") * 109]
    for run in refused:
        assert_equal(_refused("agent-a", run), words, run)
    assert_equal(_refused("agent-a", "."), "accepted", "a dot alone is a word; the ledger refuses it as a leaf")
    assert_equal(_refused("agent-a", String("a") * 108), "accepted")


# Catches: a label key that changes, so a restarted agent would not know its own containers.
def test_the_labels_are_the_keys_a_restarted_agent_reads() raises:
    assert_equal(String(LABEL_RUN), "jobscheduler.dev/run-id")
    assert_equal(String(LABEL_LEASE), "jobscheduler.dev/lease-id")
    assert_equal(String(LABEL_CPU_MILLIS), "jobscheduler.dev/cpu-millis")
    assert_equal(String(LABEL_MEMORY_BYTES), "jobscheduler.dev/memory-bytes")
    assert_equal(String(LABEL_DISK_BYTES), "jobscheduler.dev/disk-bytes")
    assert_equal(String(LABEL_GPUS), "jobscheduler.dev/gpus")
    assert_equal(String(LABEL_WALL_MS), "jobscheduler.dev/wall-ms")
    assert_equal(String(LABEL_ISOLATION), "jobscheduler.dev/isolation")
    assert_equal(String(LABEL_SLOT), "jobscheduler.dev/slot")
    assert_equal(String(LABEL_KEYING), "jobscheduler.dev/keying")
    assert_equal(String(KEYING_JOB), "job")
    assert_equal(String(LABEL_HOST_PORTS), "jobscheduler.dev/host-ports")
    assert_equal(String(LABEL_NETWORK), "jobscheduler.dev/network")
    assert_equal(String(LABEL_NETWORK_PORTS), "jobscheduler.dev/network-ports")
    assert_equal(String(LABEL_AGENT), "jobscheduler.dev/agent")
    assert_equal(String(LABEL_CREATED_MS), "jobscheduler.dev/created-ms")


def main() raises:
    test_the_agent_tag_is_the_fnv1a_hash_of_the_host_id()
    test_a_lease_is_named_after_its_agent_and_run()
    test_a_run_id_that_is_no_name_is_refused()
    test_the_labels_are_the_keys_a_restarted_agent_reads()
    print("test_names: PASS")
