# =============================================================================
# program.mojo: the program `js-mdm`: its real host, network and random source, its arguments in, its two streams out, its
# exit status.
#
# The port of `main` of crates/js-mdm/src/lib.rs.
# =============================================================================

from std.sys import argv, exit

from async_rt.reactor.graceful_shutdown import ignore_sigpipe
from clock import now_unix_ms
from js_host_step import RealHost

from .cli import cli_run
from .env import Env, FdOutput, SystemRandom
from .net import Net


def program_args() -> List[String]:
    """The arguments of the running program, after its name."""
    var args = argv()
    var rest = List[String]()
    for i in range(1, len(args)):
        rest.append(String(args[i]))
    return rest^


def main_program():
    """Runs `js-mdm` over the real host, network and entropy, and exits with its status."""
    _ = ignore_sigpipe()
    var env = Env(RealHost(), Net(True), SystemRandom(), Int(now_unix_ms()) // 1000)
    var out = FdOutput(1)
    var err = FdOutput(2)
    exit(cli_run(program_args(), env, out, err))
