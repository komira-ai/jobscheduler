# =============================================================================
# seccomp.mojo: the seccomp profile every contained job runs under, and the
# file it is kept in.
#
# The port of crates/js-agent/src/cli_runtime/seccomp.rs. Left alone, Docker
# and Podman filter a container's system calls with a profile built into the
# engine that changes with its version. The agent passes a profile of its own
# (`--security-opt seccomp=<file>`), so the filter a job meets does not depend
# on the engine release the host has. The profile is the default profile of
# containers/common v0.57.4 with `ADDR_NO_RANDOMIZE` allowed in the four
# `personality` entries (sanitizers, `gdb`, `rr` and `valgrind` set it); its
# bytes are in seccomp_profile.mojo.
#
# Difference from Rust: the temporary file of a rewrite is komira's
# `write_file_atomic` (a random name beside the profile, synced, renamed), and
# the mode is set after the rename.
# =============================================================================

from fs.atomic_write import write_file_atomic
from libc.at_calls import at_cwd, fchmodat

from .seccomp_profile import pinned_profile

comptime PROFILE_FILE: StaticString = "seccomp+pinned.json"
"""The name of the profile's file. The `+` is not in the grammar of a run id,
so no run's directory can have this name."""


struct ProfileErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why the profile could not be installed."""

    var _v: Int

    comptime INVALID_INPUT = ProfileErrorKind(0)
    """The directory is not a place the engine can be told about."""
    comptime IO = ProfileErrorKind(1)
    """The file could not be written."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct ProfileError(Copyable, Movable, Writable):
    """Why the profile could not be installed."""

    var kind: ProfileErrorKind
    """Which failure."""
    var message: String
    """The system's reason."""

    def __init__(out self, kind: ProfileErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def profile() -> String:
    """The pinned profile."""
    return pinned_profile()


def _is_current(path: String, want: String) -> Bool:
    """Whether the file at `path` holds exactly `want`."""
    try:
        with open(path, "r") as f:
            return f.read() == want
    except:
        return False


def install_profile(dir: String) raises ProfileError -> String:
    """Makes sure `dir` holds the pinned profile under `PROFILE_FILE` and
    returns the file's path, the value that follows `seccomp=`.

    A file that holds the pinned bytes is left alone; any other (missing,
    changed, shorter) is replaced through a temporary file and a rename, so
    the engine never reads half a profile. `dir` is the agent's scratch root.
    Raises `INVALID_INPUT` when `dir` holds a comma (Docker splits a
    `--security-opt` value on commas, so the path would be read as more than
    a file name) and `IO` when the file cannot be written."""
    var path = dir + "/" + String(PROFILE_FILE)
    if "," in path:
        raise ProfileError(ProfileErrorKind.INVALID_INPUT, "the directory must be UTF-8 without a comma")
    var text = profile()
    if _is_current(path, text):
        return path
    try:
        write_file_atomic(path, text.as_bytes())
    except e:
        raise ProfileError(ProfileErrorKind.IO, String(e))
    try:
        fchmodat(at_cwd(), path, 0o644)
    except e:
        raise ProfileError(ProfileErrorKind.IO, String(e))
    return path
