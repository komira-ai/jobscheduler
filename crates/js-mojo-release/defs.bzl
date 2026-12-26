"""The release's checks of a Mojo program (src/lib.rs, tests/bin/client_cases.rs) as build actions.

`mojo_release` is the archive the release ships: komira's bundle tarball of the program, written to the
target's output by `js-mojo-release` only once its checks passed (every library an ELF file of it needs
beyond glibc's is in it, every run path stays inside it, and its program prints the release's version), so
a build that has the archive has a checked one. The release builds it on the build farm (farm.yml, input
`js_release_version`), and the farm lane of a pull request builds it with the workspace's version
(`//:mojo`).

`client_cases` runs the client cases of the job service against the real js-lease-server, started with the
install page's command line: the Rust `js` first, whose output is the reference, then the program of the
bundle. Its output is the report of both runs, which exists only when the program under test answered as
the reference did.

Both run programs of linux x86_64 (the bundle's program, the server), so their actions run on the farm's
linux x86_64 workers.
"""

_LINUX_X86_64 = ["buildrules//platforms:linux", "buildrules//platforms:x86_64"]

def _mojo_release_impl(ctx):
    tarball = ctx.attrs.tarball[DefaultInfo].default_outputs
    if len(tarball) != 1:
        fail("{}: {} has {} default outputs; it is the one archive".format(ctx.label.raw_target(), ctx.attrs.tarball.label.raw_target(), len(tarball)))
    out = ctx.actions.declare_output("{}-{}-linux-x86_64.tar.gz".format(ctx.attrs.program, ctx.attrs.version))

    # Where the checker unpacks the archive to run its program; it empties it again once the checks passed.
    scratch = ctx.actions.declare_output("scratch", dir = True)
    ctx.actions.run(
        cmd_args(
            ctx.attrs._check[RunInfo],
            "--tarball",
            tarball[0],
            "--program",
            ctx.attrs.program,
            "--version",
            ctx.attrs.version,
            "--scratch",
            scratch.as_output(),
            "--out",
            out.as_output(),
        ),
        category = "mojo_release_check",
    )
    return [DefaultInfo(default_output = out)]

_mojo_release = rule(
    impl = _mojo_release_impl,
    attrs = {
        # The program's name in the bundle: bin/<program>.
        "program": attrs.string(),
        # komira's `bundle_tarball` of the program's `mojo_bundle`.
        "tarball": attrs.dep(),
        # The version the archive is named by and its program must print: the bundle's.
        "version": attrs.string(),
        "_check": attrs.exec_dep(default = "//crates/js-mojo-release:checker", providers = [RunInfo]),
    },
)

def mojo_release(**kwargs):
    _mojo_release(exec_compatible_with = _LINUX_X86_64, **kwargs)

def _client_cases_impl(ctx):
    bundle = ctx.attrs.bundle[DefaultInfo].default_outputs
    if len(bundle) != 1:
        fail("{}: {} has {} default outputs; it is the one bundle directory".format(ctx.label.raw_target(), ctx.attrs.bundle.label.raw_target(), len(bundle)))
    report = ctx.actions.declare_output(ctx.label.name + ".txt")

    # The run directories of the two programs (certificates, tokens, the server's state and log); the driver
    # removes them once the report is written.
    scratch = ctx.actions.declare_output("scratch", dir = True)
    ctx.actions.run(
        cmd_args(
            ctx.attrs._driver[RunInfo],
            "--server-program",
            ctx.attrs._server[RunInfo],
            "--reference",
            ctx.attrs._reference[RunInfo],
            "--js",
            cmd_args(bundle[0], format = "{}/bin/" + ctx.attrs.program),
            "--scratch",
            scratch.as_output(),
            "--report",
            report.as_output(),
        ),
        category = "client_cases",
    )
    return [DefaultInfo(default_output = report)]

_client_cases = rule(
    impl = _client_cases_impl,
    attrs = {
        # komira's `mojo_bundle` of the program under test.
        "bundle": attrs.dep(),
        # The program's name in the bundle: bin/<program>.
        "program": attrs.string(),
        "_driver": attrs.exec_dep(default = "//crates/js-mojo-release:client_cases_driver", providers = [RunInfo]),
        # The Rust `js` (crates/js-cli), the reference.
        "_reference": attrs.exec_dep(default = "//crates/js-mojo-release:rust_js", providers = [RunInfo]),
        # The Rust js-lease-server (crates/js-lease-server), the server the cases run against.
        "_server": attrs.exec_dep(default = "//crates/js-mojo-release:js_lease_server", providers = [RunInfo]),
    },
)

def client_cases(**kwargs):
    _client_cases(exec_compatible_with = _LINUX_X86_64, **kwargs)
