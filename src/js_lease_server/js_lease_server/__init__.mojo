"""The program `js-lease-server` in Mojo (docs/design/mojo-jobscheduler.md,
steps J32 and J32a): its command line, its refusals by name, the readiness,
health and metrics routes, the signals, the update-hook verb and, with the job
service, the whole server over the job tables (`jobs`, `running`); and
`main_program`, which `main.mojo` forwards to. Import from the modules; the
README's table lists them."""

from .program import SystemHook, UpdateHook, main_program, program_args, run_with
