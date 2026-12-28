# =============================================================================
# state_root.mojo: the files the agent keeps across a restart under
# `--state-root`: the taint marker, the records of owed post-job checks, the
# results the server has not acknowledged, and the retired fences.
#
# The port of `StateRoot` (crates/js-agent/src/lifecycle/taint.rs), of the
# held-result records of lifecycle/machine/held.rs and of the retired list of
# the same file. The names and the bodies are the Rust agent's, so a state root
# one release wrote, the other reads:
#
#   taint.json        the marker: `{"reason":..,"run_id":..,"check":..}`
#   owed-<run id>     a record of owed checks: the run id's bytes exactly
#   held/<job>.json   `{"keyed":"job","result":<RunResult>,"input_failure":..,
#                     "host_memory":true}`
#   retired.json      `{"retired":[{"job_id":..,"allocation_id":..},..]}`
#
# Every write is whole and atomic (komira's `write_file_atomic`: a temporary
# file, synced, renamed over the name, the directory synced). A crash leaves
# the old file or the new one.
#
# Differences from Rust: the temporary files are those of `write_file_atomic`
# (`.<name>.<hex>.tmp`), which a read skips and removes as Rust removes its
# `*.tmp`; the pin file and the cleared markers of the self-clearing taint, and
# the appended `retired.log`, are not written (the self-clearing taint is not
# ported in this step, and the list is written whole each time it changes,
# which `retired.log` only made cheaper). The directory's own checks (a
# private directory owned by the agent's user) come with the trusted files of
# step J16.
# =============================================================================

from std.os import listdir, mkdir, remove
from std.os.path import exists, isdir

from fs.atomic_write import write_file_atomic

from js_wire import RunResult, Taint
from js_wire.codec import (
    begin_array,
    begin_object,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    opt_bool,
    opt_string,
    parse_document,
    put_bool,
    put_opt_string,
    put_string,
    req_items,
    req_string,
    req_value,
    text_of,
)

from .codes import REASON_MARKER_UNREADABLE, sort_strings
from .retired import Fence


comptime MARKER: StaticString = "taint.json"
"""The taint marker's name."""
comptime OWED_PREFIX: StaticString = "owed-"
"""The prefix of a record of owed checks."""
comptime HELD_DIR: StaticString = "held"
"""The directory of the held results."""
comptime RETIRED: StaticString = "retired.json"
"""The retired list's name."""
comptime MARKER_MAX: Int = 4096
"""The most bytes of a taint marker that are read."""
comptime RESULT_MAX: Int = 1 << 20
"""The most bytes of a held-result record that are read."""
comptime RETIRED_MAX: Int = 4 << 20
"""The most bytes of the retired list that are read."""
comptime OWED_MAX: Int = 1024
"""The most records of owed checks the agent reads."""


@fieldwise_init
struct StateError(Copyable, Movable, Writable):
    """Why a state-root file could not be written, read or removed."""

    # What failed, naming the file.
    var message: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


@fieldwise_init
struct HeldRecord(Copyable, Movable):
    """A result the server has not acknowledged, as the state root keeps it."""

    # The result, keyed by job (`run_id` is the job id, `lease_id` the
    # allocation id).
    var result: RunResult
    # The code of an input the host provides that failed while the job ran.
    var input_failure: Optional[String]
    # Whether the kernel's OOM killer ended the job for the host's memory.
    var host_memory: Bool

    def encode(self) -> String:
        """The record's JSON text."""
        var buf = List[UInt8]()
        var sep = begin_object(buf)
        put_string(buf, sep, "keyed", "job")
        member(buf, sep, "result")
        self.result.write_json(buf)
        put_opt_string(buf, sep, "input_failure", self.input_failure.copy())
        if self.host_memory:
            put_bool(buf, sep, "host_memory", True)
        end_object(buf)
        return text_of(buf)

    @staticmethod
    def decode(text: String) raises -> Self:
        """A record of the given text; raises when it does not read, or is not
        keyed by job."""
        var doc = parse_document(text)
        expect_object(doc, "held record")
        var keyed = req_string(doc, "keyed")
        if keyed != "job":
            raise Error("the record is keyed by " + keyed + ", not by job")
        var result = RunResult.from_json(req_value(doc, "result"))
        result.validate()
        var input_failure = opt_string(doc, "input_failure")
        var host_memory = False
        var flag = opt_bool(doc, "host_memory")
        if flag:
            host_memory = flag.value()
        return Self(result^, input_failure^, host_memory)


def _read(path: String, max_bytes: Int) raises -> String:
    """The text of the file at `path`; raises when it cannot be read or is
    longer than `max_bytes`."""
    with open(path, "r") as f:
        var text = f.read()
        if text.byte_length() > max_bytes:
            raise Error(path + " is longer than " + String(max_bytes) + " bytes")
        return text^


def _is_temp(name: String) -> Bool:
    """Whether `name` is a temporary file of an atomic write."""
    return name.startswith(".") or name.endswith(".tmp")


