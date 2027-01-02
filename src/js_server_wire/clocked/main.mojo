# =============================================================================
# main.mojo: the test build of `js-lease-server`, whose clock a test moves.
#
# `js-lease-server-clocked --test-clock-file=<path> <the program's arguments>`
# runs the program as `main_program` does (the host's files, signals and
# update hook, standard output and error), with one change: time is read from
# a `FileClock` of `<path>`, so the job-service suite can move the service's
# clock (js_server_wire_clock). It is built only for the tests of this
# package and ships nowhere.
# =============================================================================

from std.sys import exit

from js_config.secret import HostFiles
from js_lease_server.program import SystemHook, program_args, run_with
from js_lease_server.signals import SystemSignals
from js_lease_server.version import VERSION
from js_server_update_hook.verb import FdOutput
from js_server_wire_clock import FileClock, clock_args


def main() raises:
    var split = clock_args(program_args())
    var signals = SystemSignals()
    var out = FdOutput(1)
    var err = FdOutput(2)
    exit(
        run_with(
            split[1],
            String(VERSION),
            HostFiles(),
            signals,
            SystemHook(),
            FileClock(split[0]),
            out,
            err,
        )
    )
