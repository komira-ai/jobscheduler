# =============================================================================
# js_store/names.mojo -- how the store's refusals name the setting
# =============================================================================
#
# The port of `StoreNames` of crates/js-lease-server/src/config/store.rs (its
# `refuse`; the SQLite gate's wording stays in js_config.store): the store
# setting came from `--store` or from `server.store`, and a refusal of the
# start about the store names the one it came from.
#
# Differences from the Rust code: an enum of two variants is a struct holding
# which of the two it is (`flags()` or `file()`).
# =============================================================================

from js_config.refusal import StartupError


struct StoreNames(Copyable, ImplicitlyCopyable, Movable):
    """Where the store setting came from, which decides how its refusals name
    it."""

    var from_flags: Bool
    """True for `--store`, false for `server.store` of the configuration
    file."""

    def __init__(out self, from_flags: Bool):
        self.from_flags = from_flags

    @staticmethod
    def flags() -> Self:
        """The setting came from `--store`."""
        return Self(True)

    @staticmethod
    def file() -> Self:
        """The setting came from `server.store` of the configuration file."""
        return Self(False)

    def refuse(self, reason: String) -> StartupError:
        """A refusal of the store setting for `reason`, naming the flag or
        the key."""
        if self.from_flags:
            return StartupError.new("--store", reason)
        return StartupError.at("server.store", reason)
