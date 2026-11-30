//! The checks of the Linux build's flags that need no host.

use super::supervisor_memory_min;

/// The memory of a host with 32 GiB.
const HOST: u64 = 32 << 30;

/// Asserts that `--supervisor-memory-min` keeps nothing when it is not given or given as 0,
/// without reading the host's memory, and that a value up to the host's memory, the whole of
/// it included, is kept as given. Catches a default other than 0, a value that is changed on
/// its way to the cgroup, and a refusal of the host's whole memory.
#[test]
fn the_reserve_is_zero_by_default_and_kept_up_to_the_hosts_memory() {
    let reads = std::cell::Cell::new(0);
    let counted = || {
        reads.set(reads.get() + 1);
        Ok(HOST)
    };
    assert_eq!(supervisor_memory_min(None, counted), Ok(0));
    assert_eq!(supervisor_memory_min(Some(0), counted), Ok(0));
    assert_eq!(reads.get(), 0, "the host's memory was read for no reserve");
    assert_eq!(supervisor_memory_min(Some(1), counted), Ok(1));
    assert_eq!(reads.get(), 1);
    assert_eq!(
        supervisor_memory_min(Some(1 << 30), || Ok(HOST)),
        Ok(1 << 30)
    );
    assert_eq!(supervisor_memory_min(Some(HOST), || Ok(HOST)), Ok(HOST));
}

/// Asserts that a value above the host's memory, by a single byte too, is refused naming the
/// flag, the value and the host's memory, and that a host whose memory cannot be read refuses
/// any value above 0 with the reason. Catches a reserve the kernel could never give, and one
/// written unchecked when the memory is unknown.
#[test]
fn a_reserve_above_the_hosts_memory_or_on_an_unknown_one_is_refused() {
    assert_eq!(
        supervisor_memory_min(Some(HOST + 1), || Ok(HOST)),
        Err(format!(
            "--supervisor-memory-min: {} is above the host's {HOST} bytes of memory \
             (MemTotal of /proc/meminfo)",
            HOST + 1
        ))
    );
    assert_eq!(
        supervisor_memory_min(Some(u64::MAX), || Ok(HOST)),
        Err(format!(
            "--supervisor-memory-min: {} is above the host's {HOST} bytes of memory \
             (MemTotal of /proc/meminfo)",
            u64::MAX
        ))
    );
    assert_eq!(
        supervisor_memory_min(Some(1), || Err("/proc/meminfo has no MemTotal".to_owned())),
        Err(
            "--supervisor-memory-min: the host's memory cannot be read: /proc/meminfo has no \
             MemTotal"
                .to_owned()
        )
    );
}
