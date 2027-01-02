"""The job service, in Mojo (docs/design/mojo-jobscheduler.md, step J28): the port
of crates/js-lease-server/src/job_api, the service of `jobscheduler.v1.JobService`
over the job tables of js_jobs.

The modules: `status` (`CallStatus`, what a refused call raises), `caller`
(`Caller`, the gates `admitted`, `operator` and `writer`, `bearer` and
`identify`), `validate`, `rootfs` and `callback_check` (the checks of a submitted
job), `view` and `statuses` (the proto view of a job record), `gate` (the places of
the calls on the job tables), `tables` (the reads and writes of the job tables
behind it), `submit`, `read` and `cancel` (the call groups; the fleet calls are in `service`), `service`
(`JobService`, the 14 calls and `dispatch` by path), `dispatch` (the path of a call
and its message's bytes), `bearer` (`Bearer`, the check of the `authorization`
header as a komira `http_server` middleware, and `caller_of`), `grpc` (`JobGrpc`, komira's
`GrpcDispatch` over a service, with the same check on the `authorization` metadata) and `log` (the line
each call writes). Import from the modules."""
