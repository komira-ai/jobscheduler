"""`program`: a binary of a Cargo package as a runnable target (`RunInfo`), so that a
`blackbox_test` can take it as its driver. buildrules builds a package's binary as a unit target
that gives `DefaultInfo` alone; `bin_unit` names that unit."""

load("//:buildrules.lock.bzl", "MEMBERS", "UNITS")

def bin_unit(crate, name):
    """The label of the unit of the `[[bin]]` `name` of `crate` that the package's debug build
    (`cargo build -p <crate>`, buildrules' `:bin` step) builds, from the table `buildrules sync`
    writes: one of the package's `build` roots (a unit's target is its id with `:` made `_`)."""
    roots = MEMBERS[crate]["build"]["roots"]
    ids = [i for i in roots if UNITS[i]["target_name"] == name and UNITS[i]["target_kind"] == ["bin"]]
    if len(ids) != 1:
        fail("{} build units of the binary `{}` of {} in buildrules.lock.bzl: {}".format(len(ids), name, crate, ids))
    return ":" + ids[0].replace(":", "_")

def _impl(ctx):
    exe = ctx.attrs.exe[DefaultInfo].default_outputs[0]
    return [DefaultInfo(default_output = exe), RunInfo(args = cmd_args(exe))]

program = rule(
    impl = _impl,
    attrs = {
        # The binary's build unit (`bin_unit`).
        "exe": attrs.dep(),
    },
)
