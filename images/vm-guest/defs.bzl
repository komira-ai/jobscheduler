"""The rules of the Linux VM guest image (README.md): each is one command line of `js-vm-image`
(crates/js-vm-image), which does the work and is tested in that crate."""

load("@buildrules//rules/core:unpack.bzl", "UNPACK", "unpack_cmd")
load("//:buildrules.lock.bzl", "MEMBERS", "PACKAGES", "UNITS")

def release_bin(crate, name):
    """The label of the unit that builds the `[[bin]]` `name` of the workspace member `crate` with
    the release profile, from the table `buildrules sync` writes (a unit's target is its id with
    `:` made `_`, in the member's package)."""
    roots = MEMBERS[crate]["release"]["roots"]
    ids = [i for i in roots if UNITS[i]["target_name"] == name and UNITS[i]["target_kind"] == ["bin"]]
    if len(ids) != 1:
        fail("{} release units of the binary `{}` of {} in buildrules.lock.bzl: {}".format(len(ids), name, crate, ids))
    return "//{}:{}".format(PACKAGES[crate]["path"], ids[0].replace(":", "_"))

# The program every rule here runs.
_TOOL = release_bin("js-vm-image", "js-vm-image")

def _tool(ctx):
    return ctx.attrs._tool[DefaultInfo].default_outputs[0]

def _deb_tree_impl(ctx):
    out = ctx.actions.declare_output(ctx.label.name, dir = True)
    ctx.actions.run(
        cmd_args(_tool(ctx), "deb-tree", "--out", out.as_output(), ctx.attrs.debs),
        category = "deb_tree",
    )
    return [DefaultInfo(default_output = out)]

