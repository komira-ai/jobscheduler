# Using jobscheduler's tools

These tools call jobscheduler's job service, which places jobs on hosts by their CPU and memory, through `js`, its command
line, with the address and the client token file the server was started with. Each tool is one method of
`jobscheduler.v1.JobService`, named `job_service_<method>`; its arguments are that method's request as a JSON object in proto3
JSON (a field by its JSON name, a 64-bit integer as a string of digits, an enum by its value's name), checked against the tool's
input schema before anything runs.

- A read tool changes nothing. Start from one: `job_service_list_jobs` with `{}` lists the jobs, and with
  `{"states":["JOB_STATE_QUEUED"]}` only the queued ones; `job_service_get_job` with `{"jobId":"<id>"}` reads one job: its
  state, its host once placed, and why it still waits; `job_service_get_result` reads an ended job's exit and output tails;
  `job_service_list_hosts`, `job_service_list_pools`, `job_service_list_providers` and `job_service_get_usage` tell the rest.
- A write tool (cancelling a job, cordoning or uncordoning a host) changes the cluster, and is listed only when the server was
  started with `--allow-writes`. Before you call one, say what it will change and ask the person you work for.
- A result is the job service's answer as JSON, in `structuredContent`. A failed call is one fixed sentence with `js`'s exit
  status: 1, the job service could not be reached, or the request was not sent; 2, the request was wrong, so check the arguments
  against the input schema; 3, the job service refused the call (an unknown job, or one the client may not touch); 4, the job
  service found the request invalid; 9, the request was sent and no answer was read, so it may have taken effect. Do not repeat a
  call that failed with the same arguments without saying why.
- A call that ran past its time limit, was ended by a signal, or exited 9 may have taken effect: read the state before you call
  again.
- There is no tool to wait: to follow a job, call `job_service_get_job` again later.
- No tool submits a job, reads a job's log stream, clears a host's taint or retires a host: a person does those with `js` in a
  terminal.
