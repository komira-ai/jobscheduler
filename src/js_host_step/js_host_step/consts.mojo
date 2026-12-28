# =============================================================================
# consts.mojo: the words a plan prints and the programs it runs.
#
# The port of the constants of `crates/js-host-step/src/lib.rs`.
# =============================================================================

comptime DRY_RUN_NOTE: String = "dry run: nothing changed; re-run with --apply to carry it out"
"""Printed after a dry run."""

comptime NOTHING_TO_DO: String = "nothing to do"
"""Printed when the host already is as asked."""

comptime SYSTEMCTL: String = "/usr/bin/systemctl"
"""The unit manager's client."""

comptime GETENT: String = "/usr/bin/getent"
"""The account database lookup."""

comptime RUNUSER: String = "/usr/sbin/runuser"
"""Runs a program as another user."""

comptime USERADD: String = "/usr/sbin/useradd"
"""Creates a user."""
