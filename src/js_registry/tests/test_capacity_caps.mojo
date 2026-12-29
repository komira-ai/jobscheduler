# =============================================================================
# test_capacity_caps.mojo: what the `static` provider says it can serve and whom
# it verifies, through the life of the host table: the capabilities as hosts
# join, are replaced, removed and forgotten, and an instance's binding through
# silence, restart and reuse.
#
# The port of the last tests of crates/js-registry/tests/capacity.rs:
# capabilities_follow_replacement_removal_and_forgetting and
# verify_instance_follows_the_binding_through_silence_restart_and_reuse.
#
# Catches: capabilities kept stale after a host changed or left, a union that
# loses a value another host still reports, a verification that keeps a stale
# identity after the host left or changed machines, and one that loses a
# binding put back after a restart.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Observed, ProviderCaps
from js_registry import Binding, MIN_LOST_RETENTION_MS
from js_registry.testing import cred, host
from js_registry.testing_capacity import (
    Provider,
    hello_of,
    on_instance,
    open_pool,
    operator_removes,
    provider,
    reference,
    reporting,
    restore_awaiting,
)
from js_types import HostState
from js_wire import DEFAULT_GRACE_MS, Taint

comptime RETENTION_MS: UInt64 = MIN_LOST_RETENTION_MS


def os_of(text: String) -> Optional[String]:
    return Optional[String](text)


def none() -> Optional[String]:
    return Optional[String]()


def joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def caps_text(static_hosts: Provider) -> String:
    """The capabilities as three lists: operating systems, architectures, GPU
    classes, each comma joined, and the three separated by a space."""
    var caps = static_hosts.capabilities()
    var classes = List[String]()
    for model in caps.accelerators():
        classes.append(model.as_str())
    return joined(caps.os()) + " " + joined(caps.arch()) + " " + joined(classes)


# (ported)
def test_capabilities_follow_replacement_removal_and_forgetting() raises:
    var fx = open_pool(8, RETENTION_MS)
    var static_hosts = provider(fx)
    restore_awaiting(fx, "w")
    assert_true(static_hosts.capabilities() == ProviderCaps())
    assert_equal(static_hosts.capacity().supplied, UInt32(1))

    _ = fx.hello(reporting("l1", os_of("linux"), os_of("x86_64"), os_of("nvidia-a10")), cred("t"))
    _ = fx.hello(reporting("l2", os_of("linux"), os_of("aarch64"), os_of("nvidia-h100")), cred("t"))
    var m_first = fx.hello(reporting("m", os_of("macos"), none(), none()), cred("t")).epoch
    _ = fx.hello(reporting("n", none(), os_of("x86_64"), none()), cred("t"))
    assert_equal(caps_text(static_hosts), "linux,macos arm64,x86_64 nvidia-a10,nvidia-h100")

    operator_removes(fx, "l2")
    assert_equal(caps_text(static_hosts), "linux,macos x86_64 nvidia-a10")
    operator_removes(fx, "l1")
    assert_equal(caps_text(static_hosts), "macos x86_64 ")

    fx.pass_grace()
    var m = fx.hello(reporting("m", os_of("linux"), os_of("aarch64"), none()), cred("t")).epoch
    assert_true(m > m_first)
    assert_equal(caps_text(static_hosts), "linux arm64,x86_64 ")

    fx.advance_ms(DEFAULT_GRACE_MS)
    fx.beat("m", m)
    fx.advance_ms(RETENTION_MS)
    assert_true(static_hosts.observe(reference("n")) == Observed.Absent())
    assert_equal(caps_text(static_hosts), "linux arm64 ")


# (ported)
def test_verify_instance_follows_the_binding_through_silence_restart_and_reuse() raises:
    var fx = open_pool(4, RETENTION_MS)
    var static_hosts = provider(fx)
    _ = fx.hello(on_instance("a", "i-1"), cred("t"))
    _ = fx.hello(on_instance("f", "i-9"), cred("t"))
    fx.pass_grace()
    assert_equal(static_hosts.verify_instance(hello_of("a", Optional[String]("i-1"))).value().as_str(), "a")

    var binding = fx.registry.bindings().get(host("a")).value().copy()
    var restarted = open_pool(4, RETENTION_MS)
    var taint = Taint("check", Optional[String](), Optional[String]())
    restarted.registry.restore_tainted(host("a"), binding^.with_taint(Optional[Taint](taint^)))
    var after_restart = provider(restarted)
    assert_true(restarted.registry.hosts()[0].state == HostState.Awaiting)
    assert_equal(after_restart.verify_instance(hello_of("a", Optional[String]("i-1"))).value().as_str(), "a")
    assert_false(Bool(after_restart.verify_instance(hello_of("a", Optional[String]("i-2")))))

    operator_removes(fx, "a")
    assert_false(Bool(static_hosts.verify_instance(hello_of("a", Optional[String]("i-1")))))
    fx.advance_ms(RETENTION_MS)
    assert_true(static_hosts.observe(reference("f")) == Observed.Absent())
    assert_false(Bool(static_hosts.verify_instance(hello_of("f", Optional[String]("i-9")))))

    _ = fx.hello(on_instance("a", "i-2"), cred("t"))
    assert_equal(static_hosts.verify_instance(hello_of("a", Optional[String]("i-2"))).value().as_str(), "a")
    assert_false(Bool(static_hosts.verify_instance(hello_of("a", Optional[String]("i-1")))))


def main() raises:
    test_capabilities_follow_replacement_removal_and_forgetting()
    test_verify_instance_follows_the_binding_through_silence_restart_and_reuse()
    print("test_capacity_caps: PASS")
