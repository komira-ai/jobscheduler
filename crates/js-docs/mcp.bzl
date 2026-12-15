"""The MCP server of the docs site as the program `js-mcp` (docs/mcp.md), and the program of its end-to-end test.

`js_mcp` makes two files side by side, as buildrules' `:<name>_mcp` of `docs_site` does: `js-mcp`, the protomcp executable that
`:docs_mcp` copied, byte for byte, and `js-mcp.catalog.json`, the catalog protomcp started with no `--catalog` reads beside itself.
The catalog is `protodoc catalog` run on the flags `docsite mcp-flags` writes from docs.toml (`[api.mcp]`) and the descriptor set,
as `:docs_mcp`'s is, with `--cli-style call`: each tool's `argv` is `call <package>.<Service>/<Method>`, the form `js` takes (`js
call jobscheduler.v1.JobService/GetJob --request - --json`). `:docs_mcp` gives `protodoc catalog` no `--cli-style`, and its
default form, `<service> <method>` (`job-service get-job`), is no command of `js`. The catalog is written only once `:docs_mcp`
was (its outputs are hidden inputs of the flags), so docs.toml's manifest check and `:docs_mcp`'s own catalog passed first; the
end-to-end test holds the two catalogs to each other, tool for tool, but for `argv`.

`mcp_test` is the program of the end-to-end test: the binary `js-docs-mcp` of crates/js-docs (tests/bin/mcp.rs), found in the
generated table by name, as a program (`RunInfo`) a `doc_examples` target can run.
"""

load("//:buildrules.lock.bzl", "MEMBERS", "UNITS")

# The cargo name of the test program, as crates/js-docs/Cargo.toml declares it.
_TEST_BINARY = "js-docs-mcp"

def mcp_test_unit():
    """The label of the build unit of the test program in crates/js-docs, found in the generated table by name.

    buildrules names a unit's target by its content id, which changes with the package; the binary's name does not. None when the
    table has no such unit (or more than one): `mcp_test` then fails when it is built, naming the fix, and the package still loads.
    """
    ids = [
        uid
        for uid in MEMBERS["js-docs"]["build"]["roots"]
        if UNITS[uid]["target_kind"] == ["bin"] and UNITS[uid]["target_name"] == _TEST_BINARY
    ]
    if len(ids) != 1:
        return None
    return "//crates/js-docs:" + ids[0].replace(":", "_")

def _mcp_test_impl(ctx):
    if ctx.attrs.exe == None:
        fail("the generated table (buildrules.lock.bzl) has no single build unit of the binary `{}` of js-docs: run `buildrules sync` and commit what it writes (docs/farm.md)".format(_TEST_BINARY))
    exe = ctx.attrs.exe[DefaultInfo].default_outputs[0]
    return [DefaultInfo(default_output = exe), RunInfo(args = cmd_args(exe))]

mcp_test = rule(
    impl = _mcp_test_impl,
    attrs = {
        # The binary's build unit (`mcp_test_unit`), or None when the table has none.
        "exe": attrs.option(attrs.dep(), default = None),
    },
)

def _js_mcp_impl(ctx):
    server = ctx.attrs.server[DefaultInfo]
    binary_of = server.sub_targets["binary"][DefaultInfo].default_outputs
    if len(binary_of) != 1:
        fail("{}: {}[binary] has {} default outputs; it is the one protomcp executable".format(ctx.label.raw_target(), ctx.attrs.server.label.raw_target(), len(binary_of)))
    descriptors = ctx.attrs.descriptors[DefaultInfo].default_outputs
    if len(descriptors) != 1:
        fail("{}: {} has {} default outputs; it is the one FileDescriptorSet".format(ctx.label.raw_target(), ctx.attrs.descriptors.label.raw_target(), len(descriptors)))

    # The tree docs.toml names its files in, as `:docs_mcp`'s: docs.toml at its root and the instructions page at its repository path
    # (this rule is called in the root package, so a file's short path is its repository path).
    files = {page.short_path: page for page in ctx.attrs.pages}
    files["docs.toml"] = ctx.attrs.docs
    tree = ctx.actions.copied_dir("js_mcp.tree", files)

    # 1. The flags of `protodoc catalog`, one `--name=value` a line: the descriptor set, the server's name, the instructions page and
    # each method `[api.excluded]` names. `:docs_mcp`'s outputs are hidden inputs, so this runs only once it was written.
    flags = ctx.actions.declare_output("js_mcp.flags")
    ctx.actions.run(
        cmd_args(
            ctx.attrs._docsite[RunInfo],
            "mcp-flags",
            "--docs",
            cmd_args(tree, format = "{}/docs.toml"),
            "--out",
            flags.as_output(),
            "--descriptors",
            descriptors[0],
            hidden = server.default_outputs,
        ),
        category = "js_mcp_flags",
    )

    # 2. The catalog in the call form, named for the program that reads it.
    catalog = ctx.actions.declare_output("js-mcp.catalog.json")
    ctx.actions.run(
        cmd_args(
            ctx.attrs._protodoc[RunInfo],
            "catalog",
            "--cli-style",
            "call",
            "--flags-file",
            flags,
            "--out",
            catalog.as_output(),
            hidden = [tree, descriptors[0]],
        ),
        category = "js_mcp_catalog",
    )

    # 3. The program: `:docs_mcp`'s protomcp, copied under the name the catalog is read by (an executable stays one).
    binary = ctx.actions.declare_output("js-mcp")
    ctx.actions.copy_file(binary, binary_of[0])
    return [
        DefaultInfo(
            default_output = binary,
            other_outputs = [catalog],
            sub_targets = {"catalog": [DefaultInfo(default_output = catalog)]},
        ),
        RunInfo(args = cmd_args(binary, hidden = catalog)),
    ]

js_mcp = rule(
    impl = _js_mcp_impl,
    doc = "`js-mcp` and `js-mcp.catalog.json` side by side: `:docs_mcp`'s protomcp and the catalog in the call form of `js`.",
    attrs = {
        # The FileDescriptorSet of `[api] protos`, the one default output of a proto_descriptors target.
        "descriptors": attrs.dep(),
        # The docs.toml that declares `[api.mcp]`.
        "docs": attrs.source(),
        # The pages `[api.mcp]` reads: its instructions page.
        "pages": attrs.list(attrs.source(), default = []),
        # The site's `:<name>_mcp` (buildrules' docs_site): its `binary` is the program copied.
        "server": attrs.dep(),
        "_docsite": attrs.exec_dep(default = "buildrules//tools/docs/docsite:docsite", providers = [RunInfo]),
        "_protodoc": attrs.exec_dep(default = "buildrules//tools/docs/protodoc:protodoc_cli", providers = [RunInfo]),
    },
)
