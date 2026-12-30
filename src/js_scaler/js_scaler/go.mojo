# =============================================================================
# go.mojo: the go of a pool: when its first launch since it was last in `Plan`
# was made, which starts its budget since the go, and what happens to the
# records of machines that leave the month window.
#
# The port of crates/js-scaler/src/go.rs, as free functions over a `Pass`.
# =============================================================================

from .caps import MONTH, billed_until, spent_since
from .input import Input
from .millis import saturating_add
from .passes import Pass
from .record import Phase, Record
from .records import Go
from .settings import LaunchMode, Settings


def end_go(mut p: Pass, input: Input):
    """Ends the go of every pool the input has that is not live now: in `Plan`
    mode by its setting or by its `live_until`. The go began at the pool's first
    launch after it was last seen not live (see `begin_go`), so the next one
    begins a new budget. A pool this input does not have keeps its go: its
    absence may be a moment's.

    The failure brake does not end a go. A pool tripped to `Plan` by the brake
    keeps its go (the trip is not its `launch` setting), and a reset keeps it
    too, so the spend since the go keeps counting across a trip and a reset: a
    reset never re-opens a cap on it."""
    for pool in input.pools:
        if pool.settings.mode(p.now) != LaunchMode.Live:
            _ = p.records.go.remove(pool.settings.pool)


def begin_go(mut p: Pass, pool: String):
    """Begins the go of `pool` at this step if it has none: called by the step
    that makes the pool's launch, and so written with the record of that launch
    before the machine is asked for. The go is thus the first launch of a pool
    since it was last seen in `Plan`. No machine exists before it, so the
    budget since the go loses nothing of what this go spent. What a machine of
    an earlier go that still runs accrues before this first launch is not in
    the budget since the go (it is in the day and month windows).

    A pool that was switched to `Plan` and back to live while the scaler was
    down has no step that saw the switch, so its go stays: the budget since the
    go then covers both goes, which errs toward spending less."""
    if not p.records.go.contains(pool):
        p.records.go.insert(pool.copy(), Go(p.now, 0))


def note_kind(mut p: Pass, settings: Settings):
    """Notes the provider kind the pool launches with, for the kind totals that
    outlive the pool's place in the file. Written with the launch that notes
    it, and only when it changes; a pool with no kind notes none. A pool whose
    providers are of more than one kind notes none and forgets the one it had,
    so that once it leaves the file its records count in every kind's total,
    the cautious side."""
    var mixed = False
    for each in settings.providers():
        if each.kind != settings.kind:
            mixed = True
    if mixed:
        _ = p.records.pool_kinds.remove(settings.pool)
    elif settings.kind.byte_length() > 0:
        var held = p.records.pool_kinds.get(settings.pool)
        if not held or held.value() != settings.kind:
            p.records.pool_kinds.insert(settings.pool.copy(), settings.kind.copy())


def forget(mut p: Pass, input: Input):
    """Forgets the records that no longer count and whose billed time has left
    the month window (the longest window of any total), and the refused ones.
    What a forgotten record cost since its pool's go is added to the go's
    `settled`, so the budget since the go does not lose it with the record."""
    var kept = List[Record]()
    var gone = List[Record]()
    var month_ago = p.now.back(MONTH)
    for record in p.records.instances:
        var timeout = input.boot_timeout(record.pool)
        var costs = record.counts() or billed_until(record, timeout, p.now) > month_ago
        # A refused acquire never was a machine and costs nothing: it goes at
        # once, so a pool that is refused over and over does not grow its
        # records.
        if record.phase != Phase.Refused and costs:
            kept.append(record.copy())
        else:
            gone.append(record.copy())
    p.records.instances = kept^
    for record in gone:
        var held = p.records.go.get(record.pool)
        if held:
            var go = held.value()
            var timeout = input.boot_timeout(record.pool)
            var spent = spent_since(record, timeout, p.now, go.at)
            go.settled = saturating_add(go.settled, spent)
            p.records.go.insert(record.pool.copy(), go)
