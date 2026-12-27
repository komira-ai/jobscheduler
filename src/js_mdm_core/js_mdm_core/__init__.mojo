"""`js_mdm_core`: the settings, units, profiles and pins of the MDM kit of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md,
step J33).

The port of the Rust crate `js-mdm-core` (crates/js-mdm-core). Pure: no clock, no sleep, no socket, no file, no hashed
collection, no pointer in a public signature; every function is settings text in, bytes out. A refusal that Rust returns in
an `Err` is a typed error, raised.
"""
