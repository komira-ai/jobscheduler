//! What a failed run says of the machine under it: how long the driver's own cgroup, which holds
//! the server and its Postgres, was stalled waiting for memory while the scenario ran, read from
//! the kernel's pressure stall information (`memory.pressure`) and the cgroup's `memory.events`
//! at the start and at the failure, and the last lines of a log.
//!
//! A server and a store that both stop answering for seconds at once, with no error of their own,
//! are as often a host that stalled them as a fault of theirs; these lines tell the two apart in
//! the failure message, without a look at the host afterwards.

/// One reading of a cgroup's memory: the time its tasks stalled waiting for memory, and the
/// events of its memory limit, each counted since the cgroup was made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Memory {
    /// Microseconds in which at least one of its tasks waited for memory (`some total=`).
    pub some_micros: u64,
    /// Microseconds in which every one of its runnable tasks waited for memory at once
    /// (`full total=`): time in which nothing in it ran.
    pub full_micros: u64,
    /// The times its usage met its `memory.max` and the kernel reclaimed (`max`).
    pub max_events: u64,
    /// The processes the kernel's out-of-memory killer killed in it (`oom_kill`).
    pub oom_kills: u64,
}

impl Memory {
    /// The reading of the texts of a cgroup's `memory.pressure` and `memory.events` files, or
    /// `None` when either lacks a line the reading needs or a count that is not a number.
    #[must_use]
    pub fn parse(pressure: &str, events: &str) -> Option<Memory> {
        Some(Memory {
            some_micros: total(pressure, "some")?,
            full_micros: total(pressure, "full")?,
            max_events: event(events, "max")?,
            oom_kills: event(events, "oom_kill")?,
        })
    }

    /// One line saying what changed from `start` to this reading. A count that went down (a
    /// reading of another cgroup) is reported as no change.
    #[must_use]
    pub fn since(&self, start: &Memory) -> String {
        let some = self.some_micros.saturating_sub(start.some_micros) / 1000;
        let full = self.full_micros.saturating_sub(start.full_micros) / 1000;
        let max = self.max_events.saturating_sub(start.max_events);
        let killed = self.oom_kills.saturating_sub(start.oom_kills);
        format!(
            "while the scenario ran, the driver's cgroup (the server and its Postgres) waited for memory for {some} ms, all of it at once for {full} ms; it met its memory.max {max} times and had {killed} processes killed out of memory"
        )
    }
}

/// The last `lines` lines of `text`, joined by newlines.
#[must_use]
pub fn tail(text: &str, lines: usize) -> String {
    let last: Vec<&str> = text.lines().rev().take(lines).collect();
    last.into_iter().rev().collect::<Vec<_>>().join("\n")
}

/// The `total=` count of the pressure line `kind` (`some` or `full`) of `text`.
fn total(text: &str, kind: &str) -> Option<u64> {
    let line = text
        .lines()
        .find(|line| line.split_whitespace().next() == Some(kind))?;
    line.split_whitespace()
        .find_map(|field| field.strip_prefix("total="))?
        .parse()
        .ok()
}

/// The count of the event `name` in `text` (`memory.events`: one `name count` per line).
fn event(text: &str, name: &str) -> Option<u64> {
    text.lines().find_map(|line| {
        let mut fields = line.split_whitespace();
        match fields.next() == Some(name) {
            true => fields.next()?.parse().ok(),
            false => None,
        }
    })
}
