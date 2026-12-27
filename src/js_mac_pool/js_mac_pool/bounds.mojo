# =============================================================================
# bounds.mojo: the bound every list of a policy shares.
#
# Rust's `MAX_LISTED` lives in policy.rs; it is here so the trees and the Xcode catalog use it without a cycle.
# =============================================================================

comptime MAX_LISTED = 64
"""The most entries any list of a policy holds (inputs, read denies, mounts, trees, homes, grants, flags)."""
