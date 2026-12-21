//! A host's swap in use in its memory sum, under `--placement-curves on` on a host judged by the
//! memory sum (`memory_room`, `docs/design/memory-host-charge.md`): what its jobs pushed out to
//! swap is still held, so the host term reads the reading's non-file memory and the host's swap in
//! use together (for an agent that does not send the actions group's own figure), and a queued job
//! fits only beside both.
//!
//! The rig is `memory_room_tests`'s: host `a` held to 20 GiB, one job of `compile` 30 s old on it,
//! 1 GiB for its next 30 s (`compile` never holds more after 20 s than 1 GiB), and a queued job of
//! `compile`, tested by its curve, 10 GiB for its first 20 s (a job placed is added by the same
//! curve). On the farm, a host whose
//! jobs' slice sat at its cap had pushed 46 to 64 GiB into swap (MEASURED: the host's swap in use,
//! read from its own records); once some of its jobs ended, its reading of non-file memory fell,
//! and the walk filled the host again by that reading alone.

use js_jobs::Booked;
use js_types::sched::usage::NodeLoad;

use super::HostCharge;
use super::tests::{
    Figures, charge, flat_of, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// Host `on` heard at `at_ms` with reading `seq`, which shows `used` bytes of non-file memory and
/// `swapped` bytes of swap in use.
fn hear_swapped(engine: &mut Engine, on: &str, (seq, used, swapped): (u64, u64, u64), at_ms: u64) {
    let load = NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        host_swap_used_bytes: swapped,
        ..NodeLoad::default()
    };
    engine.heard(&host(on), Some(&load), at(at_ms));
}

/// Host `a`, named for memory, running one job of `compile` 30 s old: the engine, its tables and
/// what the job books.
fn scene() -> (Engine, Tables, Booked) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let flat = flat_of("compile", BIG);
    let model = queued_of(&tables, "model", "compile");
    let held = (Some(&model), flat);
    let booked = running(&mut engine, ("a", "run-1"), held, Some(30_000));
    (engine, tables, booked)
}

/// Walks the queued job `id` of `compile` over host `a` heard at `(used, swapped)`: where it was
/// placed, the readings' correction at offset 0 in the host's sum (the host term) and the
/// `memory-curve` refusal, if any.
fn one_walk(
    (engine, tables, booked): &mut (Engine, Tables, Booked),
    id: &str,
    (seq, used, swapped): (u64, u64, u64),
) -> (Vec<String>, Option<u64>, Option<Figures>) {
    hear_swapped(engine, "a", (seq, used, swapped), NOW_MS - 1_000 + seq);
    let queued = [queued_of(tables, id, "compile")];
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(engine, &queued, &open, &[("a", *booked)], NOW_MS);
    let refused = memory_refusal(engine, "a");
    let host_term = charge(engine, "a").map(|held: HostCharge| held.correction_at(0));
    let host_term = host_term.map(|term| u64::try_from(term).unwrap());
    (placed_on(&decided), host_term, refused)
}

/// The `memory-curve` refusal of the queued job `id` at offset 0: `counted` bytes counted, its
/// 10 GiB new and 20 GiB the limit.
fn refusal(id: &str, counted: u64) -> Option<Figures> {
    Some((id.to_owned(), counted, 10 * GIB, ROOM))
}

/// Asserts the farm's refill: host `a` reads 11 GiB in use and no swap, so its host term is 10 GiB
/// and a job of `compile` (10 GiB new) is refused as `memory-curve` at offset 0 (11 GiB counted, 10
/// GiB new, 20 GiB the limit). Its jobs then push 8 GiB into swap: the reading falls to 3 GiB
/// while 8 GiB are in swap, and the next job is refused at the same 11 GiB, the host term still
/// 10 GiB. Only once the swap is empty again, with 3 GiB in use, is the host term 2 GiB and a job
/// placed. Catches a sum that reads the host's non-file memory alone and fills the host again
/// while its swap still holds what its jobs pushed out.
#[test]
fn a_host_whose_reading_fell_into_swap_takes_no_job_until_its_swap_empties() {
    let mut host_a = scene();
    let in_ram = one_walk(&mut host_a, "c-1", (1, 11 * GIB, 0));
    assert_eq!(in_ram, (vec![], Some(10 * GIB), refusal("c-1", 11 * GIB)));
    let in_swap = one_walk(&mut host_a, "c-2", (2, 3 * GIB, 8 * GIB));
    assert_eq!(in_swap, (vec![], Some(10 * GIB), refusal("c-2", 11 * GIB)));
    let drained = one_walk(&mut host_a, "c-3", (3, 3 * GIB, 0));
    assert_eq!(drained, (vec!["c-3@a".to_owned()], Some(2 * GIB), None));
}

/// Asserts the bound beside swap in use: with 3 GiB in use, a job of `compile` (10 GiB new) beside
/// the running job (1 GiB) is placed with no swap in use (host term 2 GiB) and with 7 GiB of swap
/// in use (host term 9 GiB: 10 GiB counted, and 20 GiB with the job, the limit exactly), and
/// refused as `memory-curve` at offset 0 with one byte more in swap (10 GiB and a byte counted).
/// Catches swap counted with a margin or a multiplier, an off-by-one at the limit, and swap that
/// does not count at all.
#[test]
fn swap_in_use_counts_byte_for_byte_up_to_the_hosts_memory() {
    let none = one_walk(&mut scene(), "c-1", (1, 3 * GIB, 0));
    assert_eq!(none, (vec!["c-1@a".to_owned()], Some(2 * GIB), None));
    let exactly = one_walk(&mut scene(), "c-2", (1, 3 * GIB, 7 * GIB));
    assert_eq!(exactly, (vec!["c-2@a".to_owned()], Some(9 * GIB), None));
    let over = one_walk(&mut scene(), "c-3", (1, 3 * GIB, 7 * GIB + 1));
    let counted = 10 * GIB + 1;
    assert_eq!(over, (vec![], Some(9 * GIB + 1), refusal("c-3", counted)));
}
