# Ported from crates/js-registry/tests/host_contract.rs.

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Breach
from js_registry import Binding, PoolConfig, Refusal, ShapeFault
from js_registry.testing import Fixture, class_, config, cred, fixture, fixture_of, hello, host, map
from js_types import ExecMode, HostId, ProviderId, Resources, Shape
from js_wire import Hello, Taint
from js_wire import refusal as wire_refusal


def pool(exec: ExecMode) raises -> Fixture:
    return fixture_of(config(4)^.with_exec(exec))


def gpu_pool() raises -> Fixture:
    var resources = Resources.new(4000, UInt64(8) << 30, 1, Optional[String]("nvidia-a10"))
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "macos"))
    var shape = Shape.new(resources^, map(pairs))
    var gpu = PoolConfig.new(ProviderId.new("builders"), class_(), shape^, 4)
    return fixture_of(gpu^.with_exec(ExecMode.Container))


def reporting(name: String, pairs: List[Tuple[String, String]]) -> Hello:
    var claim = hello(name)
    var extra = map(pairs)
    for key in extra.keys():
        claim.capabilities.insert(key.copy(), extra.get(key).value())
    return claim^


def gpu_reporting(name: String, pairs: List[Tuple[String, String]]) -> Hello:
    var claim = reporting(name, pairs)
    claim.shape.gpus = 1
    claim.shape.gpu_class = Optional[String]("nvidia-a10")
    return claim^


def _p(k: String, v: String) -> Tuple[String, String]:
    return (k.copy(), v.copy())


