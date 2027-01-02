# =============================================================================
# version.mojo: the version `js-lease-server --version` prints.
# =============================================================================

from std.sys.defines import get_defined_string

comptime VERSION = get_defined_string["JS_VERSION", "0.1.0"]()
"""The version of `js-lease-server`: the define JS_VERSION, which the program's
build gives (src/js_lease_server/BUCK: the release's version in a release,
otherwise the workspace version of Cargo.toml); `0.1.0`, that workspace version,
in a build without it (the package's own tests)."""

comptime PROGRAM = "js-lease-server"
"""The program's name, as its lines name it."""
