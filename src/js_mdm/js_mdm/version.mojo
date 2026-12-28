# =============================================================================
# version.mojo: the version `js-mdm --version` prints.
# =============================================================================

from std.sys.defines import get_defined_string

comptime VERSION = get_defined_string["JS_VERSION", "0.1.0"]()
"""The version of `js-mdm`: the define JS_VERSION, which the program's build gives (src/js_mdm/BUCK: the workspace version
of Cargo.toml, `[workspace.package] version`, which the Rust program prints); `0.1.0`, that workspace version, in a build
without it (the package's own tests)."""