struct StateRoot(Copyable, Movable):
    """The agent's state root: one directory it alone writes."""

    # The directory.
    var path: String

    def __init__(out self, var path: String):
        """The state root at `path`, unchecked (see `open`)."""
        self.path = path^

    @staticmethod
    def open(var path: String) raises StateError -> Self:
        """The state root at `path`, which must be a directory."""
        if not isdir(path):
            raise StateError("--state-root " + path + " is not a directory")
        return Self(path^)

    def _of(self, name: String) -> String:
        """The path of `name` in the root."""
        return self.path + "/" + name

    def _write(self, name: String, text: String) raises StateError:
        """Writes `text` whole to `name` in the root."""
        try:
            write_file_atomic(self._of(name), text.as_bytes())
        except e:
            raise StateError(name + ": " + String(e))

    # ---- the taint marker ---------------------------------------------------

    def read_taint(self) -> Optional[Taint]:
        """The taint the marker holds: none when there is no marker, and a
        `marker-unreadable` taint when it is there and cannot be read, does not
        parse or is not a valid taint. A file that is there is never taken for
        an absent one."""
        var path = self._of(String(MARKER))
        if not exists(path):
            return None
        try:
            var taint = Taint.from_json(parse_document(_read(path, MARKER_MAX)))
            taint.validate()
            return taint^
        except:
            return Taint(String(REASON_MARKER_UNREADABLE), None, None)

    def write_taint(self, taint: Taint) raises StateError:
        """Writes the marker."""
        var buf = List[UInt8]()
        taint.write_json(buf)
        self._write(String(MARKER), text_of(buf))

    # ---- the records of owed checks -----------------------------------------

    def owe(self, run_id: String) raises StateError:
        """Records that the post-job checks of `run_id` are owed: written
        before the first step of its cleanup, removed once they passed."""
        self._write(String(OWED_PREFIX) + run_id, run_id)

    def settle(self, run_id: String) raises StateError:
        """Removes the record of `run_id`; one that is not there is settled."""
        var path = self._of(String(OWED_PREFIX) + run_id)
        if not exists(path):
            return
        try:
            remove(path)
        except e:
            raise StateError(String(OWED_PREFIX) + run_id + ": " + String(e))

    def owed(self) raises StateError -> List[String]:
        """The runs with a record of owed checks, sorted; raises when the
        root cannot be listed or holds more than `OWED_MAX` records."""
        var names: List[String]
        try:
            names = listdir(self.path)
        except e:
            raise StateError("the state root cannot be listed: " + String(e))
        var runs = List[String]()
        for name in names:
            if name.startswith(OWED_PREFIX) and not _is_temp(name):
                runs.append(String(name[byte = OWED_PREFIX.byte_length() :]))
        if len(runs) > OWED_MAX:
            raise StateError("more than " + String(OWED_MAX) + " records of owed checks")
        sort_strings(runs)
        return runs^

    def owed_complete(self, run_id: String) -> Bool:
        """Whether the record of `run_id` names its run whole."""
        try:
            return _read(self._of(String(OWED_PREFIX) + run_id), MARKER_MAX) == run_id
        except:
            return False

    # ---- the held results ---------------------------------------------------

    def _held_dir(self) -> String:
        return self._of(String(HELD_DIR))

    def write_held(self, record: HeldRecord) raises StateError:
        """Writes the record of a result the server has not acknowledged."""
        var dir = self._held_dir()
        if not isdir(dir):
            try:
                mkdir(dir, 0o700)
            except e:
                raise StateError(String(HELD_DIR) + ": " + String(e))
        self._write(String(HELD_DIR) + "/" + record.result.run_id + ".json", record.encode())

    def remove_held(self, job_id: String) raises StateError:
        """Removes the record of `job_id`; one that is not there is removed."""
        var path = self._held_dir() + "/" + job_id + ".json"
        if not exists(path):
            return
        try:
            remove(path)
        except e:
            raise StateError(String(HELD_DIR) + "/" + job_id + ".json: " + String(e))

    def read_held(self, mut unreadable: List[String]) -> List[HeldRecord]:
        """The held results, by job id. A record that cannot be read is
        removed and its name and why are added to `unreadable`; a temporary
        file is removed silently."""
        var records = List[HeldRecord]()
        var dir = self._held_dir()
        if not isdir(dir):
            return records^
        var names: List[String]
        try:
            names = listdir(dir)
        except e:
            unreadable.append(String(HELD_DIR) + ": " + String(e))
            return records^
        sort_strings(names)
        for name in names:
            var path = dir + "/" + name
            if _is_temp(name):
                try:
                    remove(path)
                except:
                    pass
                continue
            try:
                if not name.endswith(".json"):
                    raise Error("its name does not end in .json")
                var record = HeldRecord.decode(_read(path, RESULT_MAX))
                if record.result.run_id + ".json" != name:
                    raise Error("it holds the result of " + record.result.run_id)
                records.append(record^)
            except e:
                unreadable.append(String(HELD_DIR) + "/" + name + ": " + String(e))
                try:
                    remove(path)
                except:
                    pass
        return records^

    # ---- the retired list ---------------------------------------------------

    def write_retired(self, fences: List[Fence]) raises StateError:
        """Writes the retired fences, oldest first."""
        var buf = List[UInt8]()
        var sep = begin_object(buf)
        member(buf, sep, "retired")
        var items = begin_array(buf)
        for fence in fences:
            item(buf, items)
            var one = begin_object(buf)
            put_string(buf, one, "job_id", fence.job_id)
            put_opt_string(buf, one, "allocation_id", fence.allocation_id.copy())
            end_object(buf)
        end_array(buf)
        end_object(buf)
        self._write(String(RETIRED), text_of(buf))

    def read_retired(self) raises StateError -> List[Fence]:
        """The retired fences, oldest first; none when there is no list."""
        var fences = List[Fence]()
        var path = self._of(String(RETIRED))
        if not exists(path):
            return fences^
        try:
            var doc = parse_document(_read(path, RETIRED_MAX))
            expect_object(doc, "retired list")
            for entry in req_items(doc, "retired"):
                expect_object(entry, "retired fence")
                fences.append(Fence(req_string(entry, "job_id"), opt_string(entry, "allocation_id")))
        except e:
            raise StateError(String(RETIRED) + ": " + String(e))
        return fences^
