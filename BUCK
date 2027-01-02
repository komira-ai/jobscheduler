# Written once by `buildrules sync`; yours after that. The workspace's targets: :check, and one aggregate per step.
load("@buildrules//rules/blackbox:defs.bzl", "vm_booking_configured")
load("@buildrules//rules/docs:defs.bzl", "doc_examples", "docs_site")
load("//:buildrules.bzl", "cargo_workspace")
load("//crates/js-blackbox:driver.bzl", "bin_unit", "program")
load("//crates/js-docs:flags.bzl", "flags_reference")
load("//crates/js-docs:mcp.bzl", "js_mcp", "mcp_test", "mcp_test_unit")

cargo_workspace(path = ".")

# Read by other members (their extra_srcs); exported by reference, so each stays at its path.
export_file(
    name = "coverage-baseline",
    src = "coverage-baseline",
    mode = "reference",
    visibility = ["PUBLIC"],
)

# Read by js-docs's tests (crates/js-docs/BUCK, extra_srcs): the skill's example transcripts, each run against the fake, and the
# allow file of undocumented elements, held to the job service's descriptor set. Exported by reference, so each stays at its path.
export_file(
    name = "docs/api-undocumented.txt",
    src = "docs/api-undocumented.txt",
    mode = "reference",
    visibility = ["//crates/js-docs:"],
)

export_file(
    name = "skills/jobscheduler/examples",
    src = "skills/jobscheduler/examples",
    mode = "reference",
    visibility = ["//crates/js-docs:"],
)

# The black-box tests of a release: the published bytes (the .debs, the macOS package, the server
# image) started and driven from outside. release.yml's job `blackbox`, the gate before the farm,
# runs `buck2 test //:blackbox` on the build farm after `publish`, with the release's own js-agent
# package in place of the package each test pins (`-c blackbox.js_agent_url=...
# -c blackbox.js_agent_sha256=... -c blackbox.js_agent_size=...`), and only when every test
# passed is the farm told about the release (docs/release.md, step 8a). The gate's other tests
# are the release jobs `check-apt` and `beta-macos-first-install`, which `blackbox` needs.
#
# Each `blackbox_test` of the repository is in BLACKBOX_TESTS, or, when it books a VM of its own
# (`vm_image`), in BLACKBOX_VM_TESTS, or, while the released server fails it, in
# BLACKBOX_HELD_TESTS (below), one to a line in sorted order
# (crates/xtask/tests/release_workflow/blackbox.rs refuses a suite that misses one). The suite's
# list, BLACKBOX_BOOKED, is BLACKBOX_TESTS and, where the farm books VMs (`[buildrules_re]
# vm_properties` is set, buildrules' `vm_booking_configured()`), BLACKBOX_VM_TESTS: a VM test is
# incompatible on a farm that books none, and a suite that named it there would be too. The list
# is the suite's `tests`, which `buck2 test` follows to the tests it runs: a `test_suite` is not a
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

BLACKBOX_VM_TESTS = [
    # The agent's jobs-mode suite: a job's exit, failure and stop, and the mount-provider
    # contract (per-slot ids, a provider that restarts, the classes of its answers, the shapes of
    # its paths, a root that dies, a start refused then placed again).
    "//crates/js-blackbox:agent_jobs_mode",
    # The released buildrules' job-build as a build target's job of the released agent, behind its
    # allow-list, with the released tierstore as its store: an admitted, pinned download lands
    # there, a refused host and a wrong pin store nothing, and a stored download is not made again.
    "//crates/js-blackbox:job_downloads",
    # The host's contract: the host memory the agent reports leaves out what the kernel can take
    # back (its reclaimable slab and page cache).
    "//crates/js-blackbox:memory_reading",
    # The host's contract: jobs that together hold more than the host's memory go to zswap and the
    # swap file, none is killed, and a unit outside the package's slice is neither reclaimed nor
    # killed.
    "//crates/js-blackbox:slice_containment",
    # The released agent in jobs mode, from its packaged unit: jobs given through the job service
    # end as they ran with crun (their exit, output, failure and cancel), and a job's provider
    # tree is mounted before it starts.
    "//crates/js-blackbox:vm_jobs",
]

# The black-box tests held out of the suite until the released server passes them, one to a line
# in sorted order, each with the issue that brings it back into BLACKBOX_TESTS: `buck2 test
# //:blackbox_held` runs them by name, and no release waits for them.
BLACKBOX_HELD_TESTS = [
    # The released js-lease-server's placement on the farm's recorded evening burst: no host holds
    # more than its memory past half a minute, and the server starts nine in ten of the runs the
    # farm had started by the close. Held out: komira-ai/jobscheduler#1591 (the burst packs a host
    # past its memory).
    "//crates/js-server-blackbox:recorded",
]

