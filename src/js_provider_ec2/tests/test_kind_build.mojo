# =============================================================================
# test_kind_build.mojo: `build`, the `ec2` kind over the cloud's real client.
#
# The port of build_checks_the_table_then_makes_the_cloud_client
# (crates/js-provider-ec2/tests/offline/kind.rs). The client is made and never
# called: no call leaves this test. It is a file of its own because the client
# (`HttpEc2`, `Credentials`) is the next group's, so this test can only pass once
# that group has landed; test_kind.mojo does not wait for it.
#
# The API these tests assume (js_provider_ec2/kind.mojo, as test_kind.mojo says,
# and):
#   build[K: Clock](table: TomlValue, ctx: Context[K]) raises Refused ->
#     Built[HttpEc2[...], K]: the same checks as `build_over`, before any client
#     is made, then the provider over the signed HTTPS client of the cloud
#     (credentials from `Credentials.standard()`, which reads no secret at build).
#   comptime API_TIMEOUT_NS: UInt64 = 30_000_000_000.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock
from toml import TomlValue, parse_toml

from js_elastic import SchedulerId

from js_provider_ec2.kind import API_TIMEOUT_NS, Context, Refused, build

comptime _IMAGE: String = "ami-0123456789abcdef0"


def _table(rest: String) raises -> TomlValue:
    var text = String('region = "region-a"\nimages = { x86_64 = "') + _IMAGE + '" }\n' + rest
    return parse_toml(text.as_bytes())


def _context(live: Bool) raises -> Context[ManualClock]:
    return Context[ManualClock](
        scheduler=SchedulerId.new("sched-one"),
        max_machines=4,
        live=live,
        clock=ManualClock(),
    )


def _refusal(table: TomlValue) raises -> Refused:
    var ctx = _context(False)
    try:
        _ = build(table, ctx)
    except refused:
        return refused^
    raise Error("the table should be refused")


def test_build_checks_the_table_then_makes_the_cloud_client() raises:
    """`build` checks the same rules as `build_over` before it makes any client
    (a faulty table is refused with the same field and words) and a good table
    builds the provider over the cloud's client, which is made and never called,
    whether the pool is live or not; one call to the cloud may take 30 seconds.
    It catches a `build` that skips the checks and a client that cannot be made
    from a good table."""
    var refused = _refusal(_table('api_key = "x"'))
    assert_equal(refused.field, "api_key")
    assert_equal(
        refused.reason,
        "unknown field; known: region, purchase, images, allowed_instance_types, capacity_block_hours",
    )
    var good = _table("")
    _ = build(good, _context(True))
    _ = build(good, _context(False))
    assert_equal(API_TIMEOUT_NS, UInt64(30_000_000_000))


def main() raises:
    test_build_checks_the_table_then_makes_the_cloud_client()
    print("test_kind_build: PASS")
