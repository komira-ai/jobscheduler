# =============================================================================
# metrics_help.mojo: the HELP text of every family a scrape writes from the
# snapshot: the jobs, the hosts, the placement, the curve mode and the memory
# shadow.
#
# The text of each constant is the `help` the Rust code writes
# (crates/js-lease-server/src/metrics/{render,placement}.rs), copied byte for
# byte. The goldens (golden.prom and placement.prom of that directory) hold the
# line of the families they write; the curve and memory-shadow families are not
# in them, so tests/test_metrics_help_lines.mojo checks every HELP line of a
# scrape, at each curve mode, against the Rust text of the family of the same
# name (the golden's line, else the help the Rust source pairs with the name).
# A HELP line is written as it is, with no escape. The constant of a family is
# its name in capitals, with `_HELP`.
# =============================================================================

comptime JS_JOBS_HELP: StaticString = "Jobs in the job tables that have not ended, by state: queued, placed, starting or running."

comptime JS_QUEUE_OLDEST_AGE_SECONDS_HELP: StaticString = "How long the oldest queued job has waited since its submit; 0 with none queued."

comptime JS_QUEUE_OLDEST_AGE_SECONDS_MAX_HELP: StaticString = "The longest the oldest queued job had waited since its submit, of what each pass over the queued jobs found before placing since the last scrape and of this scrape's own reading; each scrape sets it back."

comptime JS_QUEUE_OLDEST_AGE_SECONDS_WHILE_FREE_CPU_HELP: StaticString = "The longest the oldest queued job had waited since its submit, of what the passes over the queued jobs found since the last scrape while an open host had CPU room for that job (on a host the placer books by curve, its sum fits the job's CPU curve from now, as a placement is tested; on any other, its booked CPU leaves the CPU the job asks for); 0 when none found such room. Each scrape sets it back."

comptime JS_CALLBACK_PENDING_HELP: StaticString = "Completion callbacks of ended jobs not yet delivered, abandoned or expired; one past its deadline counts until a try finds it expired."

comptime JS_HOST_ORPHANS_HELP: StaticString = "Jobs a host lists that the job store holds no record of (its orphans), by host, written only for a host that holds one. While it does, the host takes no new job: see docs/runbooks/orphan-jobs.md."

comptime JS_HOST_OLDEST_ORPHAN_AGE_SECONDS_HELP: StaticString = "How long the oldest orphan of a host has been listed, by the store's clock, by host, written only for a host that holds one."

comptime JS_HOST_CPU_BOOKED_MILLICORES_HELP: StaticString = "CPU booked on each host, in thousandths of a core: on a host the placer books by curve, its sum now (its jobs' CPU curves at their own ages, the scheduler's other leases and the correction of its reading), a host the last walk did not offer (cordoned, draining or held) among them; on any other, the flat bookings of its allocations."

comptime JS_HOST_CPU_FREE_MILLICORES_HELP: StaticString = "CPU free on each host, in thousandths of a core."

comptime JS_HOST_MEMORY_BOOKED_BYTES_HELP: StaticString = "Memory booked on each host: on a host whose memory the placer books by curve, its sum now (its jobs' memory curves at their own ages, the scheduler's other leases and the correction of its reading), a host the last walk did not offer (cordoned, draining or held) among them; on any other, the flat bookings of its allocations."

comptime JS_HOST_MEMORY_FREE_BYTES_HELP: StaticString = "Memory free on each host, of what it may book."

comptime JS_HOST_CPU_BOOKED_FLAT_MILLICORES_HELP: StaticString = "CPU booked on each host by the flat bookings of its allocations, in thousandths of a core, whatever the host is booked by."

comptime JS_HOST_MEMORY_BOOKED_FLAT_BYTES_HELP: StaticString = "Memory booked on each host by the flat bookings of its allocations, whatever the host is booked by."

comptime JS_HOST_CPU_BOOKED_MAX_MILLICORES_HELP: StaticString = "The largest total of each curve host's CPU sum over every offset ahead, as the last placement walk ended, in thousandths of a core; a host not booked by curve has no line."

comptime JS_HOST_MEMORY_BOOKED_MAX_BYTES_HELP: StaticString = "The largest total of each host's memory sum over every offset ahead, as the last placement walk ended; a host whose memory is not booked by curve has no line."