BLACKBOX_BOOKED = BLACKBOX_TESTS + (BLACKBOX_VM_TESTS if vm_booking_configured() else [])

test_suite(
    name = "blackbox",
    test_deps = BLACKBOX_BOOKED,
    tests = BLACKBOX_BOOKED,
)

test_suite(
    name = "blackbox_held",
    test_deps = BLACKBOX_HELD_TESTS,
    tests = BLACKBOX_HELD_TESTS,
)

# The pages of the documentation, README.md and every page of docs/, which js_config's test_docs.mojo reads: every
# TOML block of a page holds only keys the server knows, and every pool file of a page loads.
filegroup(
    name = "docs_pages",
    srcs = glob([
        "README.md",
        "docs/**/*.md",
    ]),
    visibility = [
        "//src/js_agent_admin:",
        "//src/js_config:",
    ],
)

# The Mojo packages of src/ (docs/design/mojo-jobscheduler.md, section 2.3), which the farm lane builds beside
# `:ci` (.github/workflows/farm.yml). Building a package runs its tests and its README's examples first,
# and the package exists only when they all pass. With them, the release's archive of the Mojo `js`
# (`//src/js_cli:js_release`, written only once its checks passed) and the job service's client cases run by
# that program against the Rust server (`//src/js_cli:client_cases`). One line per target, sorted.
# The image of the Mojo `js-lease-server` (`//src/js_lease_server:js_lease_server_image`) exists only once its check passed.
filegroup(
    name = "mojo",
    srcs = [
        "//src/js_agent_admin:js_agent_admin",
        "//src/js_agent_core:js_agent_core",
        "//src/js_agent_engine:js_agent_engine",
        "//src/js_agent_host:js_agent_host",
        "//src/js_agent_service:js_agent_service",
        "//src/js_alert:js_alert",
        "//src/js_bootstrap:js_bootstrap",
        "//src/js_bundle:js_bundle",
        "//src/js_bundle_cli:js-bundle",
        "//src/js_bundle_cli:js_bundle_cli",
        "//src/js_callback:js_callback",
        "//src/js_caps:js_caps",
        "//src/js_cli:client_cases",
        "//src/js_cli:js",
        "//src/js_cli:js_cli",
        "//src/js_cli:js_release",
        "//src/js_client:js_client",
        "//src/js_config:js_config",
        "//src/js_elastic:js_elastic",
        "//src/js_elastic_conformance:js_elastic_conformance",
        "//src/js_elastic_fake:js_elastic_fake",
        "//src/js_gateway:js_gateway",
        "//src/js_host_step:js_host_step",
        "//src/js_hostbook:js_hostbook",
        "//src/js_job_conformance:js_job_conformance",
        "//src/js_job_service:js_job_service",
        "//src/js_job_surface:js_job_surface",
        "//src/js_jobs:js_jobs",
        "//src/js_jobs_suite:js_jobs_suite",
        "//src/js_lease_server:js-lease-server",
        "//src/js_lease_server:js_lease_server",
        "//src/js_lease_server:js_lease_server_image",
        "//src/js_logmint:js_logmint",
        "//src/js_mac_pool:js_mac_pool",
        "//src/js_mac_provision:js_mac_provision",
        "//src/js_mdm:js-mdm",
        "//src/js_mdm:js_mdm",
        "//src/js_mdm_core:js_mdm_core",
        "//src/js_network:js_network",
        "//src/js_oci:js_oci",
        "//src/js_placer:js_placer",
        "//src/js_platform:js_platform",
        "//src/js_proto:js_proto",
        "//src/js_provider_ec2:js_provider_ec2",
        "//src/js_provider_gce:js_provider_gce",
        "//src/js_provider_lambdalabs:js_provider_lambdalabs",
        "//src/js_registry:js_registry",
        "//src/js_scaler:js_scaler",
        "//src/js_scaler_shell:js_scaler_shell",
        "//src/js_sched:js_sched",
        "//src/js_server:js_server",
        "//src/js_server_metrics:js_server_metrics",
        "//src/js_server_passes:js_server_passes",
        "//src/js_server_update_hook:js_server_update_hook",
        "//src/js_server_usage:js_server_usage",
        "//src/js_server_wire:js-lease-server-clocked",
        "//src/js_server_wire:js_server_wire",
        "//src/js_server_wire:js_server_wire_clock",
        "//src/js_sizing:js_sizing",
        "//src/js_state:js_state",
        "//src/js_state_conformance:js_state_conformance",
        "//src/js_state_testdb:js_state_testdb",
        "//src/js_store:js_store",
        "//src/js_supervise:js_supervise",
        "//src/js_treestore:js_treestore",
        "//src/js_types:js_types",
        "//src/js_usage:js_usage",
        "//src/js_watch:js-watch",
        "//src/js_watch:js_watch",
        "//src/js_whole:js_whole",
        "//src/js_wire:js_wire",
    ],
)

