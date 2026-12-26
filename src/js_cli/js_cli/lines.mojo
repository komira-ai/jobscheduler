# =============================================================================
# lines.mojo: the lines `js` prints of its own, as text or as one JSON object
# per line (keys sorted, compact). Ports the `drawn`, `ended`, `gap` and
# `cancelling` lines of `crates/js-cli/src/render.rs`.
# =============================================================================

from ._quote import json_string


def drawn(group: String, id: String, json: Bool) -> String:
    """The id `js` drew for a job command's retry key, printed on stderr
    before the request is sent: `js: {group} id {id}`, or `{"id":<id>}`."""
    if json:
        return '{"id":' + json_string(id) + "}\n"
    return "js: " + group + " id " + id + "\n"


def ended(id: String, name: String, json: Bool) -> String:
    """How job `id` ended, as `job wait` and `job run` print it: `job {id}
    {name}`, or `{"id":<id>,"outcome":<name>}`."""
    if json:
        return '{"id":' + json_string(id) + ',"outcome":' + json_string(name) + "}\n"
    return "job " + id + " " + name + "\n"


def gap(stream: String, offset: UInt64, length: UInt64, json: Bool) -> String:
    """Bytes of a job's stream that are not in the log store, for stderr: `js:
    {stream} bytes {offset} to {offset + length} are not in the log store`
    (the sum stops at 2^64 - 1), or `{"gap":{"length":..,"offset":..,"stream":..}}`."""
    if json:
        return (
            '{"gap":{"length":'
            + String(length)
            + ',"offset":'
            + String(offset)
            + ',"stream":'
            + json_string(stream)
            + "}}\n"
        )
    var end = UInt64.MAX if length > UInt64.MAX - offset else offset + length
    return (
        "js: "
        + stream
        + " bytes "
        + String(offset)
        + " to "
        + String(end)
        + " are not in the log store\n"
    )


def cancelling(job: String, signal: String, json: Bool) -> String:
    """The line `job run` prints on stderr at the first signal: `js: {signal}:
    cancelling job {job} and waiting for it to end; another signal stops the
    wait`, or `{"cancelling":<job>,"signal":<signal>}`."""
    if json:
        return '{"cancelling":' + json_string(job) + ',"signal":' + json_string(signal) + "}\n"
    return (
        "js: "
        + signal
        + ": cancelling job "
        + job
        + " and waiting for it to end; another signal stops the wait\n"
    )
