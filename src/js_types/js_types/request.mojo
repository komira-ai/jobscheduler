# =============================================================================
# request.mojo: what a caller asks for (`Request`) and the rules every request
# meets whatever its class and provider (`Request.validate`, `RequestError`).
#
# The port of `js_types::request` (crates/js-types/src/request.rs).
#
# In Rust, `request` and `job` import each other: `Requirements.from_request`
# reads a `Request`, and `Request.validate` reads `Requirements`. The two
# types are defined together in `job.mojo`, which comes first in the order of
# the modules, and this module names them, so a reader of the Rust file finds
# `Request` and `RequestError` under this module as well.
#
# What the port does differently from Rust: `Request.max_wall` is
# `max_wall_ns`, a `Duration` in nanoseconds, and `Request.labels` is a
# `TextMap`.
# =============================================================================

from .job import Request, RequestError
