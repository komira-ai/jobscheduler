"""`unpacked_postgres`: the pinned PostgreSQL build (BUCK) unpacked, for the tests that start a server of their own.

The archive is unpacked by buildrules' pinned `unpack` (rules/core/unpack.bzl) with its sha256, its size and a limit on
what it may decompress to. Its top directory is stripped, so the output holds `bin/`, `lib/` and `share/`.
"""

load("@buildrules//rules/core:unpack.bzl", "UNPACK", "unpack_cmd")

# The most bytes the archive may decompress to: the pinned archive holds 111634881 bytes of files, and 160 MiB leaves
# room without letting a bomb through.
_MAX_OUTPUT = 160 * 1024 * 1024

def _impl(ctx):
    out = ctx.actions.declare_output(ctx.label.name, dir = True)
    ctx.actions.run(
        unpack_cmd(ctx.label, ctx.attrs.unpack, ctx.attrs.archive[DefaultInfo].default_outputs[0], out, ctx.attrs.sha256, ctx.attrs.size_bytes, _MAX_OUTPUT, 1, "tar.gz"),
        category = "postgres_unpack",
    )
    return [DefaultInfo(default_output = out)]

unpacked_postgres = rule(
    impl = _impl,
    doc = "The archive `archive` (pinned by `sha256` and `size_bytes`) unpacked into a directory, its top directory stripped.",
    attrs = {
        "archive": attrs.dep(),
        "sha256": attrs.string(),
        "size_bytes": attrs.int(),
        "unpack": attrs.exec_dep(default = UNPACK, providers = [RunInfo]),
    },
)
