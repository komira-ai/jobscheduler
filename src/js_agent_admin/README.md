# js_agent_admin

The host agent's operator verbs, in Mojo: the port of `js-agent cordon` and `js-agent clear-taint` of
`crates/js-agent` (step J21 of `docs/design/mojo-jobscheduler.md`). The examples below are built and run as tests with
the package.

`js-agent cordon` keeps new leases off the host for a window and then lets them back. It cordons the host on the
lease server as a named holder, renews the cordon every third of `--lease-secs`, reads the host until it says
`idle`, and lifts the cordon at the end. The verb presents the host's own certificate and key (`--host-cert` and
`--host-key`, or the ones the agent's `--flags-file` names), and says one line per state change on standard output.
Its modules are `own_host` (the lease server's own-host routes and their client), `cordon_args` (the command line
and where it connects), `cordon_hold` (the window), `cordon` (the verb) and `hold_cordon` (the cordon of a held
host, which the agent's loop keeps while its hold file is there). `fake` is the lease server, the clock and the
machine of the tests. The reference page is `docs/runbooks/cordon-a-node.md`.

`js-agent clear-taint` clears the taint marker of the agent's state root, for an operator who has dealt with its
cause. It stops the agent's unit, checks no lease runs, keeps what the taint holds and records who cleared it and
why. Its modules are `clear_taint` (the verb) and `clear_keep` (what it keeps and records). The reference page is
`docs/runbooks/clear-a-taint.md`.

A length of time is terms of a number and a unit (`s`, `m`, `h`, `d`):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_agent_admin.cordon_args import parse_window

assert_equal(parse_window("1h30m"), UInt64(5400))
assert_equal(parse_window("2d"), UInt64(172800))
```
