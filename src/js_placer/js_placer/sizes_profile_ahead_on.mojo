# =============================================================================
# sizes_profile_ahead_on.mojo: what the class of a job says of the job, read
# from a `JobSizes`: `ahead_of`, `kind_curve_of` and `flat_cpu_of`, and the
# private readers they share (`_curve_key`, `_load`, `_class_curve_of`).
#
# The port of the `impl JobSizes` block of
# `crates/js-sched-placer/src/sizes_profile_ahead.rs` (lines 112-293). The
# types and the free functions of that file are `sizes_profile_ahead.mojo`.
#
# A CPU curve is the first of the job's own class's, its target class's, its
# target kind class's and (under `KindCurves.On`) its kind's that has kept a CPU
# run, read at the job's age. A memory curve is its own class's alone when that
# has kept a run; for a class that has kept none it is the first of the target
# class's, the target kind class's and the kind's with a point at the job's age,
# followed past its end by the next that lasts longer (`followed_by`).
#
# Differences from Rust:
# - Methods of `JobSizes` are free functions taking `sizes` first; the tuple
#   `(age_ms, now)` is two arguments, and the tuple `(resource, now)` of the
#   private readers is two arguments.
# - Rust holds borrowed keys and curves (`&Key`, `&ClassCurve`); here each is a
#   copy, a curve read from the cache once per call that needs it.
# - `flat_cpu_of` has no underscore (Rust `fn` private to the module); only
#   `ahead_of` calls it.
# =============================================================================

from js_sizing import Bounds, ClassCurve, Day, JobCurve, Key, Summaries, TailSpans
from js_types.sched import FarmTime

from js_placer.sizes import JobSizes
from js_placer.sizes_base import day_of
from js_placer.sizes_kind import KindCurves
from js_placer.sizes_kind_on import kind_curves_of, teaches_kinds
from js_placer.sizes_mean import MeanKeys
from js_placer.sizes_mean_on import (
    at_least_bound,
    class_max_memory_of,
    mean_memory_under,
    measured_memory,
)
from js_placer.sizes_profile_ahead import (
    Ahead,
    CurveCache,
    Resource,
    followed_by,
    source_of,
)
from js_placer.curves import TermSource


@fieldwise_init
struct _Kept(Copyable, Movable):
    """A class of a job's chain and the curve it holds."""

    var key: Key
    var curve: ClassCurve


def _read_at(curve: ClassCurve, age_ms: UInt64, ended0: Bool) -> Optional[JobCurve]:
    """The curve of a job `age_ms` old: with a run that ended counting 0 when
    `ended0`, by the runs still running otherwise."""
    if ended0:
        return curve.at_ended0(age_ms)
    return curve.at(age_ms)


