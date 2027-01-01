# =============================================================================
# metrics_curves.mojo: the families of the curve mode and of the memory shadow.
#
# The port of `curves`, `predictions`, `host_terms` and `memory_shadow` of
# crates/js-lease-server/src/metrics/render.rs. The curve families are written
# only when the placer reads curves (`shadow` or `on`), the memory shadow only
# while it runs (`shadow` and `on`).
#
# Differences from the Rust code:
# - The prediction rows are written one resource, offset and definition at a
#   time for each family, as the rows are not kept in a list between the three
#   families; the order is the same (host, resource, offset, definition).
# - A host's signed error is an `Int128` and its absolute error a `UInt128`;
#   they are written as decimal text by `String`.
# =============================================================================

from js_placer import CurveView, MemoryShadowView
from js_placer.curves import (
    HostErrors,
    HostMemoryShadow,
    RecordDefinition,
    RecordResource,
    record_offsets_ms,
    term_offsets_ms,
)
from js_server_metrics import counter, family, pair, sample

from .metrics_help import (
    JS_CURVE_CLASSES_HELP,
    JS_CURVE_CLASS_CHECKS_HELP,
    JS_HOST_CPU_BOOKED_PEAK_MILLICORES_HELP,
    JS_HOST_CPU_TERMS_MILLICORES_HELP,
    JS_HOST_MEMORY_MEASURED_BYTES_HELP,
    JS_HOST_MEMORY_NO_SWAP_HELP,
    JS_HOST_MEMORY_REMAINING_MAX_BYTES_HELP,
    JS_HOST_SUM_PREDICTIONS_TOTAL_HELP,
    JS_HOST_SUM_PREDICTION_ERROR_ABS_SUM_TOTAL_HELP,
    JS_HOST_SUM_PREDICTION_ERROR_SIGNED_SUM_HELP,
    JS_MEMORY_CURVE_CLASSES_HELP,
    JS_MEMORY_CURVE_CLASS_CHECKS_HELP,
    JS_MEMORY_REMAINING_MAX_PLACEMENTS_TOTAL_HELP,
    JS_MEMORY_REMAINING_MAX_SOONER_MILLISECONDS_TOTAL_HELP,
)


def _prediction_labels(host: String, resource: RecordResource, seconds: UInt64, definition: RecordDefinition) -> String:
    """The label text of one row of the prediction families."""
    return (
        pair("host", host)
        + ","
        + pair("resource", resource.label())
        + ","
        + pair("offset_seconds", String(seconds))
        + ","
        + pair("definition", definition.label())
    )