# The documentation site (docs/docs.toml, which says what is a page and why): the checks of README.md and of every page of docs/, and
# the site built behind them, `:docs` (buildrules' rules/docs/README.md, "docs_site"). Every block of a page runs in its own action,
# `:docs_blocks_<page>`: an sh block in buildrules' busybox, with the client `js` of this commit as the one tool on its PATH; a
# TOML or JSON block is parsed whole. The farm lane builds `:docs` and `:docs_check_dist` (.github/workflows/farm.yml).
#
# The reference: `:docs_api` writes the API pages of the job service from the descriptor set js-proto is built with, each method
# page naming its call `js call jobscheduler.v1.JobService/<Method>`, every element with its comment from the proto or a line of
# docs/api-undocumented.txt (written by hand, a list that only shrinks); `:docs_cli` writes the command reference of `js` from the
# `--help` of each command its clap `Commands:` blocks list. The site serves them at /reference/api/ and /reference/cli/.
# The flag reference of the server (`:js_lease_server_flags`, below) is written by the same tool from the program's own `--help`; the
# site serves the reference of one program, so it is no page of it, but it is a file on the PATH of every block (docs.toml's
# `[[binding]]`), so every build of `:docs` writes it again and fails when the help cannot be rendered. The server is bound too
# (`js-lease-server`), and a block of docs/install.md holds the page to the server's own help.
#
# The skill (docs/docs.toml `[skill]`): its text, skills/jobscheduler/skill.md, is a page of the call like the others (its blocks
# run, its links resolve), and `:docs_skill` assembles it with the example transcripts it links and the command reference into the
# bundle the site serves under skills/.
#
# docs.toml's `[api.mcp]` makes `:docs_mcp`, the site's MCP server: `docs-mcp`, a copy of buildrules' protomcp, and
# `docs-mcp.catalog.json` beside it, the tools `protodoc catalog` makes from the descriptor set of `[api] protos` (`descriptors`; the
# protos themselves, `protos`, are read by `:docs_manifest`). `:js_mcp` is that program as `js-mcp`, with the catalog in the form of
# `js call` beside it (crates/js-docs/mcp.bzl says why), the tool `js-mcp` of docs/mcp.md's blocks; `:mcp_examples` runs the
# end-to-end test of it, a build action `:docs` waits for.
docs_site(
    name = "docs",
    manifest = "docs/docs.toml",
    tools = {
        "js": ":js_bin",
        "js-lease-server": ":js_lease_server_bin",
        "js-lease-server-flags.md": ":js_lease_server_flags",
        "js-mcp": ":js_mcp",
        "js-mcp.catalog.json": ":js_mcp_catalog",
    },
    interpreters = {"sh": "buildrules//rules/pins:busybox"},
    examples = [
        ":api_pages",
        ":diagrams",
        ":mcp_examples",
        ":skill_examples",
    ],
    example_roots = [
        "docs/design/diagrams",
        "docs/examples",
        "skills/jobscheduler/examples",
    ],
    pages = ["README.md", "skills/jobscheduler/skill.md"] + glob(["docs/**/*.md"]),
    protos = ["//crates/js-proto:proto"],
    descriptors = "//crates/js-proto:proto_descriptors",
    allow_undocumented = "docs/api-undocumented.txt",
    api_cli_style = "call",
    skill = True,
    cli = "js",
)

# The MCP server of the site as the program `js-mcp` (docs/mcp.md): `:docs_mcp`'s protomcp, and beside it the catalog it reads, in
# the call form of `js` (crates/js-docs/mcp.bzl). `buck2 build //:js_mcp --show-output` names the two files.
js_mcp(
    name = "js_mcp",
    server = ":docs_mcp",
    descriptors = "//crates/js-proto:proto_descriptors",
    docs = "docs/docs.toml",
    pages = ["docs/mcp-instructions.md"],
    exec_compatible_with = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"],
)

