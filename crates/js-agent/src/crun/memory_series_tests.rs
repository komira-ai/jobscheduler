use js_testkit::dir::TestDir;

use super::*;
use crate::usage::nonfile::{nonfile, with_swap};

/// Asserts the non-file memory of a group: `memory.current` less `file - shmem`, so shared
/// memory and tmpfs stay counted and page cache does not; never below 0; none without `file`
/// or `shmem`. Catches page cache counted as the job's memory, and tmpfs pages dropped with it.
#[test]
fn non_file_memory_is_current_less_file_that_is_not_shmem() {
    let stat = |file: u64, shmem: u64| format!("anon 1\nfile {file}\nkernel 3\nshmem {shmem}\n");
    assert_eq!(nonfile(10_000, &stat(6_000, 1_000)), Some(5_000));
    assert_eq!(nonfile(10_000, &stat(6_000, 6_000)), Some(10_000));
    assert_eq!(nonfile(1_000, &stat(6_000, 0)), Some(0));
    assert_eq!(nonfile(1_000, &stat(0, 9)), Some(1_000));
    assert_eq!(nonfile(1_000, "anon 1\nshmem 2\n"), None);
    assert_eq!(nonfile(1_000, "anon 1\nfile 2\n"), None);
}

/// Asserts a group's reclaimable slab is not counted as held, as its page cache is not: a job
/// whose group holds 20 GiB of anonymous memory, 1 GiB of page cache, 18 GiB of reclaimable
/// slab and 512 MiB of slab the kernel cannot free reports 20.5 GiB, not 38.5 GiB; a job that
/// holds 30 GiB of anonymous memory beside the same slab still reports all 30.5 GiB of what it
/// holds; a text without `slab_reclaimable`, or with one that is not a number, counts the slab
/// as held as before; and more reclaimable slab than is left reports 0, never below. Catches
/// the slab the kernel takes back before it kills anything reported as what the job holds.
#[test]
fn a_groups_reclaimable_slab_is_not_held() {
    let gib = 1_u64 << 30;
    let half = gib / 2;
    let stat = |anon: u64, slab: &str| {
        format!("anon {anon}\nfile {gib}\nshmem 0\n{slab}\nslab_unreclaimable {half}\n")
    };
    let reclaimable = format!("slab_reclaimable {}", 18 * gib);
    let current = |anon: u64| anon + gib + 18 * gib + half;
    let held = nonfile(current(20 * gib), &stat(20 * gib, &reclaimable));
    assert_eq!(held, Some(20 * gib + half));
    let grown = nonfile(current(30 * gib), &stat(30 * gib, &reclaimable));
    assert_eq!(grown, Some(30 * gib + half));
    let without = nonfile(current(20 * gib), &stat(20 * gib, ""));
    assert_eq!(without, Some(38 * gib + half));
    let garbled = nonfile(current(20 * gib), &stat(20 * gib, "slab_reclaimable x"));
    assert_eq!(garbled, Some(38 * gib + half));
    let slab_heavy = "anon 1\nfile 0\nshmem 0\nslab_reclaimable 9000\n";
    assert_eq!(nonfile(1_000, slab_heavy), Some(0));
}

/// Asserts that a group's files are read from its directory, and that a missing or unreadable
/// one gives none.
#[test]
fn non_file_memory_is_read_from_the_groups_files() {
    let dir = TestDir::under(std::env::temp_dir(), "memory-series-nonfile");
    let at = dir.path();
    assert_eq!(nonfile_of(at), None);
    std::fs::write(at.join("memory.current"), "4096\n").unwrap();
    assert_eq!(nonfile_of(at), None);
    std::fs::write(at.join("memory.stat"), "file 1024\nshmem 24\n").unwrap();
    assert_eq!(nonfile_of(at), Some(3_096));
    std::fs::write(at.join("memory.current"), "x\n").unwrap();
    assert_eq!(nonfile_of(at), None);
}

