# Shared hello fixtures

One pair of files for each host the agent makes a hello of: `<name>.host.json` says what the
host is and which command line the agent is started with, `<name>.expect.txt` says what the
agent makes of them. The hosts are fakes: no file is read and no program is run on the machine
that tests them.

`<name>.host.json` is one JSON object:

- `platform`: `os` and `arch` of the host (`linux` and `x86_64`).
- `euid`: the user the agent runs as (0). The Rust test reads the real effective user id of
  its own process, so a fixture does not depend on this value.
- `agent_version`: the version text of the hello.
- `args`: the words of the command line after the program name.
- `files`: the text of each file the agent reads, by path. A file not listed does not exist
  (reading it fails with `<path>: No such file or directory`).
- `facts`: the files read with their owner and mode (`--host-id-from-facts`), by path, each
  with `regular`, `mode` (decimal), `uid` and `text`. A path not listed fails with
  `No such file or directory (os error 2)`.
- `commands`: the programs the agent runs, by line (the program, then its arguments, each
  after one space). The answer is `{"ok": "<standard output>"}` or `{"err": "<why>"}`. A
  program not listed fails with `<program>: not found`.

`<name>.expect.txt`: line 1 is the hello as `serde_json::to_string` writes it (compact,
members in the order of the struct), or `refused: <text>` when the agent refuses to start; then
one line `warning: <text>` for each warning, in order. The file ends with one newline.

Two tests read these files and agree on them:

- Rust: `tests/agent/hello_fixtures.rs` builds the fakes of each host, parses the command line,
  makes the hello with `js_agent::offer` and compares it with the expectation, and asserts that
  this directory holds exactly the listed files.
- Mojo: `tests/test_hello_fixtures.mojo` of `src/js_agent_host` (the files reach its tests
  through the `tests/fixtures/hello` export of `//crates/js-agent`) reads the same hosts, runs
  `read_agent_flags` and `offer` over fakes and compares with the same expectations.

A fixture is added to both tests at once: write the two files by hand from the Rust source
(the hello's members in order, each warning's text), list the name in the Rust test and in the
Mojo test.
