# =============================================================================
# kind.mojo: where the Lambda Cloud API is and how long one call may take.
#
# The two constants of `kind.rs` of the Rust crate js-provider-lambdalabs that
# the watcher uses (`DEFAULT_API_URL` and `API_TIMEOUT`). The rest of that file,
# the provider's table builder, is step J30.
# =============================================================================

comptime DEFAULT_API_URL: StaticString = "https://cloud.lambdalabs.com"
"""The address of the API unless the configuration names another."""

comptime API_TIMEOUT_SECONDS: Int = 30
"""The most one call of the API may take, in seconds, from its start to its
whole answer."""
