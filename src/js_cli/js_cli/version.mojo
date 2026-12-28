# =============================================================================
# version.mojo: the version `js --version` prints.
# =============================================================================

from std.sys.defines import get_defined_string

comptime VERSION = get_defined_string["JS_VERSION", "0.1.0"]()
"""The version of `js`: the define JS_VERSION, which the program's build gives
(src/js_cli/BUCK: the release's version in a release, otherwise the workspace
version of Cargo.toml, `[workspace.package] version`, which the Rust program
prints); `0.1.0`, that workspace version, in a build without it (the package's
own tests)."""