def _predictions(mut out: String, view: CurveView):
    """The families of what each host's predictions of its sums later
    met."""
    var offsets = record_offsets_ms()
    for f in range(3):
        var name = String("js_host_sum_prediction_error_signed_sum")
        var kind = String("gauge")
        var help = String(JS_HOST_SUM_PREDICTION_ERROR_SIGNED_SUM_HELP)
        if f == 1:
            name = "js_host_sum_prediction_error_abs_sum_total"
            kind = "counter"
            help = String(JS_HOST_SUM_PREDICTION_ERROR_ABS_SUM_TOTAL_HELP)
        elif f == 2:
            name = "js_host_sum_predictions_total"
            kind = "counter"
            help = String(JS_HOST_SUM_PREDICTIONS_TOTAL_HELP)
        family(out, name, kind, help)
        ref predictions = view.predictions
        for h in range(len(predictions)):
            var host = predictions.key_at(h).as_str()
            ref errors = predictions.value_ref(h)
            for resource in RecordResource.all():
                for offset in range(len(offsets)):
                    for definition in RecordDefinition.all():
                        var found = errors.of(resource, offset, definition)
                        var value = String(found.signed)
                        if f == 1:
                            value = String(found.absolute)
                        elif f == 2:
                            value = String(found.pairs)
                        var labels = _prediction_labels(host, resource, offsets[offset] // 1000, definition)
                        sample(out, name, labels, value)


def _host_terms(mut out: String, view: CurveView):
    """The family of what each curve host's running jobs' CPU terms add up to
    by the history each is read from."""
    var name = String("js_host_cpu_terms_millicores")
    family(out, name, "gauge", JS_HOST_CPU_TERMS_MILLICORES_HELP)
    var offsets = term_offsets_ms()
    ref terms = view.host_terms
    for h in range(len(terms)):
        var host = terms.key_at(h).as_str()
        ref totals = terms.value_ref(h)
        for s in range(len(totals)):
            var source = totals.key_at(s).label()
            var at = totals.value_at(s)
            for o in range(len(offsets)):
                var labels = (
                    pair("host", host)
                    + ","
                    + pair("source", source)
                    + ","
                    + pair("offset_seconds", String(offsets[o] // 1000))
                )
                sample(out, name, labels, String(at[o]))


def write_curves(mut out: String, view: CurveView):
    """Appends the families of the curve mode: the classes booking their curve
    and those booking flat, how many classes pass each of the checks, what each
    host's predictions of its sums later met, what its jobs' CPU terms add up
    to and the largest total of each curve host's CPU sum."""
    family(out, "js_curve_classes", "gauge", JS_CURVE_CLASSES_HELP)
    sample(out, "js_curve_classes", pair("state", "curve"), String(view.curve_classes))
    sample(out, "js_curve_classes", pair("state", "flat"), String(view.flat_classes))
    family(out, "js_curve_class_checks", "gauge", JS_CURVE_CLASS_CHECKS_HELP)
    ref checks = view.checks
    sample(out, "js_curve_class_checks", pair("check", "all"), String(checks.all))
    sample(out, "js_curve_class_checks", pair("check", "calibrated"), String(checks.calibrated))
    sample(out, "js_curve_class_checks", pair("check", "scored"), String(checks.scored))
    sample(out, "js_curve_class_checks", pair("check", "shaped"), String(checks.shaped))
    sample(out, "js_curve_class_checks", pair("check", "usable"), String(checks.usable))
    family(out, "js_memory_curve_classes", "gauge", JS_MEMORY_CURVE_CLASSES_HELP)
    sample(out, "js_memory_curve_classes", pair("state", "curve"), String(view.memory_curve_classes))
    sample(out, "js_memory_curve_classes", pair("state", "flat"), String(view.memory_flat_classes))
    family(out, "js_memory_curve_class_checks", "gauge", JS_MEMORY_CURVE_CLASS_CHECKS_HELP)
    ref memory = view.memory_checks
    sample(out, "js_memory_curve_class_checks", pair("check", "all"), String(memory.all))
    sample(out, "js_memory_curve_class_checks", pair("check", "exact_peak"), String(memory.exact_peak))
    sample(out, "js_memory_curve_class_checks", pair("check", "held_out"), String(memory.held_out))
    sample(out, "js_memory_curve_class_checks", pair("check", "scored"), String(memory.scored))
    sample(out, "js_memory_curve_class_checks", pair("check", "series_whole"), String(memory.series_whole))
    sample(out, "js_memory_curve_class_checks", pair("check", "shaped"), String(memory.shaped))
    sample(out, "js_memory_curve_class_checks", pair("check", "spread"), String(memory.spread))
    _predictions(out, view)
    _host_terms(out, view)
    family(out, "js_host_cpu_booked_peak_millicores", "gauge", JS_HOST_CPU_BOOKED_PEAK_MILLICORES_HELP)
    ref peaks = view.host_peaks
    for i in range(len(peaks)):
        sample(out, "js_host_cpu_booked_peak_millicores", pair("host", peaks.key_at(i).as_str()), String(peaks.value_at(i)))


def write_memory_shadow(mut out: String, view: MemoryShadowView):
    """Appends the families of the memory shadow: how each placement compared
    with what the memory sum would have placed, and each host's last reading
    and charge."""
    var name = String("js_memory_remaining_max_placements_total")
    family(out, name, "counter", JS_MEMORY_REMAINING_MAX_PLACEMENTS_TOTAL_HELP)
    sample(out, name, pair("verdict", "same"), String(view.remaining_same))
    sample(out, name, pair("verdict", "sooner"), String(view.remaining_sooner))
    sample(out, name, pair("verdict", "later"), String(view.remaining_later))
    counter(
        out,
        "js_memory_remaining_max_sooner_milliseconds_total",
        JS_MEMORY_REMAINING_MAX_SOONER_MILLISECONDS_TOTAL_HELP,
        view.remaining_sooner_ms,
    )
    ref hosts = view.hosts
    name = "js_host_memory_measured_bytes"
    family(out, name, "gauge", JS_HOST_MEMORY_MEASURED_BYTES_HELP)
    for i in range(len(hosts)):
        var measured = hosts.value_ref(i).measured_bytes
        if measured:
            sample(out, name, pair("host", hosts.key_at(i).as_str()), String(measured.value()))
    name = "js_host_memory_remaining_max_bytes"
    family(out, name, "gauge", JS_HOST_MEMORY_REMAINING_MAX_BYTES_HELP)
    for i in range(len(hosts)):
        var remaining = hosts.value_ref(i).remaining_bytes
        if remaining:
            sample(out, name, pair("host", hosts.key_at(i).as_str()), String(remaining.value()))
    name = "js_host_memory_no_swap"
    family(out, name, "gauge", JS_HOST_MEMORY_NO_SWAP_HELP)
    for i in range(len(hosts)):
        var refused = UInt64(1) if hosts.value_ref(i).no_swap else UInt64(0)
        sample(out, name, pair("host", hosts.key_at(i).as_str()), String(refused))
