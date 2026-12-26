# =============================================================================
# tags.mojo: the tags of a job row and of an allocation row.
#
# The port of the `job_tag` and `alloc_tag` modules of crates/js-jobs/src/codec.rs.
# The constants live in this module, which imports nothing, so the `*_fields`
# modules (which `job_row` and `alloc_row` import) can name them without an
# import cycle; `job_row` and `alloc_row` import them again for callers that
# follow the layout of the Rust crate.
#
# Whole-host tags 45, 46, 59 and 63 are in `whole_fields`, isolation tag 47 in
# `host_fields`, queue tags 48 to 53 in `queue_fields`, 54 to 58 in
# `rootfs_fields`, the history key 66 in `key_fields`, the callback 68 in
# `callback_fields`, the retry policy 67 and the attempts 69 to 73 in
# `attempt_fields`, the usage's CPU tags 60 to 62, the series 64 and 65 and the
# usage's swap peak 74 and open-file peak 85 in `result_fields`, the lost cause
# 75 in `lost_fields`, the memory after a kill at the job's own limit 77 in
# `memory_retry_fields`, the class 81 in `class_fields`, the VM 83 in
# `vm_fields`, the open files asked for 84 in `booked_fields`. The tags of an
# allocation row 14 to 17 are in `whole_fields`, the open files booked 18 in
# `booked_fields`.
#
# Differences from the Rust code:
# - Rust's `job_tag::ID` is `JOB_ID` here and `alloc_tag::JOB` is `ALLOC_JOB`:
#   Mojo has no module nested in a file.
# =============================================================================

# ---- the tags of a job row ----------------------------------------------

# The job's id (text).
comptime JOB_ID: UInt16 = 1

# The image, `name@digest` (text).
comptime JOB_IMAGE: UInt16 = 2

# The command (list of text).
comptime JOB_COMMAND: UInt16 = 3

# The arguments (list of text).
comptime JOB_ARGS: UInt16 = 4

# The environment (map of text).
comptime JOB_ENV: UInt16 = 5

# Present (empty) when the job needs the whole host.
comptime JOB_WHOLE_HOST: UInt16 = 6

# Thousandths of a CPU (u64).
comptime JOB_CPU_MILLIS: UInt16 = 7

# Bytes of memory (u64).
comptime JOB_MEMORY_BYTES: UInt16 = 8

# Accelerators (u64).
comptime JOB_GPUS: UInt16 = 9

# The accelerators' class (text).
comptime JOB_GPU_CLASS: UInt16 = 10

# Bytes of disk (u64).
comptime JOB_DISK_BYTES: UInt16 = 11

# The operating system (text).
comptime JOB_OS: UInt16 = 12

# The CPU architecture (text).
comptime JOB_ARCH: UInt16 = 13

# The execution mode (u8).
comptime JOB_EXEC: UInt16 = 14

# Further capabilities (map of text).
comptime JOB_CAPABILITIES: UInt16 = 15

# The wall limit in seconds (u64).
comptime JOB_WALL_LIMIT_SECS: UInt16 = 16

# The network policy (u8).
comptime JOB_NETWORK: UInt16 = 17

# The declared ports (u16 host and u16 container per port).
comptime JOB_PORTS: UInt16 = 18

# The files' contents (map of text to bytes), while the job is live. A row holds this
# or `FILE_DIGESTS`, never both with a file in each.
comptime JOB_FILES: UInt16 = 19

# The labels (map of text).
comptime JOB_LABELS: UInt16 = 20

# The priority (i32).
comptime JOB_PRIORITY: UInt16 = 21

# The state (u8).
comptime JOB_STATE: UInt16 = 22

# When it was recorded (time).
comptime JOB_SUBMITTED_AT: UInt16 = 23

# When it was placed (time).
comptime JOB_PLACED_AT: UInt16 = 24

# When it began running (time).
comptime JOB_STARTED_AT: UInt16 = 25

# When it ended (time).
comptime JOB_ENDED_AT: UInt16 = 26

# The host (text).
comptime JOB_HOST: UInt16 = 27

# Whether a cancel was asked for (u8, 0 or 1).
comptime JOB_CANCEL_REQUESTED: UInt16 = 28

# When the cancel was asked for (time).
comptime JOB_CANCEL_REQUESTED_AT: UInt16 = 29

# When the record may be deleted (time).
comptime JOB_RETENTION_ENDS: UInt16 = 30

# Why the job ended, when it has a result (u8). A row without it has no result, and
# the tags up to `RESULT_USAGE`, `RESULT_LOGS` and 60 and 61 are read only beside it.
comptime JOB_RESULT_REASON: UInt16 = 31

# The exit code (i32).
comptime JOB_RESULT_EXIT_CODE: UInt16 = 32

# The tail of standard output (text).
comptime JOB_RESULT_STDOUT: UInt16 = 33

# The tail of standard error (text).
comptime JOB_RESULT_STDERR: UInt16 = 34

# Whether the job wrote more than the tails hold (u8, 0 or 1).
comptime JOB_RESULT_TRUNCATED: UInt16 = 35

# When the job was queued, as the result reports it (time).
comptime JOB_RESULT_QUEUED_AT: UInt16 = 36

# When it was placed, as the result reports it (time).
comptime JOB_RESULT_PLACED_AT: UInt16 = 37

# When it began running, as the result reports it (time).
comptime JOB_RESULT_STARTED_AT: UInt16 = 38

# When it ended, as the result reports it (time).
comptime JOB_RESULT_ENDED_AT: UInt16 = 39

# What it used: the CPU time (time) and then the peak memory in bytes (u64).
comptime JOB_RESULT_USAGE: UInt16 = 40

# The earliest instant a time limit may end the job (time).
comptime JOB_DEADLINE_FLOOR: UInt16 = 41

# The name of the client that submitted the job (text).
comptime JOB_CLIENT: UInt16 = 42

# The lengths of its output streams: standard output's bytes, standard error's, then the
# bytes each dropped (four u64).
comptime JOB_RESULT_LOGS: UInt16 = 43

# The SHA-256 of each file's contents (map of text to 32 bytes), once the job has ended:
# in place of `FILES`, so a row with it holds no contents. A row a build before this
# field rewrote holds it beside an empty `FILES`.
comptime JOB_FILE_DIGESTS: UInt16 = 44


# ---- the tags of an allocation row -------------------------------------

# The job (text).
comptime ALLOC_JOB: UInt16 = 1

# The allocation id (16 bytes).
comptime ALLOC_ALLOCATION_ID: UInt16 = 2

# The host (text).
comptime ALLOC_HOST: UInt16 = 3

# Present (empty) when it books the whole host.
comptime ALLOC_WHOLE_HOST: UInt16 = 4

# Thousandths of a CPU (u64).
comptime ALLOC_CPU_MILLIS: UInt16 = 5

# Bytes of memory (u64).
comptime ALLOC_MEMORY_BYTES: UInt16 = 6

# Bytes of disk (u64).
comptime ALLOC_DISK_BYTES: UInt16 = 7

# Accelerators (u64).
comptime ALLOC_ACCELERATORS: UInt16 = 8

# The step (u8).
comptime ALLOC_STEP: UInt16 = 9

# When it was made (time).
comptime ALLOC_CREATED_AT: UInt16 = 10

# When it was freed (time).
comptime ALLOC_FREED_AT: UInt16 = 11

# Why it was freed (u8).
comptime ALLOC_END_REASON: UInt16 = 12

# The host ports it holds (2 bytes each, ascending, each once); absent when it holds none.
comptime ALLOC_HOST_PORTS: UInt16 = 13