comptime JS_HOST_CPU_BOOKED_MAX_OFFSET_SECONDS_HELP: StaticString = "How far ahead, in seconds, the largest total of each curve host's CPU sum (js_host_cpu_booked_max_millicores) is first reached; a host not booked by curve has no line."

comptime JS_HOST_MEMORY_BOOKED_MAX_OFFSET_SECONDS_HELP: StaticString = "How far ahead, in seconds, the largest total of each host's memory sum (js_host_memory_booked_max_bytes) is first reached; a host whose memory is not booked by curve has no line."

comptime JS_HOST_WHOLE_MARK_HELP: StaticString = "1 for each host set aside whole, by its mark: reserved, held, draining or releasing."

comptime JS_PLACEMENT_ADMISSIONS_TOTAL_HELP: StaticString = "Leases the load predicate admitted."

comptime JS_PLACEMENT_ADMISSIONS_FALLBACK_TOTAL_HELP: StaticString = "Of the admissions, those on a host charged by prediction alone."

comptime JS_PLACEMENT_ADMISSIONS_COLD_TOTAL_HELP: StaticString = "Of the admissions, the cold ones."

comptime JS_PLACEMENT_SCORED_TOTAL_HELP: StaticString = "Placements chosen by the score among two or more hosts."

comptime JS_PLACEMENT_DECIDED_TOTAL_HELP: StaticString = "Of the scored placements, by the key that chose them: slack (key 1: a host predicted above its capacity, so the slack zone was used), distrusted (key 3: a distrusted host), concentrated (key 4: a host concentrated on the lease's key) or tie-break (the best two were equal in keys 1 to 5 and a tie-break decided). One placement can count under more than one key."

comptime JS_PLACEMENT_SCORE_EVALUATIONS_TOTAL_HELP: StaticString = "Slot-resource evaluations of the score: 64 for each host scored for each request. None for a host the predicate refused or that was excluded before it, and for a request with one host left."

comptime JS_LOAD_READINGS_TOTAL_HELP: StaticString = "Load readings of the hosts, by result: accepted, or dropped (out of order, a counter or the clock going back, or implausible)."

comptime JS_LOAD_FLOOR_WINDOWS_TOTAL_HELP: StaticString = "Accepted readings that gave a window: the windows in which the floor may bind."

comptime JS_LOAD_FLOOR_BINDS_TOTAL_HELP: StaticString = "Of those windows, those in which the floor on the demand was above the measurement."

comptime JS_HOST_CPU_CAPACITY_MILLICORES_HELP: StaticString = "The CPU the scheduler books on each host it has a worker for, in thousandths of a core."

comptime JS_HOST_MEMORY_CAPACITY_BYTES_HELP: StaticString = "The memory the scheduler books on each host it has a worker for: the host's memory cut to the share it may book (memory_schedulable_percent)."

comptime JS_HOST_CPU_MEASURED_MILLICORES_HELP: StaticString = "The cores demanded on each host over the last two windows (the larger), in thousandths of a core: its busy cores plus those times the share of the window in which a task waited for a CPU. No series before the host's first window."

comptime JS_HOST_MEMORY_WORKING_SET_BYTES_HELP: StaticString = "The working set of each host's newest reading, as the agent reported it. No series for a host with no reading."

comptime JS_HOST_CPU_PREDICTED_MILLICORES_HELP: StaticString = "The CPU predicted for the action leases of each host, in thousandths of a core."

comptime JS_HOST_CPU_UNCOVERED_MILLICORES_HELP: StaticString = "Of the CPU predicted on each host, what no reading has covered yet, in thousandths of a core."

comptime JS_HOST_MEMORY_PREDICTED_BYTES_HELP: StaticString = "The memory predicted for the action leases of each host."

comptime JS_HOST_MEMORY_UNCOVERED_BYTES_HELP: StaticString = "Of the memory predicted on each host, what no reading has covered yet."

comptime JS_HOST_LOAD_FALLBACK_HELP: StaticString = "1 for a host charged by prediction alone, with no usable measurement, and 0 for a host charged by its measurement."

comptime JS_HOST_CPU_PRESSURE_SOME_SECONDS_TOTAL_HELP: StaticString = "The time some task of each host waited for a CPU, from the host's /proc/pressure/cpu, in seconds, counted since the host booted. 0 when the agent does not measure it. No series for a host with no load reported."

comptime JS_HOST_ACTIONS_OOM_EVENTS_TOTAL_HELP: StaticString = "How many times the OOM killer ran for the limit of each host's actions control group, as of its newest reading (a kill at a lease's own limit is not counted). No series for a host that reported none."

