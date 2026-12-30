# Ported from crates/js-registry/tests/share_class.rs.

from std.testing import assert_false, assert_true

from js_registry import ConfigError, PoolConfig
from js_registry.testing import class_, config, pool_shape
from js_types import Admission as ClassAdmission
from js_types import ClassId, Dims, ProviderId, ResourceClass


def book(name: String) raises -> ResourceClass:
    return ResourceClass.new(ClassId.new(name), ClassAdmission.Book(Dims()), 0)


def pool() raises -> PoolConfig:
    return PoolConfig.new(ProviderId.new("builders"), class_(), pool_shape(), 4)


# (ported)
def test_a_share_class_books_part_of_a_host_and_is_not_the_pools_own() raises:
    assert_false(Bool(pool().share_class()))
    var shared = pool()^.with_share_class(book("share"))
    assert_true(shared.share_class().value() == book("share"))
    var whole_refused = False
    var whole_pool = pool()
    try:
        _ = whole_pool^.with_share_class(ResourceClass.whole_node())
    except e:
        whole_refused = e == ConfigError.ShareClass()
    assert_true(whole_refused)
    var own_refused = False
    var own_pool = pool()
    var own_class = book(String(class_().id().as_str()))
    try:
        _ = own_pool^.with_share_class(own_class^)
    except e:
        own_refused = e == ConfigError.ShareClass()
    assert_true(own_refused)


def main() raises:
    test_a_share_class_books_part_of_a_host_and_is_not_the_pools_own()
    print("test_share_class: PASS")
