# =============================================================================
# taints.mojo: the taint of a host job on the host's binding: written after the
# pass that placed the job (`keep_taints`) and put back at start from the job
# store's taint rows (`restore_job_taints`, `restore_at_start`); the operator's
# clear of a host's taint (`clear_taint`); and the log lines of a taint put back
# or taken in.
#
# The port of crates/js-lease-server/src/agents_taints.rs (`keep_taints`,
# `clear_taint`, `put_back`, `take_in`, `restore_job_taints`, the log lines of a
# cleared taint) and of `Agents::save_bindings` of agents.rs.
#
# The placement commit writes `taint/<host>` in the job store, and the host's
# binding lives in another store (the state store, or the `.agents` file), so
# the two cannot be one transaction. The job store's row holds the taint until
# the binding does: once the binding with the taint is written, the row is
# deleted (`JobStore.drop_taints`), so the binding is the taint's one record
# from then on. A crash between the two writes, or a write that fails, leaves
# the row, and the next start puts it on the binding.
#
# Differences from the Rust code:
# - The functions take the parts they use (the keeper of the bindings, the
#   registry, the job tables and the log) where Rust's `Agents` holds them, and
#   no call is async: there is no gate (`host_writes`) to take.
# - `resync_taint`, `log_stored` and `log_agent_holds_none` belong to the
#   heartbeat's keeping of a taint an agent reports (`Agents::keep_taint`),
#   which `beat.heartbeat` does not do: nothing here calls them.
# - `clear_taint` does not read a host's `taint/` row into the registry first
#   (`take_from_rows`), and answers a host the registry does not hold as a
#   `BindingError`.
# - `restore_at_start` is the part of Rust's assembly that reads the bindings
#   (file or store), restores the job taints, and puts each tainted or cordoned
#   binding back on the registry.
# =============================================================================

from clock import Clock
from js_jobs import HOST_JOB_TAINT, IdSource, JobId
from js_jobs._log import LogField, LogLevel, LogSink
from js_jobs.store.job_store import JobStore
from js_registry import Binding, Placer, Registry, SessionSource
from js_registry.ordered import OrderedMap
from js_state import Store
from js_types import HostId
from js_wire import Taint

from .binding_store import BindingStore, NoneServed
from .binding_value import BindingError


def _text(value: Optional[String]) -> String:
    """`value` as a log field: its text, or `none`."""
    if value:
        return String('"') + value.value() + '"'
    return String("none")


def _hosts_text(hosts: List[Tuple[HostId, JobId]]) -> String:
    """The hosts and jobs as a log field, `[(host, job), ...]`."""
    var out = String("[")
    for i in range(len(hosts)):
        if i > 0:
            out += ", "
        out += "(" + String(hosts[i][0].as_str()) + ", " + String(hosts[i][1].as_str()) + ")"
    out += "]"
    return out^


def take_in[
    P: Placer, Ss: SessionSource, C: Clock
](registry: Registry[P, Ss, C], host: HostId, binding: Binding, when: String, log: LogSink):
    """Takes what the store holds in `binding`, the row of `host` as read
    `when`, into the registry: `put_back` for a host the registry does not know,
    and for one it knows the taint of the binding when the registry holds none
    (the first taint a host has stands, so a taint the registry holds is not
    replaced). A write of the host's binding made from what the registry holds
    would otherwise put a binding without the taint over the row that holds it."""
    if not registry.own_host(host):
        put_back(registry, host, binding, when, log)
        return
    var taint = binding.taint()
    if taint and registry.taint_host(host.copy(), taint.take()):
        var fields = List[LogField]()
        fields.append(LogField(String("host"), String(host.as_str())))
        fields.append(LogField(String("when"), when.copy()))
        log.say_fields(LogLevel.Info, "a taint another server stored is taken into the registry", fields)


