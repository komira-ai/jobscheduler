# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("@buildrules//rules/docs:defs.bzl", "doc_examples", "docs_site")
load("//:buildrules.bzl", "cargo_workspace")
load("//crates/js-blackbox:driver.bzl", "bin_unit", "program")

cargo_workspace(path = ".")

# Read by other members (their extra_srcs); exported by reference, so each stays at its path.
export_file(
    name = "coverage-baseline",
    src = "coverage-baseline",
    mode = "reference",
    visibility = ["PUBLIC"],
)

# The black-box tests of a release: the published bytes (the .debs, the macOS package, the server
# image) started and driven from outside. release.yml's job `blackbox`, the gate before the farm,
# runs `buck2 test //:blackbox` on the build farm after `publish`, with the release's own js-agent
# package in place of the package each test pins (`-c blackbox.js_agent_url=...
# -c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...`), and only when every test
# passed is the farm told about the release (docs/release.md, step 8a). The gate's other tests
# are the release jobs `check-apt` and `beta-macos-first-install`, which `blackbox` needs.
#
# Each `blackbox_test` of the repository is in BLACKBOX_TESTS, one to a line in sorted order
# (crates/xtask/tests/release_workflow/blackbox.rs refuses a suite that misses one). The list is
# the suite's `tests`, which `buck2 test` follows to the tests it runs: a `test_suite` is not a
# test itself, and `buck2 test` of it alone, with `test_deps` only, would run nothing. It is also
# its `test_deps`, so `buck2 build //:blackbox` builds each test's driver and package.
BLACKBOX_TESTS = [
    # The update hook's prepare of the js-agent .deb refuses an update whose agent would not
    # start on the host's flags (a mount root missing).
    "//blackbox/js-agent-prepare:test",
    # The install smoke: the package's tmpfiles.d walk, and the install page's server and agent.
    "//crates/js-blackbox:install_smoke",
    # The released agent with the farm's flags against this repository's job service: J1, the
    # service unreachable, restarted, answering errors, busy, and its name not found.
    "//crates/js-blackbox:released_blackbox",
    # The package's own update hook driven as hostkeeper runs it, with a stand-in of systemctl.
    "//crates/js-blackbox:update_hook",
    # The released js-lease-server's queue: order by class, backfill under load, and its store's
    # cost a heartbeat.
    "//crates/js-queue-blackbox:released_blackbox",
    # The released js-lease-server's placement: bookings follow the taught curves at every
    # placement of three bursts.
    "//crates/js-server-blackbox:placer",
    # The released js-lease-server's restart: the classes booked by curve, and a class's booking,
    # are the same at the first readiness after a SIGTERM and a start over the same store.
    "//crates/js-server-blackbox:restart",
]

test_suite(
    name = "blackbox",
    test_deps = BLACKBOX_TESTS,
    tests = BLACKBOX_TESTS,
)

# The Mojo packages of src/ (docs/design/mojo-jobscheduler.md, section 2.3), which the farm lane builds beside
# `:ci` (.github/workflows/farm.yml). Building a package runs its tests and its README's examples first,
# and the package exists only when they all pass. One line per package, sorted.
filegroup(
    name = "mojo",
    srcs = [
        "//src/js_job_surface:js_job_surface",
        "//src/js_proto:js_proto",
        "//src/js_types:js_types",
    ],
)

# The documentation site (docs/docs.toml, which says what is a page and why): the checks of README.md and of every page of docs/, and
# the site built behind them, `:docs` (buildrules' rules/docs/README.md, "docs_site"). Every block of a page runs in its own action,
# `:docs_blocks_<page>`: an sh block in buildrules' busybox, with the client `js` of this commit as the one tool on its PATH; a
# TOML or JSON block is parsed whole. The farm lane builds `:docs` and `:docs_check_dist` (.github/workflows/farm.yml).
docs_site(
    name = "docs",
    manifest = "docs/docs.toml",
    tools = {"js": ":js_bin"},
    interpreters = {"sh": "buildrules//rules/pins:busybox"},
    examples = [":diagrams"],
    example_roots = ["docs/design/diagrams"],
    pages = ["README.md"] + glob(["docs/**/*.md"]),
)

# The SVG diagrams a design page shows (docs/design/jobscheduler-design.md), the example files of the site: each is held to what a
# page may show (crates/js-docs, `js-docs-svg`), and the marker exists only when every one passed.
doc_examples(
    name = "diagrams",
    srcs = glob(["docs/design/diagrams/*.svg"]),
    run = ":svg_check",
    args = glob(["docs/design/diagrams/*.svg"]),
    exec_compatible_with = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"],
)

# The programs the site binds, each one binary with RunInfo (crates/js-blackbox/driver.bzl): the client `js` (crates/js-cli) and the
# check of the diagrams (crates/js-docs).
program(
    name = "js_bin",
    exe = "//crates/js-cli" + bin_unit("js-cli", "js"),
)

program(
    name = "svg_check",
    exe = "//crates/js-docs" + bin_unit("js-docs", "js-docs-svg"),
)
