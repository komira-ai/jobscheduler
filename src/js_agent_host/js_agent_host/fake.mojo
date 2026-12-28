# =============================================================================
# fake.mojo: files and programs in memory, for the tests of this package and the
# examples of its README.
#
# The port of the fakes of crates/js-agent/tests/agent/support.rs
# (`FakeFiles`, `FakeCommands`). A file or a program that is not listed is not
# there: a read says `<path>: No such file or directory`, the facts of a file
# say `No such file or directory (os error 2)`, and a program is
# `<program>: not found`. A path or a line given twice has its last answer.
# =============================================================================

from hostkeeper_hook.runner import (
    CommandRunner,
    RunFailed,
    Streams,
    reads_no_standard_error,
)

from .seams import FileFacts, FileReader, ReadFailed


struct FakeFiles(FileReader, Copyable, Movable):
    """The files of a fake machine: their text, and the facts of the files
    whose writer is checked."""

    var _paths: List[String]
    var _texts: List[String]
    var _fact_paths: List[String]
    var _facts: List[FileFacts]

    def __init__(out self):
        """A machine with no file."""
        self._paths = List[String]()
        self._texts = List[String]()
        self._fact_paths = List[String]()
        self._facts = List[FileFacts]()

    def with_file(var self, path: String, text: String) -> Self:
        """This machine with the file `path` holding `text`."""
        self._paths.append(path.copy())
        self._texts.append(text.copy())
        return self^

    def with_facts(var self, path: String, var facts: FileFacts) -> Self:
        """This machine with the facts `facts` for the file `path` (what
        `facts` answers)."""
        self._fact_paths.append(path.copy())
        self._facts.append(facts^)
        return self^

    def read(self, path: String) raises ReadFailed -> String:
        """The text of the file `path`, or `<path>: No such file or
        directory`."""
        var i = len(self._paths)
        while i > 0:
            i -= 1
            if self._paths[i] == path:
                return self._texts[i].copy()
        raise ReadFailed(path + ": No such file or directory")

    def facts(self, path: String) raises ReadFailed -> FileFacts:
        """The facts of the file `path`, or `No such file or directory (os
        error 2)`."""
        var i = len(self._fact_paths)
        while i > 0:
            i -= 1
            if self._fact_paths[i] == path:
                return self._facts[i].copy()
        raise ReadFailed("No such file or directory (os error 2)")


struct FakeCommands(CommandRunner, Movable):
    """The programs of a fake machine and what they print. The line of a call
    is `<program> <args joined by one space>`, so a call with no argument has
    a trailing space."""

    var ran: List[String]
    """The line of every call, in order."""
    var envs: List[List[String]]
    """The environment of every `run_in`, in order."""
    var _lines: List[String]
    var _answers: List[String]
    var _failed: List[Bool]

    def __init__(out self):
        """A machine with no program."""
        self.ran = List[String]()
        self.envs = List[List[String]]()
        self._lines = List[String]()
        self._answers = List[String]()
        self._failed = List[Bool]()

    def with_output(var self, line: String, stdout: String) -> Self:
        """This machine where the call `line` prints `stdout`."""
        self._lines.append(line.copy())
        self._answers.append(stdout.copy())
        self._failed.append(False)
        return self^

    def with_failure(var self, line: String, why: String) -> Self:
        """This machine where the call `line` fails with the text `why`."""
        self._lines.append(line.copy())
        self._answers.append(why.copy())
        self._failed.append(True)
        return self^

    def _answer(
        mut self, program: String, args: List[String]
    ) raises RunFailed -> String:
        """Records the call and answers it from the table."""
        var line = program + " "
        for k in range(len(args)):
            if k > 0:
                line += " "
            line += args[k]
        self.ran.append(line.copy())
        var i = len(self._lines)
        while i > 0:
            i -= 1
            if self._lines[i] == line:
                if self._failed[i]:
                    raise RunFailed(self._answers[i].copy())
                return self._answers[i].copy()
        raise RunFailed(program + ": not found")

    def run(
        mut self, program: String, args: List[String]
    ) raises RunFailed -> String:
        """The standard output listed for the call, or the failure listed for
        it, or `<program>: not found`."""
        return self._answer(program, args)

    def run_in(
        mut self, program: String, args: List[String], env: List[String]
    ) raises RunFailed -> String:
        """Records `env`, then answers as `run` does."""
        self.envs.append(env.copy())
        return self._answer(program, args)

    def run_streams(
        mut self,
        program: String,
        args: List[String],
        env: List[String],
        keep: Int,
        limit_ms: Int,
    ) raises RunFailed -> Streams:
        """A fake reads no standard error: it raises
        `reads_no_standard_error(program)`."""
        raise reads_no_standard_error(program)