def put_back[
    P: Placer, Ss: SessionSource, C: Clock
](registry: Registry[P, Ss, C], host: HostId, binding: Binding, when: String, log: LogSink):
    """Puts `binding` of `host` back on the registry, `when` that is at `start`
    or at the `hello` of a host the registry did not know, and logs what it put
    back: the taint's reason, check and run id and the end of the cordon.
    Nothing is logged when the registry took nothing (a binding with neither a
    taint nor a cordon still to run)."""
    registry.restore_tainted(host.copy(), binding.copy())
    if not registry.own_host(host):
        return
    var taint = binding.taint()
    var reason = Optional[String]()
    var check = Optional[String]()
    var run = Optional[String]()
    if taint:
        reason = Optional[String](taint.value().reason.copy())
        check = taint.value().check.copy()
        run = taint.value().run_id.copy()
    var until = binding.cordon_until_ms()
    var fields = List[LogField]()
    fields.append(LogField(String("host"), String(host.as_str())))
    fields.append(LogField(String("when"), when.copy()))
    fields.append(LogField(String("reason"), _text(reason)))
    fields.append(LogField(String("check"), _text(check)))
    fields.append(LogField(String("run_id"), _text(run)))
    fields.append(LogField(String("cordon_until_ms"), String(until.value()) if until else String("none")))
    log.say_fields(LogLevel.Info, "a host's stored taint or cordon is put back", fields)


def save_bindings[
    S: Store, C: Clock & Copyable, P: Placer, Ss: SessionSource, C2: Clock
](mut keeper: BindingStore[S, C], registry: Registry[P, Ss, C2], log: LogSink) -> Bool:
    """Makes the file or the store hold the bindings the registry holds now
    (`BindingStore.save`). A binding another server wrote since this one read it
    is not overwritten: its taint is taken into the registry (`take_in`). Answers
    whether the bindings are written; a failure is logged and leaves them to the
    next call."""
    try:
        var lost = keeper.save(registry.bindings(), NoneServed())
        for item in lost:
            take_in(registry, item[0], item[1], "save", log)
        return True
    except e:
        var fields = List[LogField]()
        fields.append(LogField(String("error"), String(e)))
        log.say_fields(LogLevel.Error, "cannot save the host bindings", fields)
        return False


def keep_taints[
    S: Store,
    C: Clock & Copyable,
    P: Placer,
    Ss: SessionSource,
    C2: Clock,
    JS: Store,
    I: IdSource,
](
    mut keeper: BindingStore[S, C],
    registry: Registry[P, Ss, C2],
    jobs: JobStore[JS, I],
    hosts: List[Tuple[HostId, JobId]],
    log: LogSink,
):
    """Writes the bindings of `hosts`, the hosts a pass over the queued jobs
    tainted, each with the job whose placement tainted it, with the taint the
    registry now holds for them (`save_bindings`); then deletes the job store's
    taint rows of those of them that have a binding, each while it still names
    its job. Nothing for no hosts. A write that fails is logged and leaves the
    rows: the tick's save writes the bindings again, and the next start puts
    each row left on its binding and deletes it."""
    if len(hosts) == 0:
        return
    if not save_bindings(keeper, registry, log):
        var fields = List[LogField]()
        fields.append(LogField(String("hosts"), _hosts_text(hosts)))
        log.say_fields(
            LogLevel.Warn, "a host job's taint is not written to the binding; the next tick writes it", fields
        )
        return
    var bound = registry.bindings()
    var kept = List[Tuple[HostId, JobId]]()
    for item in hosts:
        if bound.contains(item[0]):
            kept.append((item[0].copy(), item[1].copy()))
    try:
        jobs.drop_taints(kept)
    except e:
        var fields = List[LogField]()
        fields.append(LogField(String("error"), String(e)))
        log.say_fields(LogLevel.Warn, "a host job's taint row is not deleted; the next start deletes it", fields)


