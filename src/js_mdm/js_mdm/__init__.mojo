"""`js_mdm`: the `js-mdm` program, in Mojo (docs/design/mojo-jobscheduler.md, step J33).

The port of the Rust crate `js-mdm` (crates/js-mdm): the verbs `fetch`, `install`, `tls` and `verify` that apply
`js_mdm_core`'s rendered output to a Linux host through `js_host_step`. The library holds the whole program:
`cli_run_with` is the command line over an `Env` (the host, the network, a random source and the time) and two outputs,
`main_program` is that over the real parts, and `main.mojo` only forwards to it.
"""

from .archive import (
    ArchiveError,
    ArchiveErrorKind,
    MAX_MEMBER,
    MAX_TAR_STREAM,
    gunzip_limited,
    member,
    member_with_limit,
)
from .cli import cli_run, cli_run_with
from .env import Download, Env, FdOutput, Output, RandomSource, StringOutput, SystemRandom, put, text_bytes
from .error import MdmError, MdmErrorKind
from .fetch import Fetch, MAX_ARCHIVE, fetch_run
from .install import Install, SS_PATH, UNITS_DIR, install_run, install_run_uninstall, plan, plan_uninstall
from .net import Net, get_with, resolve_url
from .program import main_program, program_args
from .secret import Secret, secret_check_mode, secret_has_value, secret_holds_other_lines, secret_read
from .tls import lego_flags, tls_run
from .verify import (
    Check,
    Compared,
    ComparedKind,
    Comparison,
    VALID_FOR_DAYS,
    Verify,
    Want,
    checks,
    compare,
    secret_files,
    verify_run,
)
from .version import VERSION