/// Asserts that a group's pages in swap count as held: a job whose group holds 6 GiB in RAM
/// and nothing in swap reports 6 GiB, and once the kernel moves 4 GiB of it to swap
/// (`memory.current` falls to 2 GiB while `memory.swap.current` rises to 4 GiB) it still
/// reports 6 GiB, the sum, not 2 GiB; a page that is in RAM and keeps its swap slot (the
/// swap cache, which both files count, and which the kernel counts among the group's file
/// pages, `file` holding `swapcached`) counts once; a group without
/// `memory.swap.current` (a kernel that does not account a group's swap) reports its
/// non-file memory as before. Catches a job's series that loses what its host pushed to swap.
#[test]
fn a_groups_pages_in_swap_are_held() {
    let gib = 1_u64 << 30;
    let dir = TestDir::under(std::env::temp_dir(), "memory-series-swap");
    let at = dir.path();
    let write = |name: &str, value: u64| std::fs::write(at.join(name), format!("{value}\n"));
    std::fs::write(at.join("memory.stat"), "anon 0\nfile 0\nshmem 0\n").unwrap();
    write("memory.current", 6 * gib).unwrap();
    write("memory.swap.current", 0).unwrap();
    assert_eq!(nonfile_of(at), Some(6 * gib));
    write("memory.current", 2 * gib).unwrap();
    write("memory.swap.current", 4 * gib).unwrap();
    assert_eq!(nonfile_of(at), Some(6 * gib));
    // 3 GiB in RAM alone, 1 GiB in RAM and in swap (the swap cache, inside `file`), 3 GiB in
    // swap alone: 7 GiB in all.
    let cached = format!("anon {}\nfile {gib}\nshmem 0\nswapcached {gib}\n", 4 * gib);
    std::fs::write(at.join("memory.stat"), cached).unwrap();
    write("memory.current", 4 * gib).unwrap();
    assert_eq!(nonfile_of(at), Some(7 * gib));
    std::fs::remove_file(at.join("memory.swap.current")).unwrap();
    assert_eq!(nonfile_of(at), Some(3 * gib));
}

/// Asserts how a group's pages in zswap count: at their whole size, once. A job holds 2 GiB
/// in RAM, 3 GiB in zswap compressed to 1 GiB, and 1 GiB in the swap file: `memory.current`
/// is 3 GiB (zswap's compressed copies are charged to the group's memory, `zswap` of its
/// `memory.stat`), `memory.swap.current` 4 GiB (a page in zswap holds a swap slot, so it
/// counts there at its whole size, `zswapped`), and the job reports 6 GiB, what it needs back
/// in RAM: not 3 GiB (swap left out), nor 7 GiB (the compressed copies counted beside the
/// pages they hold). A group without `memory.swap.current` keeps the compressed copies, the
/// only trace of those pages it has. Catches zswap's pages lost, or counted twice.
#[test]
fn a_groups_pages_in_zswap_count_at_their_whole_size_once() {
    let gib = 1_u64 << 30;
    let dir = TestDir::under(std::env::temp_dir(), "memory-series-zswap");
    let at = dir.path();
    let stat = format!(
        "anon {}\nfile 0\nshmem 0\nzswap {gib}\nzswapped {}\n",
        2 * gib,
        3 * gib
    );
    std::fs::write(at.join("memory.stat"), stat).unwrap();
    std::fs::write(at.join("memory.current"), format!("{}\n", 3 * gib)).unwrap();
    std::fs::write(at.join("memory.swap.current"), format!("{}\n", 4 * gib)).unwrap();
    assert_eq!(nonfile_of(at), Some(6 * gib));
    std::fs::remove_file(at.join("memory.swap.current")).unwrap();
    assert_eq!(nonfile_of(at), Some(3 * gib));
}

/// Asserts the bounds of counting swap: a `memory.swap.current` that is not a number counts the
/// non-file memory alone, as a missing one does; more compressed copies than the non-file
/// memory holds take it to 0, never below, before the swap is added; a `zswap` that is not a
/// number counts 0; a `swapcached` changes nothing (the non-file memory has the swap cache off
/// already); and a group that holds nothing in swap reports its non-file memory. Catches a
/// garbled swap file that drops the sample, a subtraction that wraps, a garbled key that drops
/// the swap, and the swap cache taken off twice.
#[test]
fn counting_swap_stops_at_its_bounds() {
    let dir = TestDir::under(std::env::temp_dir(), "memory-series-swap-bounds");
    let at = dir.path();
    std::fs::write(at.join("memory.current"), "1000\n").unwrap();
    std::fs::write(at.join("memory.stat"), "file 0\nshmem 0\nzswap 700\n").unwrap();
    std::fs::write(at.join("memory.swap.current"), "x\n").unwrap();
    assert_eq!(nonfile_of(at), Some(1_000));
    assert_eq!(with_swap(1_000, 5_000, "zswap 1700\n"), 5_000);
    assert_eq!(with_swap(1_000, 5_000, "zswap x\n"), 6_000);
    assert_eq!(with_swap(1_000, 5_000, "zswap 0\nswapcached 600\n"), 6_000);
    assert_eq!(with_swap(1_000, 0, "zswap 0\n"), 1_000);
    assert_eq!(with_swap(u64::MAX, u64::MAX, ""), u64::MAX);
}
