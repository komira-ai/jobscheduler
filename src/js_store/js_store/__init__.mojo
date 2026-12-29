"""The server's store lane (docs/design/mojo-jobscheduler.md, step J26): one
thread per session of the store, made at start, that every store call runs on.
Import from the module, `js_store.lane`."""