# The files of Debian packages as one directory: `/usr` merged, every link kept inside it.
deb_tree = rule(
    impl = _deb_tree_impl,
    attrs = {
        "debs": attrs.list(attrs.source()),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _kernel_source_impl(ctx):
    out = ctx.actions.declare_output("src", dir = True)
    ctx.actions.run(
        unpack_cmd(str(ctx.label), ctx.attrs.unpack, ctx.attrs.archive, out, ctx.attrs.sha256, ctx.attrs.size_bytes, ctx.attrs.max_output, 1, "tar.xz"),
        category = "unpack",
    )
    return [DefaultInfo(default_output = out)]

# A kernel release's source tarball, unpacked (its top directory stripped).
kernel_source = rule(
    impl = _kernel_source_impl,
    attrs = {
        "archive": attrs.source(),
        "max_output": attrs.int(),
        "sha256": attrs.string(),
        "size_bytes": attrs.int(),
        "unpack": attrs.exec_dep(default = UNPACK),
    },
)

def _kernel_impl(ctx):
    vmlinux = ctx.actions.declare_output("vmlinux")
    config = ctx.actions.declare_output("config")
    work = ctx.actions.declare_output("work", dir = True)
    ctx.actions.run(
        cmd_args(
            _tool(ctx),
            "kernel",
            "--src",
            ctx.attrs.src,
            "--toolchain",
            ctx.attrs.toolchain,
            "--libs",
            ctx.attrs.libs,
            "--base-config",
            ctx.attrs.base_config,
            "--fragment",
            ctx.attrs.fragment,
            "--work",
            work.as_output(),
            "--vmlinux",
            vmlinux.as_output(),
            "--config",
            config.as_output(),
        ),
        category = "kernel",
    )
    return [DefaultInfo(
        default_output = vmlinux,
        sub_targets = {"config": [DefaultInfo(default_output = config)]},
    )]

# `vmlinux`, built from `base_config` with `fragment` over it; `[config]` is the built `.config`.
# The action fails when the built config does not hold every option of the fragment.
kernel = rule(
    impl = _kernel_impl,
    attrs = {
        "base_config": attrs.source(),
        "fragment": attrs.source(),
        "libs": attrs.source(),
        "src": attrs.source(),
        "toolchain": attrs.source(),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _rootfs_impl(ctx):
    out = ctx.actions.declare_output("rootfs.ext4")
    work = ctx.actions.declare_output("work", dir = True)
    cmd = cmd_args(_tool(ctx), "rootfs", "--base", ctx.attrs.base)
    for path in ctx.attrs.drops:
        cmd.add("--drop", path)
    for deb in ctx.attrs.debs:
        cmd.add("--deb", deb)
    for dest, (src, mode) in ctx.attrs.files.items():
        cmd.add("--file", cmd_args(dest, "=", src, ":", mode, delimiter = ""))
    for dest, mode in ctx.attrs.dirs.items():
        cmd.add("--dir", "{}:{}".format(dest, mode))
    for dest, target in ctx.attrs.links.items():
        cmd.add("--link", "{}={}".format(dest, target))
    cmd.add(
        "--e2fsprogs",
        ctx.attrs.e2fsprogs,
        "--label",
        ctx.attrs.label,
        "--work",
        work.as_output(),
        "--out",
        out.as_output(),
    )
    ctx.actions.run(cmd, category = "rootfs")
    return [DefaultInfo(default_output = out)]

# The root file system: the base archive but for the paths it drops, the packages over it, then
# the files, directories and links the image adds (each owned by root), as one ext4 image made by
# `mkfs.ext4 -d`.
rootfs = rule(
    impl = _rootfs_impl,
    attrs = {
        "base": attrs.source(),
        "debs": attrs.list(attrs.source(), default = []),
        # A directory's path to its octal mode.
        "dirs": attrs.dict(attrs.string(), attrs.string(), default = {}),
        # Paths of the base the image leaves out, each with everything under it.
        "drops": attrs.list(attrs.string(), default = []),
        "e2fsprogs": attrs.source(),
        # A file's path to its source and octal mode.
        "files": attrs.dict(attrs.string(), attrs.tuple(attrs.source(), attrs.string()), default = {}),
        "label": attrs.string(),
        # A symbolic link's path to its target.
        "links": attrs.dict(attrs.string(), attrs.string(), default = {}),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _vm_image_impl(ctx):
    out = ctx.actions.declare_output(ctx.label.name, dir = True)
    ref = ctx.actions.declare_output("reference")
    ctx.actions.run(
        cmd_args(
            _tool(ctx),
            "image",
            "--name",
            ctx.label.name,
            "--kernel",
            ctx.attrs.kernel,
            "--rootfs",
            ctx.attrs.rootfs,
            "--out",
            out.as_output(),
            "--reference",
            ref.as_output(),
        ),
        category = "image",
    )
    return [DefaultInfo(
        default_output = out,
        sub_targets = {"reference": [DefaultInfo(default_output = ref)]},
    )]

# The image: one directory holding `vmlinux`, `rootfs.ext4` and `manifest.json`; `[reference]`
# is `<name>@sha256:<the manifest's SHA-256>`.
vm_image = rule(
    impl = _vm_image_impl,
    attrs = {
        "kernel": attrs.source(),
        "rootfs": attrs.source(),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _vm_image_test_impl(ctx):
    marker = ctx.actions.declare_output("passed")
    ctx.actions.run(
        cmd_args(
            _tool(ctx),
            "check",
            "--image",
            ctx.attrs.image,
            "--reference",
            ctx.attrs.reference,
            "--config",
            ctx.attrs.config,
            "--fragment",
            ctx.attrs.fragment,
            "--e2fsprogs",
            ctx.attrs.e2fsprogs,
            "--unit",
            ctx.attrs.unit,
            "--flag",
            ctx.attrs.flag,
            "--marker",
            marker.as_output(),
        ),
        category = "image_test",
    )
    return [DefaultInfo(default_output = marker)]

# The image's test, run when the target is built: the built kernel config holds the fragment,
# the manifest names both files by their SHA-256 and the reference is the manifest's, and the
# guest agent's unit in rootfs.ext4 passes `flag`.
vm_image_test = rule(
    impl = _vm_image_test_impl,
    attrs = {
        "config": attrs.source(),
        "e2fsprogs": attrs.source(),
        "flag": attrs.string(),
        "fragment": attrs.source(),
        "image": attrs.source(),
        "reference": attrs.source(),
        "unit": attrs.string(),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _vm_payload_impl(ctx):
    out = ctx.actions.declare_output("js-vm-payload_{}_amd64.deb".format(ctx.attrs.version))
    work = ctx.actions.declare_output("work", dir = True)
    ctx.actions.run(
        cmd_args(
            _tool(ctx),
            "payload",
            "--version",
            ctx.attrs.version,
            "--driver",
            ctx.attrs.driver,
            "--firecracker",
            ctx.attrs.firecracker,
            "--firecracker-version",
            ctx.attrs.firecracker_version,
            "--image",
            ctx.attrs.image,
            "--work",
            work.as_output(),
            "--out",
            out.as_output(),
        ),
        category = "vm_payload",
    )
    return [DefaultInfo(default_output = out)]

# The VM payload package (packaging/js-vm-payload/README.md): `js-vm-payload_<version>_amd64.deb`,
# holding the driver helper, Firecracker and its jailer with their manifest, and the guest image.
vm_payload = rule(
    impl = _vm_payload_impl,
    attrs = {
        "driver": attrs.source(),
        "firecracker": attrs.source(),
        "firecracker_version": attrs.string(),
        "image": attrs.source(),
        "version": attrs.string(),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _vm_payload_test_impl(ctx):
    marker = ctx.actions.declare_output("passed")
    ctx.actions.run(
        cmd_args(_tool(ctx), "payload-check", "--deb", ctx.attrs.deb, "--marker", marker.as_output()),
        category = "vm_payload_test",
    )
    return [DefaultInfo(default_output = marker)]

# The package's test, run when the target is built: the package holds exactly its files, owned by
# root, and its manifests and SHA256SUMS name each file by its SHA-256 (`js-vm-image payload-check`).
vm_payload_test = rule(
    impl = _vm_payload_test_impl,
    attrs = {
        "deb": attrs.source(),
        "_tool": attrs.dep(default = _TOOL),
    },
)

def _vm_payload_release_impl(ctx):
    return [DefaultInfo(default_output = ctx.attrs.deb, other_outputs = ctx.attrs.test[DefaultInfo].default_outputs)]

# The package a release publishes: `deb` as the default output, with the default output of its
# test `test` built beside it, so a build of the target fails when the test fails. `buck2 build
# --out` copies the default output alone, the package.
vm_payload_release = rule(
    impl = _vm_payload_release_impl,
    attrs = {
        "deb": attrs.source(),
        "test": attrs.dep(),
    },
)
