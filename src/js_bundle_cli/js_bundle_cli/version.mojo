# =============================================================================
# version.mojo: the version `js-bundle --version` prints and `pack` writes into the config as `built.tool`.
# =============================================================================

from std.sys.defines import get_defined_string

comptime VERSION = get_defined_string["JS_VERSION", "0.1.0"]()
"""The version of `js-bundle`: the define JS_VERSION, which the program's build gives (src/js_bundle_cli/BUCK: the
workspace version of Cargo.toml, which the Rust program prints); `0.1.0`, that workspace version, in a build without
it (the package's own tests)."""
