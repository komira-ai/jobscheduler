# =============================================================================
# hooks.mojo: what runs just before the next commit (or the next scan) of an
# `Interfere`, as a value.
#
# The port of the closures that crates/js-jobs/src/suite/*.rs and the tests of
# crates/js-jobs/src/store/*_tests.rs give to `Interfere::before_next` (85
# sites: scratchpad HOOKS.md maps every one to the constructor below that
# replaces it). A Rust hook is a `Box<dyn FnOnce() + Send>` that captured a
# second `JobStore` over the wrapped store, its ids and keys; Mojo has no
# closures that can be stored, so a `Hook` is a list of steps, each of one of a
# closed set of kinds with its arguments:
#
# - `Hook.put`, `Hook.delete`, `Hook.txn`, `Hook.rewrite_now`: a commit on the
#   wrapped store, past the interference (`inner.txn(..).expect(..)`);
# - one step per `JobStore` operation the hooks run on a second writer
#   (`other.request_cancel(..)`, `other.place(..)`, `other.hello_node(..)`, ...);
# - `then`: the steps of one hook after the steps of another.
#
# `run_hook` runs the steps in order, each failing the hook with a message that
# names the step when it errors or when its answer is not the one the Rust
# closure asserted (`assert_eq!(other.forget_node(..), Ok(true))` is
# `Hook.forget_node`, which fails the hook unless the node was forgotten).
#
# Differences from the Rust code:
# - The second writer of a hook is a `JobStore` opened over the wrapped store
#   when the hook runs, not when the check built it: opening a store over rows
#   that are already open writes nothing (the suite pins it), so the writes are
#   the same. A check does not build `rig.other()` for a hook.
# - A hook that fails raises `StoreError.failed("hook failed: <step>: <why>")`
#   out of the commit it ran before (Rust panics out of it); the check then
#   fails with that text.
# - The messages `claim_dispatch` handed out are kept in `HookOut` (the
#   `Arc<Mutex<Vec<..>>>` that dispatch.rs gives its closure), which
#   `Interfere.take_hook_dispatched` reads.
# - `Hook.raise_deadlines_at_boot` raises the deadlines through a second writer
#   and commits the transaction on the wrapped store, as the Rust closure does.
# =============================================================================

from std.memory import ArcPointer

from js_state import Cond, Store, StoreError, StoreTime, Txn, Version
from js_types import CordonHolder, HostId, JobId
from js_types.cordon import Asker

from js_jobs.attempt import AttemptRecord
from js_jobs.ids import AllocationId, InstanceId, RandomIds
from js_jobs.node import NodeHello
from js_jobs.record import Booked, Capacity
from js_jobs.record_rows import DispatchMessage, MarkRecord
from js_jobs.result import JobEnd
from js_jobs.states import DispatchKind, EndReason, JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs.store.whole import Placement

from .beats import CountedBeat, KeepState

# The kinds of a hook step.
comptime _TXN: UInt8 = 0
comptime _REWRITE_NOW: UInt8 = 1
comptime _REQUEST_CANCEL: UInt8 = 2
comptime _PLACE: UInt8 = 3
comptime _PLACE_CLAIMED: UInt8 = 4
comptime _TRANSITION: UInt8 = 5
comptime _END_JOB: UInt8 = 6
comptime _FREE: UInt8 = 7
comptime _INSERT_QUEUED: UInt8 = 8
comptime _PUT_MARK: UInt8 = 9
comptime _CLAIM_DUTY: UInt8 = 10
comptime _CORDON_HOST: UInt8 = 11
comptime _UNCORDON_HOST: UInt8 = 12
comptime _BEAT_NODE: UInt8 = 13
comptime _FORGET_NODE: UInt8 = 14
comptime _HELLO_NODE: UInt8 = 15
comptime _HELLO_IN_POOL: UInt8 = 16
comptime _CLAIM_CALLBACKS: UInt8 = 17
comptime _CLAIM_DISPATCH: UInt8 = 18
comptime _ACK_DISPATCH: UInt8 = 19
comptime _RETRY_TXN: UInt8 = 20
comptime _RAISE_AT_BOOT: UInt8 = 21
comptime _DELETE_SWEPT: UInt8 = 22


