# =============================================================================
# js_server_wire_clock: the clock a test moves from outside the program, for
# the test build of `js-lease-server` (`:js-lease-server-clocked`).
# =============================================================================

from .file_clock import CLOCK_FLAG, FileClock, advance_file, clock_args
