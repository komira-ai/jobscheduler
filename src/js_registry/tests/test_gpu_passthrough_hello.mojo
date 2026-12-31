# Ported from crates/js-registry/tests/gpu_passthrough_hello.rs.

from std.testing import assert_equal, assert_true

from js_registry import PoolConfig, Refusal
from js_registry.testing import Fixture, class_, cred, fixture, fixture_of, hello, map
from js_types import ExecMode, ProviderId, Resources, Shape
from js_wire import Hello


def gpu_pool() raises -> Fixture:
    var resources = Resources.new(4000, UInt64(8) << 30, 1, Optional[String]("nvidia-a10"))
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "macos"))
    var shape = Shape.new(resources^, map(pairs))
    var gpu = PoolConfig.new(ProviderId.new("builders"), class_(), shape^, 4)
    return fixture_of(gpu^.with_exec(ExecMode.Container))


def gpu_hello(host: String, pairs: List[Tuple[String, String]]) -> Hello:
    var claim = hello(host)
    var extra = map(pairs)
    for key in extra.keys():
        claim.capabilities.insert(key.copy(), extra.get(key).value())
    claim.shape.gpus = 1
    claim.shape.gpu_class = Optional[String]("nvidia-a10")
    return claim^


# (ported)
def test_gpu_passthrough_is_admitted_as_information_and_needed_by_no_pool() raises:
    var plain = fixture(4)
    var with_key = hello("with")
    with_key.capabilities.insert("gpu-passthrough", "true")
    with_key.validate()
    _ = plain.hello(with_key, cred("t"))
    _ = plain.hello(hello("without"), cred("t"))
    assert_equal(len(plain.registry.hosts()), 2)

    var gpus = gpu_pool()
    var toolkit = List[Tuple[String, String]]()
    toolkit.append(("runtime", "container"))
    toolkit.append(("gpu-toolkit", "true"))
    var passing = List[Tuple[String, String]]()
    passing.append(("runtime", "container"))
    passing.append(("gpu-toolkit", "true"))
    passing.append(("gpu-passthrough", "true"))
    _ = gpus.hello(gpu_hello("old", toolkit), cred("t"))
    _ = gpus.hello(gpu_hello("new", passing), cred("t"))
    var no_toolkit = List[Tuple[String, String]]()
    no_toolkit.append(("runtime", "container"))
    no_toolkit.append(("gpu-passthrough", "true"))
    var refused = gpus.refused_hello(gpu_hello("crun", no_toolkit), cred("t"))
    assert_true(refused == Refusal.HostContract("gpu-toolkit"))
    assert_equal(len(gpus.registry.hosts()), 2)


def main() raises:
    test_gpu_passthrough_is_admitted_as_information_and_needed_by_no_pool()
    print("test_gpu_passthrough_hello: PASS")