def ahead_of(
    sizes: JobSizes,
    keys: MeanKeys,
    resource: Resource,
    age_ms: UInt64,
    now: FarmTime,
    mut cache: CurveCache,
) -> Optional[Ahead]:
    """What the class of a job whose keys are `keys`, `age_ms` old at `now`,
    says of its `resource` (`Ahead`); none while no host's bounds are known.
    `cache` holds the curves read so far at `now`.

    A CPU curve is the first of its own class's, its target class's, its target
    kind class's and (under `KindCurves.On`) its kind's that has kept a CPU run,
    read at `age_ms`: a job that has outlived that one's runs has no curve, and
    is not read by the next. A memory curve is its own class's alone when that
    has kept a run (none past its end, and none once the job has outlived every
    run: its flat figure); for a class that has kept none it is the first of the
    target class's, the target kind class's and the kind's with a point at
    `age_ms`, followed past its end by the next that lasts longer
    (`followed_by`). A class of the memory chain with no curve but a memory
    figure its runs measured (`measured_memory`) ends the chain: no curve after
    it is read, and a job none of whose classes before it has one has no curve
    (its flat figure). Whatever a class's checks say, a class that has kept a run
    has its curve. A memory term whose largest figure is below the lower bound of
    the job's own class is that bound, flat (`at_least_bound`)."""
    if not sizes.bounds:
        return Optional[Ahead]()
    var bounds = sizes.bounds.value()
    var kind = Optional[Key]()
    if keys.fallback and kind_curves_of(sizes) == KindCurves.On:
        kind = keys.fallback.value().copy()
    var ended0 = cache.is_ended0()
    var curve = Optional[JobCurve]()
    var by = Optional[Key]()
    var has_run: Bool
    var flat: UInt64
    if resource == Resource.Cpu:
        var chain = List[Key]()
        if keys.target:
            chain.append(keys.target.value().copy())
        if keys.target_kind:
            chain.append(keys.target_kind.value().copy())
        if kind:
            chain.append(kind.value().copy())
        var held = _curve_key(sizes, keys, chain, resource, now, cache)
        has_run = Bool(held)
        if held:
            curve = _read_at(held.value().curve, age_ms, ended0)
            if curve:
                by = held.value().key.copy()
        flat = flat_cpu_of(sizes, keys, day_of(now), bounds)
    else:
        var chain = List[Key]()
        chain.append(keys.own.copy())
        if keys.target:
            chain.append(keys.target.value().copy())
        if keys.target_kind:
            chain.append(keys.target_kind.value().copy())
        if kind:
            chain.append(kind.value().copy())
        # A class whose runs measured a memory figure but whose profile keeps no
        # run of it (the profiles' bound dropped the class, or no run recorded a
        # whole series) ends the chain: no class after it is read, and a job
        # with no curve before it is charged the most that class's recent runs
        # measured, with no margin.
        var day = day_of(now)
        var ends = Optional[Int]()
        var kept = List[_Kept]()
        for i in range(len(chain)):
            _load(sizes, chain[i], resource, now, cache)
            var found = cache.get(chain[i], resource)
            if found:
                kept.append(_Kept(chain[i].copy(), found.value().copy()))
            elif Bool(measured_memory(sizes, keys, chain[i], day, bounds)):
                ends = Optional[Int](i)
                break
        if len(kept) > 0 and kept[0].key == keys.own:
            # A job whose own class has kept a run is read by that class alone:
            # its curve to its end, nothing past it, and, once it has outlived
            # every run, no curve (its flat figure). The curves of its target
            # and kind past that are the target's longest compiles, not this
            # action's.
            var own = _read_at(kept[0].curve, age_ms, ended0)
            if Bool(own) and not own.value().is_empty():
                curve = own^
                by = kept[0].key.copy()
        else:
            # A job of a class that has kept no run is read by the first of its
            # target class's, its target kind class's and its kind's with a point
            # at its age, and past that curve's end by the next one that lasts
            # longer.
            var whole = Optional[JobCurve]()
            for i in range(len(kept)):
                var read = _read_at(kept[i].curve, age_ms, ended0)
                if not read or read.value().is_empty():
                    continue
                if whole:
                    whole = followed_by(whole.value(), read.value(), age_ms)
                else:
                    whole = read^
                    by = kept[i].key.copy()
            curve = whole^
        has_run = len(kept) > 0
        flat = mean_memory_under(sizes, keys, day, bounds)
        if ends and len(kept) == 0:
            var most = class_max_memory_of(sizes, chain[ends.value()], day)
            if most:
                flat = most.value()
                if flat > bounds.host_memory:
                    flat = bounds.host_memory
    if resource == Resource.Memory:
        # The term is never below the lower bound of the job's own class: a term
        # whose largest figure is below it is the bound, flat, with no curve.
        var largest = flat
        if curve:
            largest = 0
            var points = curve.value().values()
            for i in range(len(points)):
                if points[i] > largest:
                    largest = points[i]
        var raised = at_least_bound(sizes, keys, day_of(now), bounds, largest)
        if raised:
            curve = Optional[JobCurve]()
            by = Optional[Key]()
            flat = raised.value()
    var source = TermSource.Flat
    if curve and by:
        source = source_of(keys, by.value())
    return Optional[Ahead](Ahead(curve^, has_run, flat, source))


def kind_curve_of(
    sizes: JobSizes, keys: MeanKeys, now: FarmTime, mut cache: CurveCache
) -> Optional[JobCurve]:
    """The curve of the kind of a job of `keys` when none of the job's class, its
    target class and its target kind class has a CPU curve and its kind has one,
    read at age 0, while
    kinds are taught (`KindCurves.Off` teaches none): the curve a job falls back
    to under `KindCurves.On` and the one a placement records beside the flat
    booking under `KindCurves.Shadow`. None while no host's bounds are known."""
    if not sizes.bounds:
        return Optional[JobCurve]()
    if not keys.fallback or not teaches_kinds(sizes):
        return Optional[JobCurve]()
    var kind = keys.fallback.value().copy()
    var chain = List[Key]()
    if keys.target:
        chain.append(keys.target.value().copy())
    if keys.target_kind:
        chain.append(keys.target_kind.value().copy())
    if Bool(_curve_key(sizes, keys, chain, Resource.Cpu, now, cache)):
        return Optional[JobCurve]()
    _load(sizes, kind, Resource.Cpu, now, cache)
    var found = cache.get(kind, Resource.Cpu)
    if not found:
        return Optional[JobCurve]()
    return found.value().at(0)


