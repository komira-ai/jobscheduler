"""`js_jobs.codec`: the bytes of the job, allocation, mark, taint, node, dispatch and callback rows, the port of
`js_jobs::codec` (crates/js-jobs/src/codec.rs and its `*_fields` modules). `error` holds `DecodeError`; `core` holds the
row frame (`FORMAT`, `Writer`, `Fields`, `Carried`) and the readers of the value types. The modules are reached by their
path.
"""
