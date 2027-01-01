"""`js_sched.scheduler.servable`: which live workers can run a request, for one placement round (crates/js-sched/src/
servable.rs and src/servable/):

- `attempt`: `Attempt`, one request to place: what it is, which workers are out, and what it will be charged.
- `matches`: `Memo`, the platform matches of a round, and `Matches`, the ones the scheduler keeps between rounds.
- `servable`: `Servable`, the live workers of a round, with `Verdict`, `Passed`, `Placed`, `Fit`, `charge_on`,
  `profile_on` and `avoided`.
- `fit`: `fit` (import it from the module, which its name shadows), the pick of a worker and its booking, with `pool_of`, `probe`, `admitted` and `scored`.
- `heads`: the workers a blocked head or a whole-machine request holds (`hold_for_head_by_start`, `reserve`, `roomy`,
  `capable`).
- `verdict`: `verdict` (import it from the module), `cordoned_could` and `uncordoned_verdict`.

The public API takes and returns owned values only; no pointers.
"""

from js_sched.input import serves
from .attempt import Attempt
from .fit import (
    Admitted,
    Charged,
    admitted,
    booked_with,
    charged,
    loads,
    pool_of,
    probe,
    scored,
    vm_within_flat_memory,
)
from .heads import (
    HeadCandidate,
    HeadHold,
    capable,
    head_candidates,
    hold_for_head_by_start,
    holdable,
    pool,
    reserve,
    roomy,
)
from .matches import Found, Matches, Memo
from .servable import (
    Fit,
    Passed,
    Placed,
    Servable,
    Verdict,
    avoided,
    charge_on,
    profile_on,
)
from .verdict import cordoned_could, uncordoned_verdict