def _runtime_exec(mode: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append(_p("runtime", mode))
    out.append(_p("exec", mode))
    return out^


# (ported)
def test_a_host_that_meets_the_contract_is_admitted() raises:
    var fx = pool(ExecMode.Container)
    _ = fx.hello(reporting("both", _runtime_exec("container")), cred("t"))
    var only = List[Tuple[String, String]]()
    only.append(_p("runtime", "container"))
    _ = fx.hello(reporting("only-runtime", only), cred("t"))
    assert_equal(len(fx.registry.hosts()), 2)


# (ported)
def test_no_runtime_is_refused_host_contract() raises:
    var fx = pool(ExecMode.Container)
    var refused = fx.refused_hello(hello("old"), cred("t"))
    assert_true(refused == Refusal.HostContract("runtime"))
    assert_equal(String(refused.code()), String(wire_refusal.HOST_CONTRACT))
    assert_equal(refused.field().value(), "runtime")
    assert_true("runtime" in String(refused))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_another_mode_is_refused_execution_mismatch() raises:
    var fx = pool(ExecMode.SandboxExec)
    var refused = fx.refused_hello(reporting("c", _runtime_exec("container")), cred("t"))
    assert_true(refused == Refusal.ExecutionMismatch("exec"))
    assert_equal(String(refused.code()), String(wire_refusal.EXECUTION_MISMATCH))
    assert_equal(refused.field().value(), "exec")
    assert_true("exec" in String(refused))

    var runtime_only = List[Tuple[String, String]]()
    runtime_only.append(_p("runtime", "container"))
    var second = fx.refused_hello(reporting("r", runtime_only), cred("t"))
    assert_true(second == Refusal.ExecutionMismatch("runtime"))
    assert_equal(len(fx.registry.hosts()), 0)

    _ = fx.hello(reporting("m", _runtime_exec("sandbox-exec")), cred("t"))


# (ported)
def test_a_gpu_pool_needs_the_toolkit() raises:
    var fx = gpu_pool()
    var bare = gpu_reporting("bare", _runtime_exec("container"))
    var refused = fx.refused_hello(bare, cred("t"))
    assert_true(refused == Refusal.HostContract("gpu-toolkit"))
    assert_equal(len(fx.registry.hosts()), 0)

    var toolkit = List[Tuple[String, String]]()
    toolkit.append(_p("runtime", "container"))
    toolkit.append(_p("gpu-toolkit", "true"))
    _ = fx.hello(gpu_reporting("whole", toolkit), cred("t"))


# (ported)
def test_a_host_reporting_no_gpu_needs_no_toolkit() raises:
    var fx = gpu_pool()
    _ = fx.hello(reporting("no-gpu", _runtime_exec("container")), cred("t"))
    var listed = fx.registry.hosts()
    assert_equal(listed[0].shape.resources().gpus(), UInt64(0))
    assert_false(Bool(listed[0].shape.resources().gpu_class()))
    var refused = fx.refused_hello(gpu_reporting("gpu", _runtime_exec("container")), cred("t"))
    assert_true(refused == Refusal.HostContract("gpu-toolkit"))


# (ported)
def test_the_contract_is_checked_before_the_shape() raises:
    var fx = pool(ExecMode.Container)
    var linux = hello("linux")
    linux.capabilities.insert("os", "linux")
    assert_true(fx.refused_hello(linux, cred("t")) == Refusal.HostContract("runtime"))
    var only = List[Tuple[String, String]]()
    only.append(_p("runtime", "container"))
    var linux2 = reporting("linux", only)
    linux2.capabilities.insert("os", "linux")
    assert_true(fx.refused_hello(linux2, cred("t")) == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    var small = reporting("small", only)
    small.shape.cpu_millis = 100
    _ = fx.hello(small, cred("t"))


# (ported)
def test_a_pool_without_a_mode_requires_nothing() raises:
    var fx = fixture(4)
    _ = fx.hello(hello("old"), cred("t"))
    var all = _runtime_exec("container")
    all.append(_p("gpu-toolkit", "true"))
    _ = fx.hello(reporting("new", all), cred("t"))
    var odd = List[Tuple[String, String]]()
    odd.append(_p("runtime", "sandbox-exec"))
    _ = fx.hello(reporting("odd", odd), cred("t"))


# (ported)
def test_breaches_become_refusals() raises:
    var missing = Refusal.from_breach(Breach.Missing("runtime"))
    assert_true(missing == Refusal.HostContract("runtime"))
    var mismatch = Refusal.from_breach(Breach.Mismatch("exec"))
    assert_true(mismatch == Refusal.ExecutionMismatch("exec"))
    assert_false(Bool(Refusal.ShapeNotAccepted(ShapeFault.BelowFloor).field()))
    assert_false(Bool(Refusal.HostContract("runtime").reason()))
    assert_false(Bool(config(1).exec()))
    assert_true(config(1)^.with_exec(ExecMode.SandboxExec).exec().value() == ExecMode.SandboxExec)


def heard(fx: Fixture, name: String) raises -> Bool:
    for view in fx.registry.hosts():
        if view.id == host(name):
            return view.heard_since_hello
    raise Error("no such host")


# (ported)
def test_a_host_is_heard_since_hello_only_after_a_heartbeat() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    assert_false(heard(fx, "a"))
    fx.beat("a", epoch)
    assert_true(heard(fx, "a"))
    fx.pass_grace()
    epoch = fx.join("a", "t")
    assert_false(heard(fx, "a"))
    fx.beat("a", epoch)
    assert_true(heard(fx, "a"))


# (ported)
def test_a_restored_host_reads_as_heard_until_it_says_hello() raises:
    var taint = Taint(String("residue"), Optional[String](), Optional[String]())
    var fx = fixture(2)
    var binding = Binding(cred("t"), None).with_taint(Optional[Taint](taint^))
    fx.registry.restore_tainted(host("a"), binding^)
    assert_true(heard(fx, "a"))
    var epoch = fx.join("a", "t")
    assert_false(heard(fx, "a"))
    fx.beat("a", epoch)
    assert_true(heard(fx, "a"))


def main() raises:
    test_a_host_that_meets_the_contract_is_admitted()
    test_no_runtime_is_refused_host_contract()
    test_another_mode_is_refused_execution_mismatch()
    test_a_gpu_pool_needs_the_toolkit()
    test_a_host_reporting_no_gpu_needs_no_toolkit()
    test_the_contract_is_checked_before_the_shape()
    test_a_pool_without_a_mode_requires_nothing()
    test_breaches_become_refusals()
    test_a_host_is_heard_since_hello_only_after_a_heartbeat()
    test_a_restored_host_reads_as_heard_until_it_says_hello()
    print("test_host_contract: PASS")
