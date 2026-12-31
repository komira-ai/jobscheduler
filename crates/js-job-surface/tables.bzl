"""The rule of this package's target `mojo_tables` (BUCK).

It runs the package's binary `js-job-surface-mojo` once, on the build farm like every other
action, with an empty environment, over the job service's descriptor set that js-proto's target
`proto_descriptors` writes (the set the Rust builds read), and gives the directory it writes,
`js_job_surface/`, with the two Mojo tables `calls.mojo` and `commands.mojo` (src/tables.rs),
each also a sub-target of its name. The Mojo package src/js_job_surface is compiled from them;
the output stays in buck-out, and nothing writes it into the tree.
"""

load("//:buildrules.lock.bzl", "MEMBERS", "UNITS")

# The cargo name of the binary, as crates/js-job-surface/Cargo.toml declares it.
_BINARY = "js-job-surface-mojo"

# The files the binary writes (MOJO_CALLS_FILE and MOJO_COMMANDS_FILE of src/lib.rs).
TABLES = ["calls.mojo", "commands.mojo"]

def tables_unit():
    """The label of the binary's build unit in this package, found in the generated table by name.

    buildrules names a unit's target by its content id, which changes with the package; the
    binary's name does not. None when the table has no such unit (or more than one): the rule
    then fails when the target is built, naming the fix, and the package still loads.
    """
    ids = [
        uid
        for uid in MEMBERS["js-job-surface"]["build"]["roots"]
        if UNITS[uid]["target_kind"] == ["bin"] and UNITS[uid]["target_name"] == _BINARY
    ]
    if len(ids) != 1:
        return None
    return ":" + ids[0].replace(":", "_")

def _mojo_tables_impl(ctx):
    if ctx.attrs.render == None:
        fail("the generated table (buildrules.lock.bzl) has no single build unit of the binary `{}` of js-job-surface: run `buildrules sync` and commit what it writes (docs/farm.md)".format(_BINARY))

    # The directory is named like the Mojo package, so each table's path in it is the path a
    # module of the package has (`js_job_surface/calls.mojo`), as komira's mojo_library stages it.
    out = ctx.actions.declare_output(ctx.attrs.package, dir = True)
    ctx.actions.run(
        cmd_args(
            ctx.attrs.render[DefaultInfo].default_outputs[0],
            ctx.attrs.descriptors[DefaultInfo].default_outputs[0],
            out.as_output(),
        ),
        env = {},
        category = "mojo_tables",
    )
    return [DefaultInfo(
        default_output = out,
        sub_targets = {name: [DefaultInfo(default_output = out.project(name))] for name in TABLES},
    )]

mojo_tables = rule(
    impl = _mojo_tables_impl,
    attrs = {
        # The encoded descriptor set, the one default output of the target.
        "descriptors": attrs.dep(),
        # The import name of the Mojo package the tables are modules of.
        "package": attrs.string(default = "js_job_surface"),
        "render": attrs.option(attrs.dep(), default = None),
    },
)
