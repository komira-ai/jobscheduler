# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("//:buildrules.bzl", "cargo_workspace")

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
