"""The server's store (docs/design/mojo-jobscheduler.md, steps J26 and J28): the
lane of one thread per session that every store call runs on (`js_store.lane`),
the open of the store the server's state is kept in (`js_store.server_store`),
the open of the job store over it (`js_store.job_open`) and the trim of its
change feed (`js_store.feed_trim`). Import from the modules."""