comptime JS_HOST_SWAP_USED_BYTES_HELP: StaticString = "The swap in use on each host, from the host's /proc/meminfo (SwapTotal less SwapFree), in bytes, as of its newest reading. Swap is never room: nothing books it. No series for a host that reported none."

comptime JS_HOST_AGENT_INFO_HELP: StaticString = "The version of the agent program running on each host, from the hello of its session: one series of value 1 for each host, by host and version. No series for a host that reported none, and none for a lost host."

comptime JS_HOST_AGENT_START_SECONDS_HELP: StaticString = "When the agent program running on each host started, in seconds since the Unix epoch, as its hello reported it. No series for a host that reported none, and none for a lost host."

comptime JS_HOST_AGENT_RSS_BYTES_HELP: StaticString = "The resident memory of the agent program on each host, in bytes (VmRSS of its /proc/self/status), as of its newest reading. No series for a host that reported none, and none for a lost host."

comptime JS_HOSTS_KEPT_EMPTY_HELP: StaticString = "Live hosts with no mark that have nothing booked (no CPU and no memory) at the scrape: the hosts the packing keeps empty. A lost host and one waiting to say hello again are not counted."

comptime JS_RUN_CPU_MEAN_OVER_BOOKED_HELP: StaticString = "A successful run's mean CPU over its booked CPU: its CPU time over its wall time, over the cores it booked, for runs freed while the server was serving. Every such run counts by what it booked, cold and explicit bookings and runs held at a ceiling included. A run under a second, one that used no CPU time and one that booked none have none."

comptime JS_RUN_CPU_PEAK_OVER_MEAN_HELP: StaticString = "A successful run's CPU peak over its mean CPU: the most cores its group used over the agent's peak window (five seconds), over its mean. A run shorter than the window reports its mean as its peak, so it reads 1. A run with no reported peak or no mean has none."

comptime JS_RUN_MEMORY_PEAK_OVER_BOOKED_HELP: StaticString = "A successful run's peak memory over its booked memory: the peak of its non-file memory series when its host recorded a whole one, else its group's memory.peak (which counts page cache). A run with no measured peak or no booked memory has none."

comptime JS_RUN_MEMORY_KILLS_TOTAL_HELP: StaticString = "Runs freed while the server was serving that ended killed at their own memory limit."

comptime JS_CURVE_CHECKS_TOTAL_HELP: StaticString = "Runs freed while the server was serving, by the resource of the profile that checked them and the status of the check: learned, not-learned (the profile chose not to learn the run), no-series (the host recorded no series of the resource), partial (the series misses the start of the run), disagrees (the CPU series disagrees with the run's CPU time) or not-a-success (the run was no success, which the profile never checks)."

comptime JS_CURVE_OVERRUNS_TOTAL_HELP: StaticString = "Of the checked runs, those that overran the peak their class's profile predicted: the profile held enough runs to score a prediction and the run's peak was more than a quarter above it. Counted besides the run's status."

comptime JS_PROFILE_HELD_BYTES_HELP: StaticString = "The bytes the class profiles the placer learned hold in the server's memory."

comptime JS_PROFILE_BUDGET_BYTES_HELP: StaticString = "The most bytes the class profiles may hold: a quarter of the server's memory limit, read at its start (the lower of the lowest memory.max of its cgroups and the host's MemTotal). No sample when no limit could be read and the profiles are not bounded."

comptime JS_PROFILE_CLASSES_DROPPED_TOTAL_HELP: StaticString = "Classes whose profiles were let go, by reason: idle (released in the background once the profiles held more than nine tenths of the budget, the class whose last run ended earliest first, none whose last run ended within the history retention) or budget (evicted at the budget, the class whose last run ended earliest first). A class in use, one that a job queued, placed or running names (its own class, its target class, its target kind class or its kind), is never let go."

comptime JS_PROFILE_OVER_BUDGET_HELP: StaticString = "1 while the class profiles hold more than their budget, 0 otherwise: every class left is in use (a job queued, placed or running names it as its own class, its target class, its target kind class or its kind) and a class in use is never let go. No sample when the profiles are not bounded."

comptime JS_PROFILE_OVER_BUDGET_TOTAL_HELP: StaticString = "How many times the class profiles went over their budget with every class left in use (see js_profile_over_budget); each crossing is logged once. No sample when the profiles are not bounded."

