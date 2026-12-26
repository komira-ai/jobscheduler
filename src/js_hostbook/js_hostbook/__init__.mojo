"""`js_hostbook`: the host table the registry reads, in Mojo (docs/design/mojo-jobscheduler.md, sections 1.2 and 2.2).

The port of the Rust crate `js-provider` (crates/js-provider), renamed by the design: `HostBook`, the table of hosts a
server lists (which hosts are listed, their shapes and their memory rules), and `StartAck` and `Observed`, what a table
answers about a lease. The value types a booking is made of are re-exported from `js_types`, as the Rust crate does:
`Candidate`, `HostCapacity`, `RefusalCode` and `StartSpec`. The booking calls of the Rust table (`start_where`,
`start_by`, `start_over`, `seat`, `stop` and their helpers) are not ported: no server code calls them. Pure: it reads no
clock, opens no socket and draws no random number.

The public API takes and returns owned values only; no pointers.
"""

from js_types import Candidate, HostCapacity, RefusalCode, StartSpec

from .ack import Observed, StartAck
from .book import HostBook
