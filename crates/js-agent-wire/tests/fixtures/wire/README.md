# Shared wire fixtures

One file for each message form of the agent wire, in both directions: `agent/` holds what an
agent sends to the server (hello, heartbeat, dispatch poll) and `server/` what the server
answers (hello reply as a welcome and as a refusal, heartbeat reply with its commands and
acknowledgements, dispatch reply, and the run start `JobSpec`).

Each file is exactly `serde_json::to_string(&value)` of the current Rust type of
`crates/js-agent-wire` (compact, members in the order of the struct, the forms serde's
attributes give) followed by one newline. A `*_minimal.json` file holds only the members the
type always writes; the other files set every optional member that can hold together with the
others. Members that exclude each other are split over files: a heartbeat names
`exclusive_ready` (in `heartbeat.json`) or `exclusive_refused` (in
`heartbeat_exclusive_refused.json`), never both; a `JobSpec` has an image run
(`job_spec.json`, `job_spec_run.json`) or a native one (`job_spec_native.json`). The values
are documentation values (`mac-01`, `example.com`, ids such as `job-1`); no file holds a real
host, address, credential or date.

Two tests read these files and agree on them:

- Rust: `shared_fixtures_decode_check_and_encode_to_their_own_bytes` in
  `crates/js-agent-wire/tests/golden.rs` decodes each file into its type, runs the type's
  check, and asserts that encoding the value gives the file's text again, byte for byte.
  `the_shared_fixture_directories_hold_the_listed_files` lists the two directories and asserts
  that the names found are the names in the test's `FIXTURES` list.
- Mojo: `tests/test_fixtures.mojo` of `src/js_wire` (the files reach its tests through the
  `tests/fixtures/wire` export of `//crates/js-agent-wire`) decodes, checks and re-encodes the
  same files to the same bytes.

A fixture is added to both test lists at once: write the file from the Rust type's output,
list it in `FIXTURES` and in the Rust test, and list it in the Mojo test.
