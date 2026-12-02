# Why the Linux hosts read a load of 1.5x to 2.6x their cores while booked CPU stays below them (2026-12-02, 03:30-05:37 UTC)

Status: investigation record. It states what was measured and what it shows. It changes nothing on the farm and
decides nothing; the open questions are in section 6.

## The short answer

On 2026-12-02 the five 88-core Linux hosts read a one-minute load average of 1.5x to 2.6x their cores and a CPU
pressure (`/proc/pressure/cpu`, `some`, over 60 s) of up to 31%, while the CPU the job service booked on them stayed
below their cores. The jobs did not use more CPU than they were charged:

1. **No class is under-booked in aggregate, flat or curve.** Every job placed in the window was placed by the
   curve rule (`--placement-curves on`): 9,376 of 9,780 bookings ended since 03:30 booked their class's curve, 359
   their kind's, and 45 a flat number. Over the busy hour the jobs' own cgroups used 0.86 of the CPU their curves
   predicted at their ages (section 3), and 0.70 to 0.99 on every host in every five minutes (section 2).
2. **The CPU itself was not over the cores, minute by minute.** On the most loaded host the busy cores of
   `/proc/stat` were 59 to 79 of 88 in the busy minutes (section 4). The job service's own reading of demand (busy
   cores plus busy cores times the pressure share, `NodeLoad::demand_millicores_since`) crossed the limit of 96.8
   cores in one minute of 29. Placement counts the larger of a host's last two readings against that limit, with
   the job to place added, so a host that reads over it takes no job.
3. **The load average counts some 45 to 60 tasks that neither run nor wait for a CPU.** With 3 to 9 cores busy and
   a pressure of 0% to 1%, the same host read a load of 50 to 66, and 18 to 40 cores' worth of time in I/O wait
   (MEASURED). Which tasks they are was not read (section 6); INFERRED: tasks asleep on disk I/O, which the I/O wait
   shows, and on requests to the FUSE file system the jobs read their inputs through, which count in the load
   without showing as I/O wait. Load divided by cores is not a measure of CPU demand on these hosts.
4. **The pressure comes from bursts shorter than a curve slot can hold.** Within a run, a Mojo compile's CPU
   moves between 1 and 30 or more cores from second to second, at ages that differ from run to run. A curve books
   at each 2-second slot the decayed mean of the kept runs that reached it (`Curve::of`), so 45% of the CPU the
   jobs used fell in seconds above their own curve and the rest below it. Over the farm's busy hour the two net to
   0.86 of the prediction (section 3), but the seconds in which several compiles burst together show as pressure.
   In up to 5% of the seconds of a busy five minutes the jobs' measured CPU summed to more than the host's cores
   (section 2).

## 1. Sources

Everything was read, nothing changed. Times are UTC on 2026-12-02.

| source | what was read | grain |
|---|---|---|
| the job service's usage records (`GET /v1/usage`) | every booking that ended on the five hosts from 03:30 to 05:31 (9,780): its flat booking, the placer's prediction (`prediction.cpu`: basis and the 65-slot curve the job was booked by), the CPU its cgroup used (`used.cpu_usec`) and its CPU series (`cpu_series`, sixteenths of a core per bin) | 1 s |
| the job service's host list | each host's bookings, every 20 s from 04:57 to 05:37 | 20 s |
| the most loaded host's `/proc/stat` `cpu` line, `/proc/loadavg` and `/proc/pressure/cpu` | read every minute from 05:02 to 05:31 | 1 min |
| the storage service's `process_cpu_seconds_total` on the same host | two reads 40 s apart at 05:05 | 40 s |
| an operator's series of each host's booked CPU, load and pressure | every 5 min | 5 min |

A job's series is aligned at the start the server recorded for it (`started_at_ms`). Its predicted CPU at age `a`
seconds is slot `a / 2` of the curve it was placed by (the last slot from 128 s on). That approximates the charge
the placer gives a running job of that age at the slot of now (`Curve::charge` with `k = 0`): it leaves out that the
class may have refined its curve since, and that `charge` books the flat number when no kept run reached the job's
age, where the placed curve holds the flat number at such a slot already.

## 2. Per host: what the jobs used against what was predicted at their ages

Five-minute means of the per-second sums over each host's jobs, in cores. "used > 88" is the share of seconds in
which the jobs' measured CPU summed to more than the host's 88 cores (some of it is the series' one-second
smoothing; it cannot exceed the cores in fact).

| time | host | used | predicted | flat booked | used / predicted | used > 88 |
|---|---|---|---|---|---|---|
| 04:20 | A | 56.1 | 61.2 | 53.2 | 0.92 | 0.0% |
| 04:35 | B | 64.9 | 79.3 | 82.2 | 0.82 | 3.3% |
| 04:40 | C | 52.5 | 73.9 | 72.5 | 0.71 | 0.7% |
| 04:25 | D | 66.6 | 70.6 | 64.5 | 0.94 | 1.0% |
| 04:25 | E | 66.6 | 67.2 | 63.6 | 0.99 | 4.7% |
| 04:45 | E | 49.8 | 63.1 | 63.5 | 0.79 | 4.7% |
| 04:55 | E | 51.2 | 72.9 | 71.0 | 0.70 | 0.0% |

Every host's every five minutes from 04:15 to 05:05 reads 0.70 to 0.99; the rows above are a selection, one or
more per host.

