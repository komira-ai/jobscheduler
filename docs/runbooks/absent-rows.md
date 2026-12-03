# Most hosts have no node row: the brake on mass absence

The job pass ends the jobs of a host that holds a live allocation and has no `node/<host>` row in
the store: only the scaler's removal of a host whose machine the cloud confirmed gone deletes such a
row (docs/design/multi-instance.md, G6). When more than one host, and more than half of the hosts
that hold a live allocation, have no row in the same pass, that is not hosts going away: a hello
rewrites a row in place, and the only deletes are a forget of a host that holds nothing, a retire,
and that removal. The store is wrong instead: a table restored from a backup that holds the
allocation rows but not the node rows, a migration that moved one row family and not the other, a
mistake made by hand. The pass then ends no job for absence until the rows come back or you settle a
host by name. This page says what you see and what to do.

## What you see

- One error line from the server at each job pass while the brake holds:

  ```text
  ERROR js_lease_server::job_loss: most hosts that hold allocations have no node row: the store's rows are wrong, not the hosts, so no job is ended for absence; settle a host that is gone with POST /v1/hosts/{host}/absent/settle absent=6 holding=10 hosts=["host-0", "host-1", "host-2", "host-3", "host-4", "host-5"]
  ```

  `absent` is the hosts read with no row, `holding` the hosts that hold a live allocation, and `hosts`
  the hosts held, by id.
- On `/metrics` (`--metrics-listen`):
  - `js_absent_brake_passes_total`, a counter of the job passes the brake held;
  - `js_absent_brake_hosts`, a gauge of the hosts the brake held at this server's last job pass, 0
    while it does not hold.

  With more than one server, only the server that claims a period runs that period's pass, and the
  gauge of a server shows the last pass it ran. Alert on the counter summed over the servers, for
  example `sum(increase(js_absent_brake_passes_total[10m])) > 0`, and read the gauge of the server
  whose counter moved for the count of hosts.
- The held hosts' jobs keep their state (`placed`, `starting` or `running`), and their allocations
  stay booked, so `GetJob` and `js host list` show them as before. No clock ends them.

## The rule, and small farms

The brake holds when at least two hosts read absent and they are more than half of the hosts that
hold a live allocation. Hosts whose row could not be read count among the hosts, not among the
absent ones.

- A farm of one host is never held: one absent host is always settled, as before.
- Of two hosts, one absent is settled; both absent at once are held.
- Of ten hosts, five absent are settled; six are held.

Hosts that hold nothing are not counted: a host with no allocation has nothing to end.

## What to do

### 1. Find out why the rows are missing

Look at what changed in the store: a restore, a migration, a copy, a change made by hand. If the
rows were lost and the hosts are still there, they write their rows again on their own: a running
agent's next heartbeat finds no session in the store, is refused 409 `unknown-host`, and the agent
says hello again at once, which writes its host's row. The host's first listing after that hello
judges its jobs, as after any new hello. The brake releases by itself at the first pass after
enough rows came back that the rule no longer holds; the hosts still absent then are settled by
that pass. Nothing more is needed. A held host whose row does not come back within a few
heartbeats has no running agent that reaches the server.

### 2. Settle a host you know is gone

When a held host is really gone (its machine no longer exists, or you have taken it out for good)
and its jobs should end now, settle it by name with the client token (the server's
`--token-file`):

```text
curl -sS -X POST \
  -H "Authorization: Bearer $(cat <client token file>)" \
  https://<server>/v1/hosts/<host>/absent/settle
```

The server settles that host at once, as the job pass settles an absent host: each of its jobs is
lost, or queued for its next attempt when its retry policy leaves one, and its allocation is freed.
Each commit checks that the host still has no row. The other held hosts are left as they are.

| answer | meaning |
|---|---|
| 200 `{"host": "<host>", "lost": ["<job>", ...]}` | the host had no row; these of its jobs were lost (a job queued for its next attempt is not listed) |
| 404 `{"error": "nothing-held"}` | the host has no row and holds nothing: settled already, or a name that is no host's |
| 409 `{"error": "host-present"}` | the host has a row: it is not absent, and nothing was written |
| 409 `{"error": "row-moved"}` | the host said hello during the settlement; what was settled before stays, and its first listing judges the rest |
| 400 `{"error": "bad-request", ...}` | the name is no host id |
| 401 | no client token, or the wrong one |
| 503 `{"error": "state-write-failed"}` | the store failed; ask again, and the rest is settled |

The route is served only by a server that holds the job tables. Asking for a host while the brake
does not hold settles it the same way; the next job pass would have settled it anyway.

### 3. Check the brake released

Once the rows are back, or the hosts that are gone are settled, the next pass logs no error line and
`js_absent_brake_hosts` reads 0 on the server that ran it.