comptime JS_MEMORY_REMAINING_MAX_PLACEMENTS_TOTAL_HELP: StaticString = "Placements of queued jobs by how the memory sum (each job its class's curve read at its own age, corrected by what its host reads, no margin) would have placed them (nothing is booked by this count): same, sooner (an earlier walk fitted a host the flat memory booking refused) or later (the job's curve did not fit the sum of the host it was placed on)."

comptime JS_MEMORY_REMAINING_MAX_SOONER_MILLISECONDS_TOTAL_HELP: StaticString = "The time, summed over the placements counted sooner by the memory sum, from the first walk at which it fitted a host the flat memory booking refused to the placement, in milliseconds."

comptime JS_HOST_MEMORY_MEASURED_BYTES_HELP: StaticString = "The memory each host's last reading showed in use (the whole host's non-file memory when its agent reports it), in bytes."

comptime JS_HOST_MEMORY_REMAINING_MAX_BYTES_HELP: StaticString = "The largest total of each host's memory sum (its jobs' curves, its other leases and the correction by what its reading showed), as the last placement walk ended, in bytes; a host with no fresh reading, or one refused for want of swap, has no line."

comptime JS_HOST_MEMORY_NO_SWAP_HELP: StaticString = "1 for each host the last placement walk refused every queued job for want of swap (memory-no-swap: its memory is judged by curve and its agent reports no swap behind its jobs), 0 for each other host the walk held to a memory capacity, and for each host it was not offered (cordoned, draining or held) whose memory a walk would judge by its sum; written under shadow and on only."

comptime JS_HOST_SUM_PREDICTION_ERROR_SIGNED_SUM_HELP: StaticString = "What each host's first reading at or after a moment (within 15 s of it) showed less what its sum predicted for the moment, summed over the pairs with its sign, in thousandths of a core for resource cpu and in bytes for memory. offset_seconds is how far ahead the prediction was made (0, 60, 300 or 900); definition is survivor (the sum placement reads, each point the mean over only the runs that reached it) or ended0 (the sum as placement once read it, a run that has ended counting 0). A placement on the host since the prediction drops it. Nothing is placed by it."

comptime JS_HOST_SUM_PREDICTION_ERROR_ABS_SUM_TOTAL_HELP: StaticString = "The distances between what each host's reading showed and what its sum predicted, summed over the pairs of js_host_sum_prediction_error_signed_sum without their sign, in the same units."

comptime JS_HOST_SUM_PREDICTIONS_TOTAL_HELP: StaticString = "The pairs of js_host_sum_prediction_error_signed_sum: predictions a reading met within 15 s of their moment."

comptime JS_CURVE_CLASSES_HELP: StaticString = "Job classes with a profile, by how they are booked: curve (a CPU run kept, booked by their CPU curve under `on`) or flat (no CPU run kept, booked their flat number)."

comptime JS_CURVE_CLASS_CHECKS_HELP: StaticString = "Job classes with a profile that pass each of the four checks of their CPU curve (scored, shaped, calibrated, usable) and all four (all); the checks measure the curves and gate none."

comptime JS_MEMORY_CURVE_CLASSES_HELP: StaticString = "Job classes with a profile, by whether their memory profile has kept a run: curve (charged their memory curve at their age on the memory curve hosts under `on`) or flat (none kept, charged their flat memory booking)."

comptime JS_MEMORY_CURVE_CLASS_CHECKS_HELP: StaticString = "Job classes with a profile that pass each of the six checks of their memory curve (scored, shaped, held_out, exact_peak, series_whole, spread) and all six with the kill window (all); the checks measure the curves and gate none."

comptime JS_HOST_CPU_BOOKED_PEAK_MILLICORES_HELP: StaticString = "The largest total of each curve host's CPU sum (its jobs' curves at their own ages and the reading's correction) at the last placement pass, in thousandths of a core: the figure of js_host_cpu_booked_max_millicores."

comptime JS_HOST_CPU_TERMS_MILLICORES_HELP: StaticString = "What each curve host's running jobs' CPU terms added up to as the last placement walk began, in thousandths of a core, each term held to the host's cores, before what the scheduler holds beyond the jobs and the reading's correction: by source, the history each job is read from (class, its own class's curve; target, its target class's, its sibling actions'; kind, its kind's; flat, its flat figure for 62 s; named, its flat booking for its life), offset_seconds ahead (0 or 60). A source no job is read from has no line; under `shadow` no host has one."
