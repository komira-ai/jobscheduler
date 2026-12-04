"""The rules of the black-box tests of the released js-lease-server (BUCK): a release's gzip'd
tarball pinned, or passed in its place by a release (`released_tarball`); that tarball written
again as a Debian package by the packer (`repack`), which a `blackbox_test` unpacks; and the driver
with the scenario it runs (`scenario`)."""

load("@buildrules//rules/blackbox:checks.bzl", "candidate_keys", "check_candidate")
load("@buildrules//rules/core:pinned_file.bzl", "pinned_file")

def released_tarball(name, url, sha256, size, candidate):
    """A sha256-pinned download of a release's tarball. A run of another release passes its own
    by `-c blackbox.<candidate>_url=... -c blackbox.<candidate>_sha256=... -c
    blackbox.<candidate>_size=...` (all three, or none), as a `blackbox_test` package's candidate
    is passed; a key given empty is refused."""
    values = [read_root_config("blackbox", key, None) for key in candidate_keys(candidate)]
    given = check_candidate("//crates/js-server-blackbox:" + name, candidate, values)
    if given:
        url, sha256, size = given.url, given.sha256, given.size
    pinned_file(url = url, name = name, sha256 = sha256, size_bytes = size)

def _repack_impl(ctx):
    out = ctx.actions.declare_output(ctx.attrs.package + ".deb")
    ctx.actions.run(
        cmd_args(
            ctx.attrs.packer[RunInfo],
            ctx.attrs.tarball,
            str(ctx.attrs.strip),
            ctx.attrs.prefix,
            ctx.attrs.package,
            out.as_output(),
        ),
        category = "repack",
    )
    return [DefaultInfo(default_output = out)]

repack = rule(
    impl = _repack_impl,
    attrs = {
        # The Debian package's name.
        "package": attrs.string(),
        # The packer (`js-server-blackbox-pack`).
        "packer": attrs.exec_dep(providers = [RunInfo]),
        # Where the tarball's entries go in the package.
        "prefix": attrs.string(),
        # How many leading path parts of each entry are dropped (the tarball's top directory).
        "strip": attrs.int(),
        # The gzip'd tarball.
        "tarball": attrs.source(),
    },
)

def _scenario_impl(ctx):
    exe = ctx.attrs.exe[DefaultInfo].default_outputs[0]
    return [DefaultInfo(default_output = exe), RunInfo(args = cmd_args(exe, ctx.attrs.scenario))]

scenario = rule(
    impl = _scenario_impl,
    attrs = {
        # The driver's build unit (js-blackbox's `bin_unit`).
        "exe": attrs.dep(),
        # The scenario the driver runs, its first argument: the runner adds the root after it.
        "scenario": attrs.string(),
    },
)
