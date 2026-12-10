//! The usage of a uid's processes on macOS: each pid of the uid (`libproc`'s listing by
//! effective and by real uid, [`crate::mac_accounts`]) read by `proc_pid_rusage`, whose times
//! are ticks of the Mac's absolute time (`mach_timebase_info`), and its open descriptors by
//! `proc_pidinfo`'s list of them (`PROC_PIDLISTFDS`, [`open_files_of`]).
//!
//! # FFI-BOUNDARY
//!
//! `proc_pid_rusage` and `mach_timebase_info` write a struct the caller owns, here a local of
//! the call, and `proc_pidinfo` a `Vec` of `proc_fdinfo` the caller owns, sized by the byte
//! count passed with it; none keeps a pointer after it returns, and nothing is allocated or
//! freed across the boundary.

use std::ffi::c_int;
use std::io;
use std::mem::MaybeUninit;

use super::{ProcUsage, ProcessUsage, ticks_to_usec};
use crate::mac_accounts::macos::procs::pids_of;

// The `libc` crate declares `mach_timebase_info` deprecated (for the `mach2` crate), which this
// crate does not depend on: the one call is declared here, as libSystem has it.
// FFI-BOUNDARY: the caller owns the two words the call fills; nothing is allocated or freed.
unsafe extern "C" {
    /// Fills the timebase: its numerator, then its denominator.
    fn mach_timebase_info(info: *mut [u32; 2]) -> c_int;
}

/// The processes of a uid as `libproc` reads them, with the timebase of this Mac.
#[derive(Debug, Clone, Copy)]
pub struct MacProcesses {
    /// The timebase's numerator and denominator: ticks times one over the other are
    /// nanoseconds.
    timebase: (u32, u32),
}

impl MacProcesses {
    /// The processes of this Mac. A timebase that cannot be read (which the system never
    /// refuses) is taken as 1/1, the ratio of an Intel Mac.
    #[must_use]
    pub fn new() -> Self {
        let mut info = [0u32; 2];
        // SAFETY: `info` is the two words of a `mach_timebase_info_data_t`, which the call
        // fills and keeps no pointer to.
        let status = unsafe { mach_timebase_info(&raw mut info) };
        let timebase = match status {
            0 => (info[0], info[1]),
            _ => (1, 1),
        };
        Self { timebase }
    }

    /// What `pid` has used, or `None` when it cannot be read (it has ended, or is not there).
    fn usage_of(&self, pid: libc::pid_t) -> Option<ProcUsage> {
        let mut info = MaybeUninit::<libc::rusage_info_v2>::zeroed();
        // SAFETY: `info` is a writable `rusage_info_v2`, the struct the flavor
        // `RUSAGE_INFO_V2` fills; the call keeps no pointer to it.
        let status =
            unsafe { libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V2, info.as_mut_ptr().cast()) };
        if status != 0 {
            return None;
        }
        // SAFETY: the call returned 0, so it filled the whole struct (and all zeroes, which
        // it started as, is a valid value of a struct of integers).
        let info = unsafe { info.assume_init() };
        let ticks = [
            info.ri_user_time,
            info.ri_system_time,
            info.ri_child_user_time,
            info.ri_child_system_time,
        ]
        .into_iter()
        .fold(0u64, u64::saturating_add);
        let (numer, denom) = self.timebase;
        Some(ProcUsage {
            cpu_usec: ticks_to_usec(ticks, numer, denom),
            footprint_bytes: info.ri_phys_footprint,
            open_files: open_files_of(pid).unwrap_or(0),
        })
    }
}

