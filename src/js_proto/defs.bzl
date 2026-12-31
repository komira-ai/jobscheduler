"""`js_proto_library`: the Mojo of the job service's `.proto` files, generated in the build by komira's Mojo proto toolchain.

The `.proto` files stay where the Rust crate js-proto compiles them (`crates/js-proto/proto`, exported
whole as `//crates/js-proto:proto`), so one copy is the schema of both languages. komira's
`mojo_proto_library` stages `.proto` files of its own package and of `export_file`s named by their
path; this macro runs the same generation (`generate_proto_dir`, the toolchain's plugin and
`proto_gen`) over that one directory, with `messages_only=true`, and builds the library from its
output the way komira builds a welded `mojo_proto_library` that commits nothing (tools/build/mojo/proto.bzl
and tools/build/gen/defs.bzl in komira):

    <name>_gen      the plugin's output for the current `.proto` files: `gen/<name>/`, its
                    `__init__.mojo`, one `<stem>.mojo` per file of `generate` and `_parts/`,
                    each a sub-target of its name
    <name>          a `mojo_library` over that output; `<name>[gen]` is it

The `.proto` files, the options and the plugin are inputs of the generation action, so a change to
one regenerates the output and rebuilds the library; nothing generated is in the source tree.

`messages_only`: the messages and enums, without the service clients and servers the plugin would
write for `JobService` and `MountProvider`. The Rust job client never retries a call, and the
generated client retries every call the `google.api.http` option makes a GET, so the Mojo client is
written over komira's gRPC client with the call table js-job-surface writes (src/js_job_surface),
as the Rust one is; the package stays pure (no clock, no socket).
"""

load("@komira//tools/build/mojo:defs.bzl", "mojo_library")
load("@komira//tools/build/mojo:proto.bzl", "MojoProtoToolchainInfo", "PARTS_DIR", "check_proto_import_name", "generate_proto_dir")

def module_files(generate):
    """The `<stem>.mojo` file the plugin writes for each import path of `generate`, in its order.

    The macro names the library's sources with it before analysis and the generation rule names the
    files the plugin must write with it, so the two cannot disagree.
    """
    return [path.rsplit("/", 1)[-1].removesuffix(".proto") + ".mojo" for path in generate]

def _gen_impl(ctx):
    check_proto_import_name(ctx, ctx.attrs.import_name)
    ptc = ctx.attrs.proto_toolchain[MojoProtoToolchainInfo]
    for path in ctx.attrs.generate:
        if not path.endswith(".proto"):
            fail("{}: `{}` is not a .proto file".format(ctx.label, path))
    names = module_files(ctx.attrs.generate)
    seen = {}
    for name in names:
        if name in seen:
            fail("{}: two .proto files generate `{}`; the generated package is flat".format(ctx.label, name))
        seen[name] = True
    opt = ",".join([
        "default_wire=proto",
        "default_protocol=grpc",
        "package_prefix=" + ctx.attrs.import_name,
        "messages_only=true",
    ])
    tree = ctx.attrs.proto[DefaultInfo].default_outputs[0]
    gen_dir = generate_proto_dir(ctx, ptc.plugin, "mojo", opt, [tree], ctx.attrs.generate, names, ctx.attrs.import_name)
    files = ["__init__.mojo", PARTS_DIR] + names
    return [DefaultInfo(
        default_output = gen_dir,
        sub_targets = {f: [DefaultInfo(default_output = gen_dir.project(f))] for f in files},
    )]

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
    """`<name>_gen` and the library `<name>` over its output (the module docs).

    `kwargs` go to the `mojo_library` (`conda`, `readme`, `test_data`).
    """
    gen = name + "_gen"
    vis = {"visibility": visibility} if visibility != None else {}
    _js_proto_gen(name = gen, proto = proto, generate = generate, import_name = name, **vis)
    mojo_library(
        name = name,
        srcs = [":{}[{}]".format(gen, f) for f in ["__init__.mojo", PARTS_DIR] + module_files(generate)],
        deps = deps,
        gen = ":" + gen,
        test_srcs = test_srcs,
        **(vis | kwargs)
    )