def flat_cpu_of(sizes: JobSizes, keys: MeanKeys, day: Day, bounds: Bounds) -> UInt64:
    """What a job whose keys are `keys` is charged flat for its CPU on `day`, in
    millicores: the median of the means of the recent runs
    (`Summary.curve_cpu_millis`) of the first of its class, its target class, its
    target kind class, its fallback class and its client's whole history that
    has a CPU sample; else
    the cold CPU set for its operating system, else the server's, held at the
    cores of the largest host. No step, no least booking and no share of a host
    is applied."""
    var chain = List[Key]()
    chain.append(keys.own.copy())
    if keys.target:
        chain.append(keys.target.value().copy())
    if keys.target_kind:
        chain.append(keys.target_kind.value().copy())
    if keys.fallback:
        chain.append(keys.fallback.value().copy())
    chain.append(keys.client.copy())
    var learned: Optional[UInt64]
    if sizes.held:
        learned = _learned_flat_cpu(sizes.held.value().interim, chain, day, bounds)
    else:
        learned = _learned_flat_cpu(sizes.summaries, chain, day, bounds)
    if learned:
        return learned.value()
    var cold = sizes.cold.cpu_millis
    var for_os = sizes.cold_cpu_on.of(keys.os)
    if for_os:
        cold = for_os.value()
    var cores = UInt64(bounds.node_cpu_millis)
    if cold < cores:
        return cold
    return cores


def _learned_flat_cpu(
    ref summaries: Summaries, chain: List[Key], day: Day, bounds: Bounds
) -> Optional[UInt64]:
    """The flat CPU, in millicores, the first of `chain` that has a CPU sample
    in `summaries` is charged on `day`; None when none has."""
    for key in chain:
        var learned = summaries.curve_cpu_millis(key, day, bounds)
        if learned:
            return Optional[UInt64](UInt64(learned.value()))
    return Optional[UInt64]()


def _curve_key(
    sizes: JobSizes,
    keys: MeanKeys,
    stand_ins: List[Key],
    resource: Resource,
    now: FarmTime,
    mut cache: CurveCache,
) -> Optional[_Kept]:
    """The class whose curve a job of `keys` is read by, with the curve: its own
    class's when that has a curve of `resource`, else the first of `stand_ins`
    (in order) that has one; every curve it looked at is in `cache`."""
    _load(sizes, keys.own, resource, now, cache)
    var own = cache.get(keys.own, resource)
    if own:
        return Optional[_Kept](_Kept(keys.own.copy(), own.value().copy()))
    for key in stand_ins:
        _load(sizes, key, resource, now, cache)
        var found = cache.get(key, resource)
        if found:
            return Optional[_Kept](_Kept(key.copy(), found.value().copy()))
    return Optional[_Kept]()


def _load(sizes: JobSizes, key: Key, resource: Resource, now: FarmTime, mut cache: CurveCache):
    """Reads into `cache` the curve of `resource` the class `key` holds at
    `now`, unless it is there."""
    if not cache.holds(key, resource):
        cache.put(key, resource, _class_curve_of(sizes, key, resource, now))


def _class_curve_of(sizes: JobSizes, key: Key, resource: Resource, now: FarmTime) -> Optional[ClassCurve]:
    """The curve of `resource` the class `key` holds at `now`; none while
    profiles are not kept or when it has kept no run of the resource."""
    if not sizes.profiles:
        return Optional[ClassCurve]()
    var found = sizes.profiles.value().classes.get(key)
    if not found:
        return Optional[ClassCurve]()
    ref class_ = found.value()
    var at = now.as_millis()
    if resource == Resource.Cpu:
        return ClassCurve.of(class_.cpu, class_.cpu_curves, TailSpans(), at)
    return ClassCurve.of(class_.memory, class_.memory_curves, class_.memory_spans, at)