struct HookOut(Copyable, Movable):
    """What the steps of a hook leave for the check: the messages the last
    `claim_dispatch` step handed out."""

    # Whether a `claim_dispatch` step ran.
    var has_dispatched: Bool
    # The messages the last `claim_dispatch` step handed out.
    var dispatched: List[DispatchMessage]

    def __init__(out self):
        """Nothing left yet."""
        self.has_dispatched = False
        self.dispatched = List[DispatchMessage]()


struct HookStep(Copyable, Movable):
    """One step of a `Hook`: a kind and the arguments of that kind. Built by
    the constructors of `Hook`, not by hand; the fields a kind does not use
    hold their defaults."""

    # Which kind of step (one of the module's `_...` constants).
    var kind: UInt8
    # The key of `rewrite_now`.
    var key: String
    # The transaction of `txn`.
    var txn: Txn
    # The job the operation is on.
    var id: Optional[JobId]
    # The jobs of `delete_swept`.
    var ids: List[JobId]
    # The host the operation is on.
    var host: Optional[HostId]
    # What a placement books.
    var booked: Optional[Booked]
    # The state `transition` moves from.
    var from_state: Optional[JobState]
    # The state `transition` moves to.
    var to_state: Optional[JobState]
    # The end of `end_job`.
    var end: Optional[JobEnd]
    # The reason of `free`.
    var reason: Optional[EndReason]
    # The job `insert_queued` records.
    var new_job: Optional[NewJob]
    # The mark `put_mark` puts.
    var mark: Optional[MarkRecord]
    # The duty of `claim_duty`, or the claimer of `claim_dispatch`.
    var text: String
    # A span in nanoseconds: a lease, a period or a grace.
    var ns: UInt64
    # Who asks `cordon_host`.
    var asker: Optional[Asker]
    # The epoch of `beat_node`.
    var epoch: UInt64
    # The sequence of `beat_node`.
    var seq: Optional[UInt64]
    # The version of `forget_node`.
    var version: Optional[Version]
    # The hello of `hello_node` and `hello_node_in_pool`.
    var hello: Optional[NodeHello]
    # The cap of `hello_node_in_pool`.
    var cap: Int
    # A time: the `now` of `claim_callbacks`, the `not_before` of `retry_txn`,
    # the boot of `raise_deadlines_at_boot`.
    var at: StoreTime
    # The limit of `claim_callbacks`.
    var limit: Int
    # The acknowledgements of `ack_dispatch`.
    var acks: List[Tuple[AllocationId, DispatchKind]]
    # The instance that claims callbacks.
    var by: Optional[InstanceId]
    # The attempt's end of `retry_txn`.
    var attempt: Optional[AttemptRecord]
    # A flag: `insert_queued` must create the job; `beat_node` counts its
    # beats with `CountedBeat` (else it keeps the state).
    var flag: Bool
    # What the step asserts of its answer, when it is not negative: the epoch
    # of a hello, the number of claims, messages or acknowledgements; for
    # `beat_node` 1 asks that the beat is applied.
    var want: Int

    def __init__(out self, kind: UInt8):
        """A step of `kind` with every argument at its default."""
        self.kind = kind
        self.key = String()
        self.txn = Txn()
        self.id = Optional[JobId]()
        self.ids = List[JobId]()
        self.host = Optional[HostId]()
        self.booked = Optional[Booked]()
        self.from_state = Optional[JobState]()
        self.to_state = Optional[JobState]()
        self.end = Optional[JobEnd]()
        self.reason = Optional[EndReason]()
        self.new_job = Optional[NewJob]()
        self.mark = Optional[MarkRecord]()
        self.text = String()
        self.ns = 0
        self.asker = Optional[Asker]()
        self.epoch = 0
        self.seq = Optional[UInt64]()
        self.version = Optional[Version]()
        self.hello = Optional[NodeHello]()
        self.cap = 0
        self.at = StoreTime.ZERO
        self.limit = 0
        self.acks = List[Tuple[AllocationId, DispatchKind]]()
        self.by = Optional[InstanceId]()
        self.attempt = Optional[AttemptRecord]()
        self.flag = False
        self.want = -1

    def name(self) -> String:
        """The name of the step's kind, as the failure of a hook says it."""
        var k = self.kind
        if k == _TXN:
            return "txn"
        if k == _REWRITE_NOW:
            return "rewrite_now"
        if k == _REQUEST_CANCEL:
            return "request_cancel"
        if k == _PLACE:
            return "place"
        if k == _PLACE_CLAIMED:
            return "place_claimed"
        if k == _TRANSITION:
            return "transition"
        if k == _END_JOB:
            return "end_job"
        if k == _FREE:
            return "free"
        if k == _INSERT_QUEUED:
            return "insert_queued"
        if k == _PUT_MARK:
            return "put_mark"
        if k == _CLAIM_DUTY:
            return "claim_duty"
        if k == _CORDON_HOST:
            return "cordon_host"
        if k == _UNCORDON_HOST:
            return "uncordon_host"
        if k == _BEAT_NODE:
            return "beat_node"
        if k == _FORGET_NODE:
            return "forget_node"
        if k == _HELLO_NODE:
            return "hello_node"
        if k == _HELLO_IN_POOL:
            return "hello_node_in_pool"
        if k == _CLAIM_CALLBACKS:
            return "claim_callbacks"
        if k == _CLAIM_DISPATCH:
            return "claim_dispatch"
        if k == _ACK_DISPATCH:
            return "ack_dispatch"
        if k == _RETRY_TXN:
            return "retry_txn"
        if k == _RAISE_AT_BOOT:
            return "raise_deadlines_at_boot"
        return "delete_swept"

    def on_store(self) -> Bool:
        """Whether the step is a commit on the wrapped store (not an
        operation of a second writer)."""
        return self.kind == _TXN or self.kind == _REWRITE_NOW