## 3. Per class: the most loaded host at its highest load, and the farm over the hour

Host E at 04:46:59, when an operator's series read 31 jobs, 66.5 cores booked, a load of 225.8 and a pressure of 30.7%.
"Used now" is the mean over the 10 seconds around that time.

| kind | jobs | flat booked | predicted now | used now | basis |
|---|---|---|---|---|---|
| `mojo_compile` | 19 | 54.8 | 52.4 | 75.7 | class curve, 19 |
| `busybox` | 12 | 11.8 | 3.0 | 0.0 | class curve, 12 |

At 04:41:54 the same host's 18 Mojo compiles were predicted 49.4 cores and used 71.4; at 04:52:06, 20 were
predicted 74.3 and used 79.5. In each moment the excess is a few compiles in a burst: at 04:46:59 one `relay`
compile predicted 0.5 cores used 12.4, one `aws_core` compile predicted 1.0 used 8.1, one `sdk_exec` compile
predicted 4.4 used 18.1. Five minutes either side, the same jobs were below their curves.

The five hosts from 04:15 to 05:15, by kind (the busiest ten of them; core-seconds):

| kind | runs | used | predicted | used / predicted | used above the job's curve |
|---|---|---|---|---|---|
| `mojo_compile` | 3,006 | 779,502 | 896,691 | 0.87 | 359,445 |
| `busybox` | 1,447 | 17,903 | 25,804 | 0.69 | 6,169 |
| `rustc_launch` | 827 | 12,656 | 17,883 | 0.71 | 5,538 |
| `gate` | 745 | 7,858 | 13,170 | 0.60 | 2,991 |
| `check` | 611 | 5,699 | 7,983 | 0.71 | 2,408 |
| `cov_run` | 65 | 4,651 | 5,251 | 0.89 | 110 |
| `node_act` | 168 | 4,189 | 4,848 | 0.86 | 1,792 |
| `cov_branch` | 29 | 3,251 | 3,379 | 0.96 | 222 |
| `zig_launch` | 138 | 2,598 | 3,141 | 0.83 | 497 |
| `readme_e2e` | 17 | 2,450 | 3,137 | 0.78 | 872 |
| all | | 843,791 | 986,646 | 0.86 | 381,131 |

No kind is used above its prediction over the hour; the Mojo compiles carry 92% of the CPU.

## 4. The most loaded host, minute by minute

From `/proc/stat` (busy: user, nice, system, irq, softirq and steal; I/O wait apart), `/proc/loadavg` and the
pressure total. "Demand" is the job service's reading of the same minute: busy times one plus the pressure share.

| minute | busy cores | I/O wait (cores) | load (1 min) | pressure some | demand |
|---|---|---|---|---|---|
| 05:03 | 70.0 | 0.2 | 156.1 | 24% | 86.5 |
| 05:07 | 78.5 | 0.4 | 142.7 | 30% | 102.3 |
| 05:12 | 64.5 | 6.4 | 142.9 | 30% | 84.2 |
| 05:16 | 64.8 | 3.7 | 132.1 | 28% | 83.0 |
| 05:19 | 8.8 | 17.9 | 50.5 | 1% | 8.9 |
| 05:22 | 5.9 | 39.7 | 65.7 | 0% | 6.0 |
| 05:23 | 2.8 | 27.8 | 52.0 | 0% | 2.8 |
| 05:29 | 59.9 | 14.2 | 142.8 | 14% | 68.1 |
| 05:31 | 62.9 | 6.5 | 121.7 | 11% | 69.6 |

Over the 29 minutes, busy cores were 2.8 to 78.5 and the demand reading 2.8 to 102.3; the load never fell below 50
while the host was almost idle. The storage service used 7.4 cores at 05:05 (its process CPU over 40 s), which the
busy cores count and the jobs' cgroups do not.

## 5. What this rules out

- **Flat classes.** 45 of the 9,780 bookings ended from 03:30 to 05:31 were not booked by a curve; those running in
  the busy hour (04:15 to 05:15) used 24 of its 843,791 core-seconds.
- **Curves that under-charge in level.** Used over predicted is below 1 for every kind and every host-five-minutes.
- **The live reading not holding placement back.** The reading crossed the limit in one minute of 29; in the others
  it read 3 to 87 cores of demand on 88 cores, where placing more is the design.
- **A test of the form "a host whose load exceeds its cores is refused until it falls".** At 05:27 the host read a
  load of 108.8 on 50.1 busy cores and 7% pressure; such a rule would have held 38 idle cores on I/O sleepers.

## 6. Open questions

1. **Is 20% to 30% CPU pressure in the busy minutes within "never overcommits"?** The rule admits until busy cores
   times one plus the pressure share reach `cores x (1 + s_cpu)`; at the default slack of 1.1 that is reached at
   about 75 busy cores and 30% pressure (the job to place, and the larger of two readings, aside), which is what the
   busy minutes show. A lower `--cpu-slack` is the setting
   that moves it (`docs/design/configuration.md`); nothing in the charging would.
2. **Which sleepers make the load.** The I/O wait says disk I/O; requests to the FUSE file system would show in the
   load and not in the I/O wait. A per-task state count on a host (a root-free read of `/proc/*/task/*/stat`) would
   split them; it was not taken here.
3. **The series for the load ratio.** An operator's series divides the load by the cores. The busy cores of
   `/proc/stat` and the pressure, or the job service's demand reading, measure CPU demand; the load does not.
