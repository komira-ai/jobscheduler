# =============================================================================
# alert.mojo: what the shell tells an operator: the things the scaler counts and
# never releases on its own, and the one it released-or-should-have and did not.
#
# The port of crates/js-lease-server/src/scaler/alert.rs. Each alert has a key that
# holds while the thing it names holds, so the shell says it once and says it again
# only if it clears and comes back. The alerts are one map ordered by key, as the
# Rust `BTreeMap` is; the texts are the Rust ones word for word, with `{:?}` of a
# string spelled by `debug_text`.
# =============================================================================

from js_scaler import (
    HostMark,
    Input,
    Millis,
    OrderedMap,
    Phase,
    Record,
    Settings,
    State,
    saturating_add,
    set_contains,
    set_insert,
)

from .journal import debug_text


def _twice(value: UInt64) -> UInt64:
    """Twice `value`, or the largest `UInt64` when that does not fit."""
    return saturating_add(value, value)


def _alert(kind: String, record: Record, what: String) -> Tuple[String, String]:
    """The key and the text of an alert of `kind` about `record`."""
    var cloud = String()
    if record.cloud_id:
        cloud = record.cloud_id.value().copy()
    var key = kind + ":" + record.pool + ":" + record.name + ":" + cloud
    var text = String(
        what,
        ": pool ",
        debug_text(record.pool),
        ", name ",
        debug_text(record.name),
        ", provider id ",
        debug_text(cloud),
        ", phase ",
        record.phase,
        "; release it at the provider",
    )
    return (key^, text^)


def _unmarked(input: Input, name: String) -> Bool:
    """Whether `input` shows the host `name` booking nothing, running nothing, not
    set aside for a request and not marked releasing."""
    for ref host in input.hosts:
        if host.id.as_str() != name or not host.lease_given_up or host.busy:
            continue
        if not host.mark or host.mark.value() == HostMark.Draining:
            return True
    return False


def alerts(
    state: State,
    input: Input,
    now: Millis,
    settings: Settings,
    unremoved: List[String],
) -> OrderedMap[String, String]:
    """The alerts that hold now, by key.

    - An `Orphan` record: a machine of ours that no record knows. It is counted
      against the caps and never released by the scaler; the operator releases it
      at the provider.
    - A record of a pool the server no longer has: it stays counted and no step
      reconciles it, so the operator releases the machine and removes the record.
    - A silent host that books nothing, runs nothing and is not set aside for a
      request, and is still not marked releasing at twice `unknown_hold` (the step
      drains and marks it at `unknown_hold`).
    - A host in `unremoved`: the registry still holds the host of a machine that is
      gone and refuses to remove it (a lease is booked on it).
    - A record that has been `Releasing` for longer than `boot_timeout` and
      `unknown_hold` together: the provider does not confirm the machine gone.
    - A pool in `brake` that is tripped: too many boots failed in a row, and it
      stays in plan until an operator resets it.
    - An offer in `cooled_offers`: the hello of a machine acquired for it did not
      match it. It holds while the cool-down holds and names the offer and the
      dimensions that failed.
    """
    var out = OrderedMap[String, String]()
    var hold = settings.unknown_hold
    var known = List[String]()
    for ref pool in input.pools:
        _ = set_insert(known, pool.settings.pool.copy())
    for ref record in state.records.instances:
        if record.phase == Phase.Orphan:
            var said = _alert("orphan", record, "a machine of ours that no record knows")
            out.insert(said[0].copy(), said[1].copy())
    for ref record in state.records.instances:
        if record.counts() and not set_contains(known, record.pool):
            var said = _alert("pool", record, "a record of a pool this server does not have")
            out.insert(said[0].copy(), said[1].copy())
    var late = _twice(hold)
    for i in range(len(state.silent)):
        var name = state.silent.key_at(i)
        if now.since(state.silent.value_at(i)) >= late and _unmarked(input, name):
            out.insert(
                "silent:" + name,
                String(
                    "host ",
                    name,
                    " has been silent past twice unknown_hold, books nothing and is not marked releasing; its machine is still held",
                ),
            )
    for ref name in unremoved:
        out.insert(
            "remove:" + name,
            String(
                "the registry still holds the host ",
                name,
                " of a machine that is gone, because a lease is booked on it; its slot is not free, and the removal is tried again every tick",
            ),
        )
    var bound = saturating_add(settings.boot_timeout, hold)
    for ref record in state.records.instances:
        if record.phase == Phase.Releasing and now.since(record.since) >= bound:
            var said = _alert("releasing", record, "a machine whose release the provider does not confirm")
            out.insert(said[0].copy(), said[1].copy())
    for i in range(len(state.records.brake)):
        var pool = state.records.brake.key_at(i)
        if state.records.brake.value_at(i).tripped_at:
            out.insert(
                "brake:" + pool,
                String(
                    "pool ",
                    debug_text(pool),
                    " is in plan: failed boots in a row tripped the failure brake, and it launches nothing until an operator resets it (POST /v1/pools/",
                    pool,
                    "/brake/reset)",
                ),
            )
    for ref cooled in state.records.cooled_offers:
        var zone = String("-")
        if cooled.zone:
            zone = cooled.zone.value().copy()
        var failed = String()
        for i in range(len(cooled.failed)):
            if i > 0:
                failed += ", "
            failed += cooled.failed[i].name()
        out.insert(
            String("offer:", cooled.provider, ":", cooled.offer, ":", zone),
            String(
                "offer ",
                debug_text(cooled.offer),
                " of provider ",
                debug_text(cooled.provider),
                " in zone ",
                debug_text(zone),
                " is cooled down until ",
                cooled.until.as_millis(),
                " ms: the hello of host ",
                debug_text(cooled.host),
                " of pool ",
                debug_text(cooled.pool),
                " did not match it in ",
                failed,
                "; the machine was released and a failed boot counted toward the pool's brake, so check the provider's catalog row and the accelerator alias for the offer",
            ),
        )
    return out^
