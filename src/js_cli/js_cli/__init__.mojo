"""`js_cli`: the Mojo port of the `js` command line (docs/design/mojo-jobscheduler.md, step J4), the
program that makes the calls of the job service. See README.md.

Modules:
  - program.mojo  : `run_with`, the program over its arguments, two output streams and `Services`;
                    `main_program`, the same over the real ones.
  - tree.mojo     : `parse_command_line`, the arguments read into a `CommandLine`, or the `CliError` clap would raise.
  - help.mojo     : `help_text`, clap's `--help` text of a command, byte for byte the Rust program's.
  - request.mojo  : durations, the value of each kind of flag, merging, the retry key, `--request`.
  - text.mojo     : `answer_text` and `answer_json`, an answer as text lines or proto3 JSON.
  - dispatch.mojo : the calls of the job service by name: `request_bytes` and `answer`.
  - failure.mojo  : the exit statuses and `Failure`; lines.mojo: the lines `js` prints of its own.
  - services.mojo : `Services`, `Output` and the real and in-memory implementations.
  - build.mojo, commands.mojo, call.mojo, wait.mojo, follow.mojo, run.mojo: the commands.

The public API takes and returns owned values; no pointers.
"""

from .build import Built, Connection, build_request, connection_of, last_value, request_text, values_of
from .call import called, run_call
from .commands import SERVICE_PATH, connect_to, find_command, find_rpc, mismatch, run_command
from .convert import failure_of, follow_failure
from .dispatch import answer, request_bytes, serves
from .failure import (
    EXIT_CONTRACT,
    EXIT_JOB_CANCELLED,
    EXIT_JOB_FAILED,
    EXIT_JOB_LOST,
    EXIT_JOB_NOT_STARTED,
    EXIT_JOB_TIMED_OUT,
    EXIT_OK,
    EXIT_REFUSED,
    EXIT_SERVER,
    EXIT_UNCONFIRMED,
    EXIT_UNDETERMINED,
    EXIT_USAGE,
    SIGNAL_HANGUP,
    SIGNAL_INTERRUPT,
    SIGNAL_TERMINATE,
    Failure,
    failure_line,
    signal_name,
)
from .follow import PutSink, log_stream, run_follow
from .help import help_text, help_text_of
from .lines import cancelling, drawn, ended, gap
from .program import execute, main_program, program_args, run_with
from .request import (
    FileSource,
    RandomSource,
    RetryKey,
    SystemRandom,
    draw_id,
    flag_value,
    given_value,
    is_number,
    merge,
    not_a_message,
    parse_duration,
    parse_json_text,
    placed,
    read_json_file,
    read_request,
    request_source,
    resolve_retry_key,
    text_at,
    unanswered,
    value_refusal,
)
from .run import run_job
from .scripted import RecordingPause, Reply, ScriptedClient, ScriptedServices, ScriptedSignals
from .services import (
    FdOutput,
    FlagSignals,
    MemoryOutput,
    Output,
    Pause,
    Services,
    SignalSource,
    SleepWaiter,
    SystemServices,
    put,
    read_file_text,
    text_bytes,
)
from .text import TextEncoder, answer_json, answer_text, clean_text, lossy_text, lossy_utf8, short_name
from .tree import CommandLine, Given, parse_command_line, parse_command_line_of
from .version import VERSION
from .wait import NeverCancel, run_wait
