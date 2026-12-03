use js_testkit::dir::TestDir;

use super::*;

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
