# =============================================================================
# log.mojo: the lines the program writes on standard error.
#
# The port of the program's logger (crates/js-lease-server/src/program.rs)
# with the shape of the Mojo server's lines: `<LEVEL> <message>`, one line each,
# and only those at or above the floor `--log-level` gives.
# =============================================================================

from js_config.numbers import LogLevel
from js_server_update_hook.verb import Output


def _rank(level: LogLevel) -> Int:
    if level == LogLevel.Error:
        return 0
    if level == LogLevel.Warn:
        return 1
    if level == LogLevel.Info:
        return 2
    if level == LogLevel.Debug:
        return 3
    return 4


def _label(level: LogLevel) -> String:
    if level == LogLevel.Error:
        return String("ERROR")
    if level == LogLevel.Warn:
        return String("WARN")
    if level == LogLevel.Info:
        return String("INFO")
    if level == LogLevel.Debug:
        return String("DEBUG")
    return String("TRACE")


def shown(floor: LogLevel, level: LogLevel) -> Bool:
    """Whether a line of `level` is written when the floor is `floor`."""
    return _rank(level) <= _rank(floor)


def log[E: Output](mut err: E, floor: LogLevel, level: LogLevel, text: String):
    """Writes `<LEVEL> <text>` and a line break to `err` when `level` is at or
    above `floor`."""
    if shown(floor, level):
        err.put(_label(level) + " " + text + "\n")
