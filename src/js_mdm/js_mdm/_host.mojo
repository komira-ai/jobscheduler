# =============================================================================
# _host.mojo: the host and the planner as a verb uses them: every call that raises a `HostError` or an `ExecError`
# raises an `MdmError` here, as Rust's `?` converts the error of each.
# =============================================================================

from js_host_step import (
    Account,
    Cmd,
    Host,
    HostError,
    Ids,
    Meta,
    Mode,
    Plan,
    Planner,
    RunOutput,
    execute,
)

from .env import Output
from .error import MdmError


def stat_of[H: Host & Deinitable](host: H, path: String) raises MdmError -> Optional[Meta]:
    """What `host` knows of `path` (a link is not followed), or none when it is not there."""
    try:
        return host.stat(path)
    except e:
        raise MdmError.io(e)


def read_of[H: Host & Deinitable](host: H, path: String) raises MdmError -> Optional[List[UInt8]]:
    """The bytes of the file at `path`, or none when it is not there."""
    try:
        return host.read(path)
    except e:
        raise MdmError.io(e)


def canonical_of[H: Host & Deinitable](host: H, path: String) raises MdmError -> String:
    """`path` with every link resolved."""
    try:
        return host.canonical(path)
    except e:
        raise MdmError.io(e)


def write_of[H: Host & Deinitable](mut host: H, path: String, mode: Int, owner: Ids, bytes: List[UInt8]) raises MdmError:
    """Writes the file at `path` whole."""
    try:
        host.write(path, mode, owner, bytes)
    except e:
        raise MdmError.io(e)


def mkdir_of[H: Host & Deinitable](mut host: H, path: String, mode: Int, owner: Ids) raises MdmError:
    """Makes the directory at `path`, or fixes its mode and owner."""
    try:
        host.mkdir(path, mode, owner)
    except e:
        raise MdmError.io(e)


def run_of[H: Host & Deinitable](mut host: H, cmd: Cmd) raises MdmError -> RunOutput:
    """Runs `cmd`; raises when it could not be started."""
    try:
        return host.run(cmd)
    except e:
        raise MdmError.io(e)


def checked[H: Host & Deinitable](mut host: H, cmd: Cmd) raises MdmError -> String:
    """Runs `cmd` and returns its standard output, or why it failed."""
    var out = run_of(host, cmd)
    if out.code != 0:
        raise MdmError.command(cmd.line(), out.code)
    return out.stdout


def say[O: Output](mut out: O, text: String) raises MdmError:
    """Writes `text` and a line end to `out`."""
    try:
        out.put(text + "\n")
    except e:
        raise MdmError.io(e)


def plan_user[H: Host & Deinitable](mut p: Planner, mut host: H, name: String, home: String) raises MdmError -> Bool:
    """Plans the user `name`."""
    try:
        return p.user(host, name, home)
    except e:
        raise MdmError.io(e)


def plan_dir[H: Host & Deinitable](mut p: Planner, mut host: H, path: String, mode: Int, owner: Account) raises MdmError -> Bool:
    """Plans the directory `path`."""
    try:
        return p.dir(host, path, mode, owner)
    except e:
        raise MdmError.io(e)


def plan_file[
    H: Host & Deinitable
](mut p: Planner, mut host: H, path: String, mode: Int, owner: Account, bytes: List[UInt8]) raises MdmError -> Bool:
    """Plans the file `path`; whether a step was added."""
    try:
        return p.file(host, path, mode, owner, bytes)
    except e:
        raise MdmError.io(e)


def plan_absent[H: Host & Deinitable](mut p: Planner, mut host: H, path: String) raises MdmError -> Bool:
    """Plans the removal of the file `path`."""
    try:
        return p.absent(host, path)
    except e:
        raise MdmError.io(e)


def plan_service[H: Host & Deinitable](mut p: Planner, mut host: H, unit: String, again: Bool) raises MdmError -> Bool:
    """Plans `unit` enabled and started (or restarted when `again`)."""
    try:
        return p.service(host, unit, again)
    except e:
        raise MdmError.io(e)


def execute_plan[H: Host & Deinitable, O: Output](plan: Plan, mode: Mode, mut host: H, mut out: O) raises MdmError:
    """Prints `plan`, and with `Mode.APPLY` carries it out."""
    try:
        execute(plan, mode, host, out)
    except e:
        raise MdmError.exec(e)