# The catalog of `:js_mcp` as a program of its own: the tool `js-mcp.catalog.json` of docs/mcp.md's blocks, which the block gives the
# server with `--catalog`. An action that runs `js-mcp` on the farm does not have the catalog beside the server's path, so each one that
# reads it names it by its own path, a declared input: the block, and `:mcp_examples` (`--catalog`).
program(
    name = "js_mcp_catalog",
    exe = ":js_mcp[catalog]",
)

# The end-to-end test of the MCP server (crates/js-docs/tests/bin/mcp.rs): it starts the server the way the `.mcp.json` example names
# it (`js-mcp serve --call js`, its address and token file a stand-in job service's of the test's own on the loopback), with `js-mcp`
# this server and `js` the client of this commit, and runs its cases and the protocol sessions; `--catalog` is the server's catalog,
# which the test puts beside it, the instructions page is what the catalog must carry, and `:docs_mcp`'s catalog what it must equal
# but for each tool's command line. A build action on the farm's
# linux x86_64 workers, which `:docs` waits for.
doc_examples(
    name = "mcp_examples",
    srcs = [
        "docs/examples/mcp.json",
        "docs/mcp-instructions.md",
    ],
    run = ":mcp_check",
    args = [
        "check",
        "--mcp-json",
        "docs/examples/mcp.json",
        "--instructions",
        "docs/mcp-instructions.md",
        "--catalog",
        "$(location :js_mcp[catalog])",
        "--docs-mcp-catalog",
        "$(location :docs_mcp[catalog])",
        "--program",
        "js-mcp=$(exe :js_mcp)",
        "--program",
        "js=$(exe :js_bin)",
    ],
    exec_compatible_with = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"],
)

# The program of that test, the binary `js-docs-mcp` of crates/js-docs.
mcp_test(
    name = "mcp_check",
    exe = mcp_test_unit(),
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

# The examples of the skill (skills/jobscheduler/examples), transcripts written by hand: each command runs with the `js` of this
# commit against a fake job service in memory (crates/js-docs, `js-docs-skill`), and its stdout, stderr and exit status must be the
# transcript's. The token file the commands are given is written under buck-out/ of the action's directory, never into the tree.
doc_examples(
    name = "skill_examples",
    srcs = glob(["skills/jobscheduler/examples/*.txt"]),
    run = ":skill_check",
    args = ["--scratch", "buck-out/js-docs-skill"] + glob(["skills/jobscheduler/examples/*.txt"]),
    exec_compatible_with = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"],
)

# The API pages held to the descriptor set they were written from (crates/js-docs, `js-docs-api`): every method of the job service
# has its page or a reason in `[api.excluded]`, and the allow file lists only elements that still have no comment, in byte order.
# Its marker is an input of the render, so there is no site whose reference leaves a method out.
doc_examples(
    name = "api_pages",
    srcs = [
        "docs/api-undocumented.txt",
        "docs/docs.toml",
    ],
    run = ":api_check",
    args = [
        "--descriptors",
        "$(location //crates/js-proto:proto_descriptors)",
        "--pages",
        "$(location :docs_api)",
        "--docs",
        "docs/docs.toml",
        "--allow",
        "docs/api-undocumented.txt",
    ],
    exec_compatible_with = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"],
)

# The programs the site binds and its checks run, each one binary with RunInfo (crates/js-blackbox/driver.bzl): the client `js`
# (crates/js-cli), and the checks of the diagrams, the API pages and the skill's examples (crates/js-docs).
program(
    name = "js_bin",
    exe = "//crates/js-cli" + bin_unit("js-cli", "js"),
)

# The flag reference of the server, a page written from the program's own `--help` (crates/js-docs/flags.bzl), which
# docs/install.md names: `buck2 build //:js_lease_server_flags --show-output`. The agent's is not built here: js-agent depends on
# js-contain, whose build script links its init statically, which the farm's toolchain cannot (no static C library).
program(
    name = "js_lease_server_bin",
    exe = "//crates/js-lease-server" + bin_unit("js-lease-server", "js-lease-server"),
)

flags_reference(
    name = "js_lease_server_flags",
    program = ":js_lease_server_bin",
    program_name = "js-lease-server",
)

program(
    name = "api_check",
    exe = "//crates/js-docs" + bin_unit("js-docs", "js-docs-api"),
)

program(
    name = "skill_check",
    exe = "//crates/js-docs" + bin_unit("js-docs", "js-docs-skill"),
)

program(
    name = "svg_check",
    exe = "//crates/js-docs" + bin_unit("js-docs", "js-docs-svg"),
)
