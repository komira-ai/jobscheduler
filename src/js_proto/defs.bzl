"""`js_proto_library`: the Mojo of the job service's `.proto` files, committed, through komira's Mojo proto toolchain.

The `.proto` files stay where the Rust crate js-proto compiles them (`crates/js-proto/proto`, exported
whole as `//crates/js-proto:proto`), so one copy is the schema of both languages. komira's
`mojo_proto_library` takes `.proto` files of its own package only and passes the plugin no option
but the wire, the protocol and the package prefix; this macro runs the same generation
(`generate_proto_dir`, the toolchain's plugin and `proto_gen`) over that directory, with
`messages_only=true`, and builds the library the same way a committed `mojo_proto_library` is built
(tools/build/gen/defs.bzl in komira):

    <name>_gen      the plugin's output for the current `.proto` files
    <name>_fresh    compares `generated/<name>/` with it byte by byte, naming the regenerate command
    <name>          a `mojo_library` over `generated/<name>/`, whose first gate is `<name>_fresh`

`messages_only`: the messages and enums, without the service clients and servers the plugin would
write for `JobService` and `MountProvider`. The Rust job client never retries a call, and the
generated client retries every call the `google.api.http` option makes a GET, so the Mojo client is
written over komira's gRPC client with the call table js-job-surface writes (src/js_job_surface),
as the Rust one is; the package stays pure (no clock, no socket).
"""

load("@komira//tools/build/gen:defs.bzl", "committed_sources", "declare_fresh", "declare_uncommitted", "generated_state")
load("@komira//tools/build/mojo:defs.bzl", "mojo_library")
load("@komira//tools/build/mojo:proto.bzl", "MojoProtoToolchainInfo", "check_proto_import_name", "generate_proto_dir", "proto_stem")

def _gen_impl(ctx):
    check_proto_import_name(ctx, ctx.attrs.import_name)
    ptc = ctx.attrs.proto_toolchain[MojoProtoToolchainInfo]
    names = []
    for path in ctx.attrs.generate:
        name = proto_stem(ctx, path) + ".mojo"
        if name in names:
            fail("{}: two .proto files generate `{}`; the generated package is flat".format(ctx.label, name))
        names.append(name)
    opt = ",".join([
        "default_wire=proto",
        "default_protocol=grpc",
        "package_prefix=" + ctx.attrs.import_name,
        "messages_only=true",
    ])
    tree = ctx.attrs.proto[DefaultInfo].default_outputs[0]
    gen_dir = generate_proto_dir(ctx, ptc.plugin, "mojo", opt, [tree], ctx.attrs.generate, names, ctx.attrs.import_name)
    return [DefaultInfo(default_output = gen_dir)]

_js_proto_gen = rule(
    impl = _gen_impl,
    attrs = {
        # The import paths, under `proto`, of the files whose Mojo is generated.
        "generate": attrs.list(attrs.string()),
        "import_name": attrs.string(),
        # The directory of the `.proto` files, the root of their import paths.
        "proto": attrs.dep(),
        "proto_toolchain": attrs.toolchain_dep(default = "toolchains//:mojo_proto", providers = [MojoProtoToolchainInfo]),
    },
)

def js_proto_library(name, proto, generate, deps, test_srcs, visibility = None, **kwargs):
    """`<name>_gen`, `<name>_fresh` and the library `<name>` over `generated/<name>/` (the module docs).

    `kwargs` go to the `mojo_library` (`conda`, `readme`, `test_data`).
    """
    gen = name + "_gen"
    vis = {"visibility": visibility} if visibility != None else {}
    _js_proto_gen(name = gen, proto = proto, generate = generate, import_name = name, **vis)
    state = generated_state(name)
    declare_fresh(name, ":" + gen, state, visibility)
    committed = committed_sources(state)
    if not committed:
        declare_uncommitted(name, ":" + gen, state, visibility)
        return
    mojo_library(
        name = name,
        srcs = committed,
        deps = deps,
        fresh_gate = ":" + name + "_fresh",
        test_srcs = test_srcs,
        **(vis | kwargs)
    )
