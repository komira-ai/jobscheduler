"""`js_whole`: the pure rules of whole-node placement, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-whole` (crates/js-whole): the caps on how many hosts may be reserved or held
whole, the cost that orders the hosts to drain, and the pool settings of the class. Pure: it reads no clock,
sleeps nowhere, opens no socket. Each rule is a function of plain structs and plain integers (milliseconds), so a
caller decides on facts it has just read.

- `js_whole.cost`: which host a reservation drains first, and the tail it drains to.
- `js_whole.caps`: the effective ceiling, the cap that blocks a reservation, the reservations to drop when the
  ceiling falls, and the last-capable-host rule. Reached by its path, as the Rust `caps` module is.
- `js_whole.config`: `WholeNodeConfig`, the settings with their defaults; the root re-exports it and the three
  defaults, as the Rust crate does.

The public API takes and returns owned values only; no pointers.
"""

from .config import (
    DEFAULT_PREPARE_TIMEOUT_MS,
    DEFAULT_REGAIN_GRACE_MS,
    DEFAULT_RESERVE_BACKOFF_MS,
    WholeNodeConfig,
)