struct Hook(Copyable, Movable):
    """What runs just before the next commit of an `Interfere`: steps, in
    order. Build one with the constructors below and join two with `then`."""

    # The steps, in the order they run.
    var steps: List[HookStep]

    def __init__(out self):
        """A hook with no step."""
        self.steps = List[HookStep]()

    def __init__(out self, var steps: List[HookStep]):
        """A hook of `steps`."""
        self.steps = steps^

    @staticmethod
    def _of(var step: HookStep) -> Hook:
        """The hook of the one step `step`."""
        var steps = List[HookStep]()
        steps.append(step^)
        return Hook(steps^)

    def then(var self, var next: Hook) -> Hook:
        """This hook's steps and then `next`'s."""
        for i in range(len(next.steps)):
            self.steps.append(next.steps[i].copy())
        return self^

    def __len__(self) -> Int:
        """How many steps."""
        return len(self.steps)

    def has_operations(self) -> Bool:
        """Whether a step is an operation of a second writer (so running the
        hook opens a `JobStore` over the wrapped store)."""
        for i in range(len(self.steps)):
            if not self.steps[i].on_store():
                return True
        return False

    # ---- commits on the wrapped store --------------------------------------

    @staticmethod
    def txn(var txn: Txn) -> Hook:
        """`inner.txn(txn)`, which must commit."""
        var step = HookStep(_TXN)
        step.txn = txn^
        return Hook._of(step^)

    @staticmethod
    def put(key: String, var value: List[UInt8]) -> Hook:
        """`inner.txn(Txn::new().put(key, value, Cond::Any))`, which must
        commit."""
        return Hook.txn(Txn().put(key.copy(), value^, Cond.any()))

    @staticmethod
    def delete(key: String) -> Hook:
        """`inner.txn(Txn::new().delete(key, Cond::Any))`, which must
        commit."""
        return Hook.txn(Txn().delete(key.copy(), Cond.any()))

    @staticmethod
    def rewrite_now(key: String) -> Hook:
        """Reads the row `key` of the wrapped store when the hook runs and puts
        it back unchanged, `Cond::Any`: the same value at a new version, as
        another writer's commit leaves it. (A check that reads the row before
        it arms the hook uses `Hook.put` of that value, as Rust's `rewrite`
        does.)"""
        var step = HookStep(_REWRITE_NOW)
        step.key = key.copy()
        return Hook._of(step^)

    # ---- operations of a second writer -------------------------------------

    @staticmethod
    def request_cancel(id: JobId) -> Hook:
        """`other.request_cancel(id)`."""
        var step = HookStep(_REQUEST_CANCEL)
        step.id = Optional[JobId](id.copy())
        return Hook._of(step^)

    @staticmethod
    def place(id: JobId, host: HostId, booked: Booked) -> Hook:
        """`other.place(id, host, booked)`."""
        var step = HookStep(_PLACE)
        step.id = Optional[JobId](id.copy())
        step.host = Optional[HostId](host.copy())
        step.booked = Optional[Booked](booked.copy())
        return Hook._of(step^)

    @staticmethod
    def place_claimed(id: JobId, host: HostId, booked: Booked) -> Hook:
        """`other.place_claimed(id, host, booked, &Placement::default(),
        None)`."""
        var step = HookStep(_PLACE_CLAIMED)
        step.id = Optional[JobId](id.copy())
        step.host = Optional[HostId](host.copy())
        step.booked = Optional[Booked](booked.copy())
        return Hook._of(step^)

    @staticmethod
    def transition(id: JobId, expected: JobState, next: JobState) -> Hook:
        """`other.transition(id, expected, next)`."""
        var step = HookStep(_TRANSITION)
        step.id = Optional[JobId](id.copy())
        step.from_state = Optional[JobState](expected)
        step.to_state = Optional[JobState](next)
        return Hook._of(step^)

    @staticmethod
    def end_job(id: JobId, end: JobEnd) -> Hook:
        """`other.end_job(id, end)`."""
        var step = HookStep(_END_JOB)
        step.id = Optional[JobId](id.copy())
        step.end = Optional[JobEnd](end.copy())
        return Hook._of(step^)

    @staticmethod
    def free(id: JobId, reason: EndReason) -> Hook:
        """`other.free(id, reason)`."""
        var step = HookStep(_FREE)
        step.id = Optional[JobId](id.copy())
        step.reason = Optional[EndReason](reason)
        return Hook._of(step^)

    @staticmethod
    def insert_queued(job: NewJob, want_created: Bool = False) -> Hook:
        """`other.insert_queued(job)`; with `want_created`, the hook fails
        unless the call recorded the job (`assert!(inserted.created)`)."""
        var step = HookStep(_INSERT_QUEUED)
        step.new_job = Optional[NewJob](job.copy())
        step.flag = want_created
        return Hook._of(step^)

    @staticmethod
    def put_mark(mark: MarkRecord) -> Hook:
        """`other.put_mark(mark)`."""
        var step = HookStep(_PUT_MARK)
        step.mark = Optional[MarkRecord](mark.copy())
        return Hook._of(step^)

    @staticmethod
    def claim_duty(duty: String, period_ns: UInt64) -> Hook:
        """`assert!(other.claim_duty(duty, period))`: the hook fails unless the
        duty was claimed."""
        var step = HookStep(_CLAIM_DUTY)
        step.text = duty.copy()
        step.ns = period_ns
        return Hook._of(step^)

    @staticmethod
    def cordon_host(host: HostId, lease_ns: UInt64, by: Asker) -> Hook:
        """`other.cordon_host(host, lease, by)`."""
        var step = HookStep(_CORDON_HOST)
        step.host = Optional[HostId](host.copy())
        step.ns = lease_ns
        step.asker = Optional[Asker](by.copy())
        return Hook._of(step^)

    @staticmethod
    def uncordon_host(host: HostId) -> Hook:
        """`other.uncordon_host(host, None)`."""
        var step = HookStep(_UNCORDON_HOST)
        step.host = Optional[HostId](host.copy())
        return Hook._of(step^)

    @staticmethod
    def beat_node(
        host: HostId,
        epoch: UInt64,
        seq: Optional[UInt64],
        counted: Bool = False,
        want_applied: Bool = False,
    ) -> Hook:
        """`other.beat_node(host, epoch, seq, update)`, the update being
        `CountedBeat` with `counted` and `KeepState` otherwise; with
        `want_applied` the hook fails unless the beat was applied."""
        var step = HookStep(_BEAT_NODE)
        step.host = Optional[HostId](host.copy())
        step.epoch = epoch
        step.seq = seq.copy()
        step.flag = counted
        if want_applied:
            step.want = 1
        return Hook._of(step^)

    @staticmethod
    def forget_node(host: HostId, at: Version) -> Hook:
        """`assert_eq!(other.forget_node(host, at), Ok(true))`: the hook fails
        unless the node was forgotten."""
        var step = HookStep(_FORGET_NODE)
        step.host = Optional[HostId](host.copy())
        step.version = Optional[Version](at)
        return Hook._of(step^)

    @staticmethod
    def hello_node(
        host: HostId, hello: NodeHello, want_epoch: Int = -1
    ) -> Hook:
        """`other.hello_node(host, hello)`; with a `want_epoch` of 0 or more
        the hook fails unless the row's epoch is that."""
        var step = HookStep(_HELLO_NODE)
        step.host = Optional[HostId](host.copy())
        step.hello = Optional[NodeHello](hello.copy())
        step.want = want_epoch
        return Hook._of(step^)

    @staticmethod
    def hello_node_in_pool(
        host: HostId, hello: NodeHello, cap: Int, grace_ns: UInt64
    ) -> Hook:
        """`other.hello_node_in_pool(host, hello, cap, grace)`."""
        var step = HookStep(_HELLO_IN_POOL)
        step.host = Optional[HostId](host.copy())
        step.hello = Optional[NodeHello](hello.copy())
        step.cap = cap
        step.ns = grace_ns
        return Hook._of(step^)

    @staticmethod
    def claim_callbacks(
        by: InstanceId, at: StoreTime, limit: Int, want: Int = -1
    ) -> Hook:
        """`other.claim_callbacks(by, at, limit)`; with a `want` of 0 or more
        the hook fails unless it claimed that many."""
        var step = HookStep(_CLAIM_CALLBACKS)
        step.by = Optional[InstanceId](by.copy())
        step.at = at
        step.limit = limit
        step.want = want
        return Hook._of(step^)

    @staticmethod
    def claim_dispatch(
        host: HostId, claimer: String, lease_ns: UInt64, want: Int = -1
    ) -> Hook:
        """`other.claim_dispatch(host, claimer, lease)`, the messages it hands
        out kept for `Interfere.take_hook_dispatched`; with a `want` of 0 or
        more the hook fails unless it handed out that many."""
        var step = HookStep(_CLAIM_DISPATCH)
        step.host = Optional[HostId](host.copy())
        step.text = claimer.copy()
        step.ns = lease_ns
        step.want = want
        return Hook._of(step^)

    @staticmethod
    def ack_dispatch(
        host: HostId,
        acks: List[Tuple[AllocationId, DispatchKind]],
        want: Int = -1,
    ) -> Hook:
        """`other.ack_dispatch(host, acks)`; with a `want` of 0 or more the
        hook fails unless it deleted that many."""
        var step = HookStep(_ACK_DISPATCH)
        step.host = Optional[HostId](host.copy())
        step.acks = acks.copy()
        step.want = want
        return Hook._of(step^)

    @staticmethod
    def retry_txn(
        id: JobId, end: AttemptRecord, not_before: StoreTime
    ) -> Hook:
        """`other.retry_txn(id, end, not_before)`."""
        var step = HookStep(_RETRY_TXN)
        step.id = Optional[JobId](id.copy())
        step.attempt = Optional[AttemptRecord](end.copy())
        step.at = not_before
        return Hook._of(step^)

    @staticmethod
    def raise_deadlines_at_boot(boot: StoreTime) -> Hook:
        """`inner.txn(other.raise_deadlines_at_boot(Txn::new(), boot))`, which
        must commit: a second server's raise at `boot`."""
        var step = HookStep(_RAISE_AT_BOOT)
        step.at = boot
        return Hook._of(step^)

    @staticmethod
    def delete_swept(ids: List[JobId]) -> Hook:
        """`assert_eq!(other.delete_swept(ids), Ok(ids))`: the hook fails
        unless it deleted exactly the jobs of `ids`, in order."""
        var step = HookStep(_DELETE_SWEPT)
        step.ids = ids.copy()
        return Hook._of(step^)


