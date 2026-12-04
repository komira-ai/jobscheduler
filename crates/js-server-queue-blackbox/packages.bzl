"""The packages of the black-box test of the released lease server (BUCK): `server_deb`, the
server read out of its release archive, and `postgres_deb`, buildrules' pinned Postgres tree with
its `pg_run`. Both are written by the packer, `js-server-queue-blackbox-pack` (tests/bin/pack.rs), as a
build action, so that `blackbox_test` can put them onto the farm's base image as it puts any
package."""

def _server_deb_impl(ctx):
    out = ctx.actions.declare_output(ctx.label.name + ".deb")
    archive = ctx.attrs.archive[DefaultInfo].default_outputs[0]
    ctx.actions.run(
        cmd_args(ctx.attrs._pack[RunInfo], "server", "--archive", archive, "--out", out.as_output()),
        category = "pack_server",
    )
    return [DefaultInfo(default_output = out)]

server_deb = rule(
    impl = _server_deb_impl,
    attrs = {
        # The release archive of `js-lease-server` (a `pinned_file`).
        "archive": attrs.dep(),
        "_pack": attrs.exec_dep(default = "//crates/js-server-queue-blackbox:pack", providers = [RunInfo]),
    },
)

def _postgres_deb_impl(ctx):
    out = ctx.actions.declare_output(ctx.label.name + ".deb")
    prefix = ctx.attrs.prefix[DefaultInfo].default_outputs[0]
    pg_run = ctx.attrs.pg_run[DefaultInfo].default_outputs[0]
    ctx.actions.run(
        cmd_args(ctx.attrs._pack[RunInfo], "postgres", "--prefix", prefix, "--pg-run", pg_run, "--out", out.as_output()),
        category = "pack_postgres",
    )
    return [DefaultInfo(default_output = out)]

postgres_deb = rule(
    impl = _postgres_deb_impl,
    attrs = {
        "pg_run": attrs.dep(default = "buildrules//rules/postgres:pg_run"),
        "prefix": attrs.dep(default = "buildrules//rules/postgres:prefix"),
        "_pack": attrs.exec_dep(default = "//crates/js-server-queue-blackbox:pack", providers = [RunInfo]),
    },
)
