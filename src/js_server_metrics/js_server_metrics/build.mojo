# =============================================================================
# build.mojo: what the running server program is: its version and the commit
# its source is, written as one series after the server's own work,
# `js_build_info{version="...",commit="..."} 1`, so a scrape says which release
# of the server answered it.
#
# The port of `write` of crates/js-lease-server/src/metrics/build.rs.
#
# Differences from the Rust code:
# - Rust fixes both when the program is compiled (`THIS`, from the package
#   version and `GITHUB_SHA`). Mojo has no such compile-time environment, and a
#   program reads no environment variable, so the program gives the two texts
#   it was started with (`Build`); `UNKNOWN_COMMIT` is the commit of a build
#   that knows none.
# =============================================================================

from .help import JS_BUILD_INFO_HELP
from .text import family, label

comptime UNKNOWN_COMMIT = "unknown"
"""The commit a build outside the release workflow names."""


@fieldwise_init
struct Build(Copyable, Equatable, Movable):
    """The running server program."""

    var version: String
    """The program's version."""
    var commit: String
    """The commit it was built from."""

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.commit == other.commit


def write_build(mut out: String, build: Build):
    """Appends the family `js_build_info` and its one sample of 1."""
    family(out, "js_build_info", "gauge", JS_BUILD_INFO_HELP)
    out += (
        'js_build_info{version="' + label(build.version) + '",commit="' + label(build.commit) + '"} 1\n'
    )