def _commit_on[
    S: Store
](inner: ArcPointer[S], var txn: Txn, what: String) raises:
    """Commits `txn` on the wrapped store; fails unless it commits."""
    var outcome = inner[].txn(txn^)
    if not outcome.is_ok():
        raise Error(what + " lost its precondition: " + String(outcome.conflict()))


def _commit_step[S: Store](inner: ArcPointer[S], step: HookStep) raises:
    """Runs a step that is a commit on the wrapped store."""
    if step.kind == _TXN:
        _commit_on(inner, step.txn.copy(), "the commit")
    else:
        var row = inner[].get(step.key)
        if row is None:
            raise Error("the row " + step.key + " is absent")
        _commit_on(
            inner,
            Txn().put(step.key.copy(), row.value().value.copy(), Cond.any()),
            "the rewrite",
        )


def _step_wants(step: HookStep, got: Int, what: String) raises:
    """Fails unless `got` is what the step asked for, when it asked."""
    if step.want >= 0 and got != step.want:
        raise Error(
            what
            + ": "
            + String(got)
            + ", not "
            + String(step.want)
        )


def _run_step[
    S: Store
](
    jobs: JobStore[S, RandomIds],
    inner: ArcPointer[S],
    step: HookStep,
    mut out: HookOut,
) raises:
    """Runs one step that is an operation of a second writer, or a commit."""
    var k = step.kind
    if k == _TXN or k == _REWRITE_NOW:
        _commit_step(inner, step)
    elif k == _REQUEST_CANCEL:
        _ = jobs.request_cancel(step.id.value())
    elif k == _PLACE:
        _ = jobs.place(
            step.id.value(), step.host.value().copy(), step.booked.value()
        )
    elif k == _PLACE_CLAIMED:
        _ = jobs.place_claimed(
            step.id.value(),
            step.host.value(),
            step.booked.value(),
            Placement(),
            Optional[Capacity](),
        )
    elif k == _TRANSITION:
        _ = jobs.transition(
            step.id.value(), step.from_state.value(), step.to_state.value()
        )
    elif k == _END_JOB:
        _ = jobs.end_job(step.id.value(), step.end.value())
    elif k == _FREE:
        _ = jobs.free(step.id.value(), step.reason.value())
    elif k == _INSERT_QUEUED:
        var inserted = jobs.insert_queued(step.new_job.value())
        if step.flag and not inserted.created:
            raise Error("the job was not recorded")
    elif k == _PUT_MARK:
        _ = jobs.put_mark(step.mark.value().copy())
    elif k == _CLAIM_DUTY:
        if not jobs.claim_duty(step.text, step.ns):
            raise Error("the duty was not claimed")
    elif k == _CORDON_HOST:
        _ = jobs.cordon_host(step.host.value(), step.ns, step.asker.value())
    elif k == _UNCORDON_HOST:
        _ = jobs.uncordon_host(step.host.value(), Optional[CordonHolder]())
    elif k == _BEAT_NODE:
        var applied: Bool
        if step.flag:
            var counted = CountedBeat()
            applied = jobs.beat_node(
                step.host.value(), step.epoch, step.seq, counted
            ).is_applied()
        else:
            var keep = KeepState()
            applied = jobs.beat_node(
                step.host.value(), step.epoch, step.seq, keep
            ).is_applied()
        if step.want == 1 and not applied:
            raise Error("the beat was not applied")
    elif k == _FORGET_NODE:
        if not jobs.forget_node(step.host.value(), step.version.value()):
            raise Error("the node was not forgotten")
    elif k == _HELLO_NODE:
        var row = jobs.hello_node(step.host.value(), step.hello.value())
        if step.want >= 0 and row.record.epoch != UInt64(step.want):
            raise Error(
                "the epoch is "
                + String(row.record.epoch)
                + ", not "
                + String(step.want)
            )
    elif k == _HELLO_IN_POOL:
        _ = jobs.hello_node_in_pool(
            step.host.value(), step.hello.value(), step.cap, step.ns
        )
    elif k == _CLAIM_CALLBACKS:
        var claims = jobs.claim_callbacks(
            step.by.value(), step.at, step.limit
        )
        _step_wants(step, len(claims), "claims")
    elif k == _CLAIM_DISPATCH:
        var handed = jobs.claim_dispatch(
            step.host.value(), step.text, step.ns
        )
        out.has_dispatched = True
        out.dispatched = handed.copy()
        _step_wants(step, len(handed), "messages")
    elif k == _ACK_DISPATCH:
        var deleted = jobs.ack_dispatch(step.host.value(), step.acks)
        _step_wants(step, deleted, "deleted")
    elif k == _RETRY_TXN:
        _ = jobs.retry_txn(
            step.id.value(), step.attempt.value().copy(), step.at
        )
    elif k == _RAISE_AT_BOOT:
        var txn = jobs.raise_deadlines_at_boot(Txn(), step.at)
        _commit_on(inner, txn^, "the raise")
    else:
        var gone = jobs.delete_swept(step.ids)
        var same = len(gone) == len(step.ids)
        if same:
            for i in range(len(gone)):
                if gone[i] != step.ids[i]:
                    same = False
        if not same:
            raise Error("the sweep deleted " + String(len(gone)) + " jobs, not the " + String(len(step.ids)) + " named")


def _run_all[
    S: Store
](hook: Hook, inner: ArcPointer[S], mut out: HookOut) raises:
    """Runs the steps of `hook` in order; the first failure raises, naming its
    step."""
    if not hook.has_operations():
        for i in range(len(hook.steps)):
            ref step = hook.steps[i]
            try:
                _commit_step(inner, step)
            except e:
                raise Error(step.name() + ": " + String(e))
        return
    var jobs = JobStore[S, RandomIds].new(inner.copy(), RandomIds())
    for i in range(len(hook.steps)):
        ref step = hook.steps[i]
        try:
            _run_step(jobs, inner, step, out)
        except e:
            raise Error(step.name() + ": " + String(e))


def run_hook[
    S: Store
](hook: Hook, inner: ArcPointer[S], mut out: HookOut) raises StoreError:
    """Runs `hook` against the wrapped store `inner`: its commits go straight
    to it, past any interference, and its operations are those of a second
    `JobStore` opened over it. A step that fails, or whose answer is not the
    one the Rust closure asserted, raises `StoreError.failed` with
    `hook failed: <step>: <why>`; the steps after it do not run."""
    try:
        _run_all(hook, inner, out)
    except e:
        raise StoreError.failed(String("hook failed: ") + String(e))