def clear_taint[
    S: Store, C: Clock & Copyable, P: Placer, Ss: SessionSource, C2: Clock
](
    mut keeper: BindingStore[S, C], registry: Registry[P, Ss, C2], host: HostId, log: LogSink
) raises BindingError -> Optional[Taint]:
    """Clears the taint the registry holds for `host`, as the operator's
    `ClearHostTaint` asks, and returns the taint it cleared; none, with nothing
    written, for a host that has none (the bindings are saved all the same, which
    writes nothing when they are current, so a repeat after a failed save is the
    retry). The binding without the taint is committed first, conditional on the
    taint the registry holds (refused when the store holds another one), then the
    registry forgets the taint, then the bindings are saved.

    Raises a `BindingError` for a host the registry does not hold, and when the
    commit failed or was refused (nothing changed) or the save after it did."""
    var held = registry.own_host(host)
    if not held:
        raise BindingError("the registry does not hold the host")
    var taint = held.value().host.taint.copy()
    if not taint:
        _ = keeper.save(registry.bindings(), NoneServed())
        return Optional[Taint]()
    var bound = registry.bindings().get(host)
    if bound:
        var change = keeper.change(host, bound.value().copy().with_taint(Optional[Taint]()))
        var revision = keeper.commit_taint(change, taint)
        keeper.applied(change, revision)
    var cleared = registry.clear_taint(host)
    if cleared:
        var fields = List[LogField]()
        fields.append(LogField(String("host"), String(host.as_str())))
        fields.append(LogField(String("reason"), cleared.value().reason.copy()))
        fields.append(LogField(String("by"), String("operator")))
        log.say_fields(LogLevel.Info, "a host's taint is cleared", fields)
    _ = keeper.save(registry.bindings(), NoneServed())
    return cleared^


def restore_job_taints[
    S: Store, C: Clock & Copyable, JS: Store, I: IdSource
](
    jobs: JobStore[JS, I], mut keeper: BindingStore[S, C], mut bindings: OrderedMap[HostId, Binding], log: LogSink
) raises BindingError:
    """Puts each taint row of the job store on the binding of its host, when
    that binding holds no taint: reason `HOST_JOB_TAINT`, the row's job as the
    run id. A taint the binding holds already stands (the first taint of a host
    does). The bindings are then written (in one transaction with the store, to
    the file without it) and the rows of every host that has a binding deleted,
    so the bindings hold the taints from here on. A row whose host has no
    binding is logged, skipped and kept.

    Raises a `BindingError` when the taint rows could not be read or deleted, or
    the bindings could not be written: the start is refused, and `bindings` is
    left as it was when the bindings could not be written."""
    var merged = bindings.copy()
    var kept = List[Tuple[HostId, JobId]]()
    try:
        var taints = jobs.host_taints()
        for i in range(len(taints)):
            var host = taints.key_at(i)
            var job = taints.value_at(i).job.copy()
            var bound = merged.get(host)
            if not bound:
                var fields = List[LogField]()
                fields.append(LogField(String("host"), String(host.as_str())))
                fields.append(LogField(String("job"), String(job.as_str())))
                log.say_fields(
                    LogLevel.Warn, "a host job tainted a host with no binding; its taint is not restored", fields
                )
                continue
            if not bound.value().taint():
                var taint = Taint(String(HOST_JOB_TAINT), Optional[String](String(job.as_str())), None)
                var fields = List[LogField]()
                fields.append(LogField(String("host"), String(host.as_str())))
                fields.append(LogField(String("job"), String(job.as_str())))
                log.say_fields(LogLevel.Info, "a host job's taint is put back on the host's binding", fields)
                merged.insert(host.copy(), bound.take().with_taint(Optional[Taint](taint^)))
            kept.append((host^, job^))
    except e:
        raise BindingError(String(e))
    try:
        keeper.restore(merged)
    except e:
        raise BindingError("cannot write the host bindings: " + e.message)
    bindings = merged^
    try:
        jobs.drop_taints(kept)
    except e:
        raise BindingError(String(e))


def restore_at_start[
    S: Store,
    C: Clock & Copyable,
    P: Placer,
    Ss: SessionSource,
    C2: Clock,
    JS: Store,
    I: IdSource,
](
    mut keeper: BindingStore[S, C],
    registry: Registry[P, Ss, C2],
    jobs: JobStore[JS, I],
    var bindings: OrderedMap[HostId, Binding],
    log: LogSink,
) raises BindingError:
    """The start of a server over the bindings it keeps (`bindings`, which the
    file or the store held): the job store's taint rows are put on them
    (`restore_job_taints`), and each binding with a taint or a cordon still to
    run is put back on the registry (`put_back`)."""
    restore_job_taints(jobs, keeper, bindings, log)
    for i in range(len(bindings)):
        put_back(registry, bindings.key_at(i), bindings.value_at(i), "start", log)
