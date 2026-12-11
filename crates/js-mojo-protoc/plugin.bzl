"""The rule of this package's target `plugin` (BUCK): the program `js-protoc-gen-mojo`, built by buildrules.

buildrules names a build unit by its content id, which changes with the package, and gives a unit no
visibility of its own; the binary's name does not change. `plugin` finds the binary's unit in the
generated table by that name and gives its executable, public, as the plugin of komira's Mojo proto
toolchain (toolchains/BUCK), which reads the first default output of the target it is given.
"""

load("//:buildrules.lock.bzl", "MEMBERS", "UNITS")

# The cargo name of the binary, as crates/js-mojo-protoc/Cargo.toml declares it.
_BINARY = "js-protoc-gen-mojo"

def plugin_unit():
    """The label of the binary's build unit in this package, or None when the table has no single one.

    With None, `plugin` fails when it is analysed, naming the fix, and the package still loads.
    """
    ids = [
        uid
        for uid in MEMBERS["js-mojo-protoc"]["build"]["roots"]
        if UNITS[uid]["target_kind"] == ["bin"] and UNITS[uid]["target_name"] == _BINARY
    ] if "js-mojo-protoc" in MEMBERS else []
    if len(ids) != 1:
        return None
    return ":" + ids[0].replace(":", "_")

def _plugin_impl(ctx):
    if ctx.attrs.unit == None:
        fail("the generated table (buildrules.lock.bzl) has no single build unit of the binary `{}` of js-mojo-protoc: run `buildrules sync` and commit what it writes (docs/farm.md)".format(_BINARY))
    exe = ctx.attrs.unit[DefaultInfo].default_outputs[0]
    return [DefaultInfo(default_output = exe), RunInfo(args = cmd_args(exe))]

plugin_binary = rule(
    impl = _plugin_impl,
    attrs = {
        "unit": attrs.option(attrs.dep(), default = None),
    },
)
