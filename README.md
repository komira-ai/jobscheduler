# jobscheduler
A generic job and compute scheduler: capacity providers that acquire and release hosts of a shape, placement, and sizing from request history.

The design is in `docs/design.md` (it arrives with the design pull request). The code is a Cargo workspace of crates under `crates/`, built with the toolchain pinned in `rust-toolchain.toml`. Build with `cargo build --workspace --locked` and test with `cargo test --workspace --locked` (add `--features js-sim-cell/slow-families` for the four longest simulation binaries, docs/simulation.md); CI also requires `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings` and per-crate line and branch coverage: `crates/js-coverage` compares each crate with its line in `coverage-baseline` (zero uncovered lines and branches to start), so a change must cover the code it adds. Once the ruleset of `docs/ci.md` is on (the held script `tools/held/merge-queue/merge_queue.sh` turns it on), `main` takes pull requests through GitHub's merge queue, which requires the one check `all-passed` of `ci.yml`.

The same workspace also builds with Buck2 through buildrules on a remote-execution build farm (`.github/workflows/farm.yml`, advisory; `docs/farm.md`). Cargo stays the build of record and ignores what buildrules adds. After a change to a `Cargo.toml` or `Cargo.lock`, run `buildrules sync` and commit what it writes (`buildrules.lock.bzl`, `buildrules.bzl`, `third_party/buildrules/`): the farm lane's `//:check` fails while those files no longer match the manifests.

Scheduler behaviour is also tested without hosts in a whole-cell simulation, the real lease server under a deterministic kernel with many fake agents (`cargo test -p js-sim-cell --features slow-families --test smoke`); how to run, write and read its scenarios is in `docs/simulation.md`.

The rules every change follows, with their ids, are in `AGENTS.md`.

## Layers

`layers.toml` puts every crate in a layer and `cargo test -p xtask --test layering` fails when a crate depends on a higher layer or on anything neither listed nor declared in the root `[workspace.dependencies]` (a `kbf-*` crate included), when a pure crate does not deny the clock-read, sleep, `HashMap`/`HashSet` and TCP/UDP-socket items in `clippy.toml` (or relaxes that lint, or reaches tokio, hyper and the like), or when a second `js-types` exists. How a crate is added to the workspace and how another repository depends on these crates by git revision are in `docs/layering.md`.

## Coverage

Every crate must keep zero uncovered lines and branches. The rule is a ratchet, stricter than a fixed percentage: `coverage-baseline` records, per crate, how many lines and branches no test runs, and CI fails when a crate misses more than its line says, or fewer (so the file never keeps slack). When coverage improves, run `cargo run -p js-coverage -- tighten` on the measured file the coverage job uploads (the failing job prints the exact command); `tighten` only lowers counts. For each crate that misses more than its line (or a new crate that misses anything), the job prints, under the table and in its summary, the `file:line` of every uncovered line and branch, up to 50 of each, and the files where llvm-cov counts a miss no line of the tracefile names. The job uploads the lcov tracefile it read as the `coverage` artifact (kept 7 days), written even when a test fails.

The file is also compared with the base branch's, so editing it to match new uncovered code does not help: a pull request fails when any crate's missed-line or missed-branch count is higher than on the base branch (`js-coverage against-base --base <file> --head coverage-baseline`), and a crate that is new enters at zero. Lowering a count or removing a crate passes.

This rule replaces the 99% line and branch rule kbf uses (rule R6 of `docs/design.md`): here `coverage-baseline` is the floors file, and every crate's floor is zero. A crate moved in from kbf reaches zero uncovered lines and branches before it moves; until then it stays in kbf under kbf's floors.

## Documentation

The pages of `docs/` and this README are checked by the build: `docs/docs.toml` lists the pages, and `//:docs` (the farm lane builds it, `docs/farm.md`) runs every block a page holds, checks every link, and only then writes the site, `jobscheduler.dev`, into `buck-out`. A block runs in an empty directory with no network and the client `js` of the same commit on its path, and what it prints must be what the page shows. This one shows `js` refusing a server it would reach over plain `http://` off the loopback, before it connects or reads the token file:

```sh exit=2
js --server http://jobs.example:7301 --token-file token pool list
```

```output
```

```output stderr
js: --server: "http://jobs.example:7301" is plain http to a host off the loopback: a bearer token never crosses a network in clear, use https://
```

A block that needs a host, a server, root or the network says so on its fence line (`ignore (reason)`), and the build shows it without running it.
