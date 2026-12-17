"""`flags_reference`: the flag reference of one program as a page, written from the program's own `--help` by buildrules' `cli_reference`.

The site renders the command reference of one program, `js` (docs.toml's `[api] cli`, `/reference/cli/`). `js-lease-server` takes
no subcommand, so its reference is the help of the program itself (`--command=`, the program alone), written
by the same tool the site's reference is: `cli_reference` runs `<program> --help` twice, each run in a new empty directory with an
environment of `LC_ALL=C` and `NO_COLOR=1` alone, and writes the page only when the help exits 0, writes nothing to standard error,
is the same both times and holds no escape byte, 40 hex digits or absolute path (buildrules' tools/docs/README.md, "cli_reference");
otherwise the action fails and writes no page. The page is `# <name> command reference`, then the help in a `text` fence.
"""

def _flags_reference_impl(ctx):
    where = str(ctx.label.raw_target())
    outputs = ctx.attrs.program[DefaultInfo].default_outputs
    if len(outputs) != 1:
        fail("{}: {} has {} default outputs; it is the one program".format(where, ctx.attrs.program.label.raw_target(), len(outputs)))
    page = ctx.actions.declare_output(ctx.label.name + ".md")
    scratch = ctx.actions.declare_output(ctx.label.name + ".scratch", dir = True)
    ctx.actions.run(
        cmd_args(
            ctx.attrs._cli_reference[RunInfo],
            "--exe",
            cmd_args(outputs[0], hidden = ctx.attrs.program[RunInfo]),
            "--name",
            ctx.attrs.program_name,
            "--scratch",
            scratch.as_output(),
            "--out",
            page.as_output(),
            "--command=",
        ),
        category = "flags_reference",
    )
    # The page is also a `RunInfo` of itself, as `docs_site`'s `tools` take one (the root BUCK binds it to the site's blocks): a
    # block that named the tool would be given the page's path.
    return [DefaultInfo(default_output = page, other_outputs = [scratch]), RunInfo(args = cmd_args(page))]

flags_reference = rule(
    impl = _flags_reference_impl,
    attrs = {
        # The program (`program` of crates/js-blackbox/driver.bzl): one default output, its executable.
        "program": attrs.exec_dep(providers = [RunInfo]),
        # Its name: the H1 of the page and the first word of its one H2.
        "program_name": attrs.string(),
        "_cli_reference": attrs.exec_dep(default = "buildrules//tools/docs/cli_reference:cli_reference", providers = [RunInfo]),
    },
)
