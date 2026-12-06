"""The rule of this package's target `proto_descriptors` (BUCK).

It runs the package's binary `js-proto-descriptors` once, on the build farm like every other
action, with an empty environment and the output path as its one argument, and gives the file it
writes, `descriptors.binpb`: the job service's descriptor set with its imports, comments and
options (src/descriptors.rs). The output stays in buck-out; nothing writes it into the tree.
"""

load("//:buildrules.lock.bzl", "MEMBERS", "UNITS")

# The cargo name of the binary, as crates/js-proto/Cargo.toml declares it.
_BINARY = "js-proto-descriptors"

def dump_unit():
    """The label of the binary's build unit in this package, found in the generated table by name.

    buildrules names a unit's target by its content id, which changes with the package; the
    binary's name does not. None when the table has no such unit (or more than one): the rule
    then fails when the target is built, naming the fix, and the package still loads.
    """
    ids = [
        uid
        for uid in MEMBERS["js-proto"]["build"]["roots"]
        if UNITS[uid]["target_kind"] == ["bin"] and UNITS[uid]["target_name"] == _BINARY
    ]
    if len(ids) != 1:
        return None
    return ":" + ids[0].replace(":", "_")

def _proto_descriptors_impl(ctx):
    if ctx.attrs.dump == None:
        fail("the generated table (buildrules.lock.bzl) has no single build unit of the binary `{}` of js-proto: run `buildrules sync` and commit what it writes (docs/farm.md)".format(_BINARY))
    out = ctx.actions.declare_output(ctx.attrs.out)
    ctx.actions.run(
        cmd_args(ctx.attrs.dump[DefaultInfo].default_outputs[0], out.as_output()),
        env = {},
        category = "proto_descriptors",
    )
    return [DefaultInfo(default_output = out)]

proto_descriptors = rule(
    impl = _proto_descriptors_impl,
    attrs = {
        "dump": attrs.option(attrs.dep(), default = None),
        "out": attrs.string(default = "descriptors.binpb"),
    },
)
