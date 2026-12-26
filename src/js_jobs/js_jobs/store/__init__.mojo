"""The job store of `js_jobs`: `JobStore` over a state store, one module per file of the Rust `store/` directory.

`core` holds the shared machinery every operation works on (`_Core`, the state its guarded views share, the constants);
`_io` holds every call of the state store with the `StoreError` turned into a `JobStoreError`, and the counted writes of the
job tables. Each topic module (`attempts`, `callbacks`, ...) ports one Rust file as free functions over a `_Core`, and
`job_store` forwards the public methods of `JobStore` to them.
"""