/// The descriptors `pid` holds open, as `proc_pidinfo`'s list of them counts them, or `None`
/// when they cannot be read (it has ended, or is not there). The list is asked for twice, its
/// room and then its entries: a descriptor opened in between, past the room, is not counted
/// until the next read.
#[must_use]
pub fn open_files_of(pid: libc::pid_t) -> Option<u64> {
    // SAFETY: a null buffer of no bytes asks only for the room the list needs; the call
    // writes nothing and keeps no pointer.
    let room =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, std::ptr::null_mut(), 0) };
    let room = usize::try_from(room).ok().filter(|room| *room > 0)?;
    let size = std::mem::size_of::<libc::proc_fdinfo>();
    let empty = libc::proc_fdinfo {
        proc_fd: 0,
        proc_fdtype: 0,
    };
    let mut fds = vec![empty; room / size + 1];
    let bytes = c_int::try_from(fds.len() * size).ok()?;
    // SAFETY: `fds` is this function's, `bytes` long, and outlives the call, which writes at
    // most that many bytes of `proc_fdinfo` (two integers, valid for any bytes), returns how
    // many it wrote and keeps no pointer.
    let wrote = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDLISTFDS,
            0,
            fds.as_mut_ptr().cast(),
            bytes,
        )
    };
    let wrote = usize::try_from(wrote).ok().filter(|wrote| *wrote > 0)?;
    u64::try_from(wrote / size).ok()
}

impl Default for MacProcesses {
    fn default() -> Self {
        Self::new()
    }
}

impl ProcessUsage for MacProcesses {
    fn of_uid(&self, uid: u32) -> io::Result<Vec<ProcUsage>> {
        Ok(pids_of(uid)?
            .into_iter()
            .filter_map(|pid| self.usage_of(pid))
            .collect())
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead as _, BufReader, Write as _};
    use std::process::{Command, Stdio};

    use super::{MacProcesses, ProcessUsage as _, open_files_of};

    /// Asserts, on a Mac, that the processes of the test's own uid are read, this test's
    /// process among them: some process of the uid holds memory and has used CPU. Catches a
    /// listing that finds none of the uid's processes, and a footprint or a CPU read from the
    /// wrong field of the struct or in the wrong unit (all zero).
    #[test]
    fn the_processes_of_a_uid_are_read_with_their_cpu_and_footprint() {
        let uid = rustix::process::geteuid().as_raw();
        let processes = MacProcesses::new().of_uid(uid).unwrap();
        assert!(!processes.is_empty());
        assert!(
            processes.iter().any(|p| p.footprint_bytes > 0),
            "{processes:?}"
        );
        assert!(processes.iter().any(|p| p.cpu_usec > 0), "{processes:?}");
    }

    /// Starts `/bin/sh` holding `extra` more descriptors than its three standard ones (each
    /// `/dev/null`), and counts its descriptors once it says it holds them; it ends when its
    /// standard input closes.
    fn held_by_a_shell(extra: u32) -> u64 {
        let opens: String = (3..3 + extra)
            .map(|fd| format!(" {fd}</dev/null"))
            .collect();
        let script = format!("exec{opens}; echo ready; read _");
        let mut child = Command::new("/bin/sh")
            .args(["-c", &script])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut ready = String::new();
        let stdout = child.stdout.take().unwrap();
        BufReader::new(stdout).read_line(&mut ready).unwrap();
        assert_eq!(ready, "ready\n");
        let pid = i32::try_from(child.id()).unwrap();
        let held = open_files_of(pid).expect("its descriptors");
        child.stdin.take().unwrap().write_all(b"\n").unwrap();
        assert!(child.wait().unwrap().success());
        held
    }

    /// Asserts, on a Mac, that a process's open descriptors are counted as it holds them: a
    /// shell that opened seven more than another holds exactly seven more, and a process that
    /// is not there has none to read. Catches a count of the list's room (the kernel's
    /// estimate, larger than what is open), a count in bytes, and a process that ended read as
    /// holding some.
    #[test]
    fn a_processs_open_descriptors_are_counted_as_it_holds_them() {
        let (three, ten) = (held_by_a_shell(0), held_by_a_shell(7));
        assert!(three >= 3, "{three}");
        assert_eq!(ten - three, 7, "{three} {ten}");
        assert_eq!(open_files_of(i32::MAX), None);
    }
}
