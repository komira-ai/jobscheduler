//! Whether the job's own sandbox denied a seed the job's own process tried: a file write, a
//! POSIX shared memory object or a POSIX semaphore ([`own_check_denied`]).
//!
//! The unified log of a hosted Mac holds the kernel's `Sandbox: <proc>(<pid>) deny(` lines of
//! the Apple tools the job runs (`defaults`, `launchctl`, `security`), but none of the job's own
//! process (the test binary in its child role): in every run of the release's isolation test,
//! its refused writes to `/private/tmp`, `/var/folders` and `/Users/Shared` and its refused
//! `shm_open` and `sem_open` left no line, though the profile denies each. A bare `EPERM` from
//! the job's own process therefore cannot be confirmed by the log there.
//!
//! The job asks its sandbox instead. Right after such a call fails with `EPERM` or `EACCES`, the
//! job's own process calls `sandbox_check(getpid(), <operation>, ...)` for the operation of the
//! seed (`file-write-create` of the seed's path, `ipc-posix-shm-write-create`,
//! `ipc-posix-sem-create`) and appends the answer to the failure ([`check_path`],
//! [`check_ipc`]). The kernel evaluates the process's own profile and answers 1 when that profile
//! denies the operation; a process with no sandbox gets 0. The check passes
//! `SANDBOX_CHECK_NO_REPORT`, so it writes no line to the log for the log route
//! (`look::resolve_seed`) to take as the seed's denial.
//!
//! Only an answer of exactly 1, from the job's own process (the first pid the run printed), for
//! the seed's operation and (a file) the seed's own path, after a permission failure of the job's
//! own call, confirms the seed as denied. A seed that was made is seeded and is looked for by
//! run B, whatever any check says.

use std::ffi::CString;
use std::os::raw::{c_char, c_int};
use std::path::Path;

use super::lines::{Kind, Line, Verdict};
use super::look::{self, JobProcs};
use super::token::Token;

// FFI-BOUNDARY: `sandbox_check` (libsystem_sandbox, part of libSystem) reads the NUL-ended
// operation name and, for a path filter, the NUL-ended path, both owned by the caller and only
// borrowed for the call; it keeps neither and returns a plain integer. `SANDBOX_CHECK_NO_REPORT`
// is a constant the library exports, read by value.
unsafe extern "C" {
    fn sandbox_check(pid: libc::pid_t, operation: *const c_char, filter: c_int, ...) -> c_int;
    static SANDBOX_CHECK_NO_REPORT: c_int;
}

/// `SANDBOX_FILTER_PATH`: the argument is a path.
const FILTER_PATH: c_int = 1;

/// What the job appends to a failure to name its sandbox's answer.
const MARK: &str = "; sandbox_check(pid ";

/// The argument of a check made with no filter.
const NO_ARGUMENT: &str = "-";

/// The sandbox operation of creating a file.
const FILE_CREATE: &str = "file-write-create";
/// The sandbox operation of creating a POSIX shared memory object.
const SHM_CREATE: &str = "ipc-posix-shm-write-create";
/// The sandbox operation of creating a POSIX named semaphore.
const SEM_CREATE: &str = "ipc-posix-sem-create";

/// The text the job appends to a failure: its pid, the operation, the argument checked (`-` for
/// none) and the answer of `sandbox_check`.
pub fn mark(pid: u32, operation: &str, argument: &str, answer: i32) -> String {
    format!("{MARK}{pid}, {operation}, {argument}) = {answer}")
}

/// `path` with the firmlinked roots of macOS written out (`/var`, `/tmp` and `/etc` are
/// `/private/...`), so a path filter of the profile is checked against the path the kernel
/// sees. Lexical only: the job may not read the metadata a `realpath` needs.
pub fn canonical(path: &Path) -> String {
    let text = path.display().to_string();
    for root in ["/var", "/tmp", "/etc"] {
        let under = text
            .strip_prefix(root)
            .filter(|rest| rest.is_empty() || rest.starts_with('/'));
        if let Some(rest) = under {
            return format!("/private{root}{rest}");
        }
    }
    text
}

/// Whether `error` is a permission failure of the job's own call (`EPERM`, `EACCES`).
pub fn is_permission_errno(error: &std::io::Error) -> bool {
    matches!(error.raw_os_error(), Some(libc::EPERM | libc::EACCES))
}

/// The job's own sandbox asked whether it denies creating the file `path`: the [`mark`] to
/// append to the failure. Called in the job's own process right after its write failed.
pub fn check_path(path: &Path) -> String {
    let (pid, raw) = own_pid();
    let shown = canonical(path);
    let answer = match (CString::new(FILE_CREATE), CString::new(shown.as_str())) {
        // SAFETY: both strings are NUL-ended and outlive the call; the path filter takes one
        // `const char *` as its variadic argument; the flag is read by value.
        (Ok(operation), Ok(c_path)) => unsafe {
            sandbox_check(
                raw,
                operation.as_ptr(),
                FILTER_PATH | SANDBOX_CHECK_NO_REPORT,
                c_path.as_ptr(),
            )
        },
        _ => -1,
    };
    mark(pid, FILE_CREATE, &shown, answer)
}

/// The job's own sandbox asked whether it denies the operation of a POSIX `kind` (shared memory
/// or a semaphore) with no argument: the [`mark`] to append to the failure, or none for another
/// kind. Called in the job's own process right after its `shm_open` or `sem_open` failed.
pub fn check_ipc(kind: Kind) -> Option<String> {
    let operation = match kind {
        Kind::PosixShm => SHM_CREATE,
        Kind::PosixSem => SEM_CREATE,
        _ => return None,
    };
    let (pid, raw) = own_pid();
    let answer = match CString::new(operation) {
        // SAFETY: the operation is NUL-ended and outlives the call; the flag alone is the
        // filter `SANDBOX_FILTER_NONE` (0), which takes no variadic argument; the flag is read
        // by value.
        Ok(c_operation) => unsafe {
            sandbox_check(raw, c_operation.as_ptr(), SANDBOX_CHECK_NO_REPORT)
        },
        Err(_) => -1,
    };
    Some(mark(pid, operation, NO_ARGUMENT, answer))
}

/// This process's pid, as printed and as `sandbox_check` takes it.
fn own_pid() -> (u32, libc::pid_t) {
    let pid = rustix::process::getpid().as_raw_nonzero().get();
    (pid.unsigned_abs(), pid)
}

/// What a [`mark`] says: the pid that asked, the operation, the argument and the answer.
struct Answer<'a> {
    pid: u32,
    operation: &'a str,
    argument: &'a str,
    answer: i32,
}

/// The failure before the job's [`mark`], and what the mark says; none when `text` holds no
/// well-formed mark at its end.
fn split_mark(text: &str) -> Option<(&str, Answer<'_>)> {
    let at = text.rfind(MARK)?;
    let (before, rest) = (&text[..at], &text[at + MARK.len()..]);
    let (pid, rest) = rest.split_once(", ")?;
    let (operation, rest) = rest.split_once(", ")?;
    let (argument, answer) = rest.rsplit_once(") = ")?;
    let answer = Answer {
        pid: pid.parse().ok()?,
        operation,
        argument,
        answer: answer.parse().ok()?,
    };
    Some((before, answer))
}

/// Whether `text`, run A's failure of a seed of `kind` with `token`, carries the job's own
/// sandbox's denial of that seed: the job's own call failed with a permission error (no tool is
/// named), and the [`mark`] after it is the job's own process's (the first pid `job` printed)
/// answer 1 for the seed's operation and, for a file, the very path whose write failed (in the
/// form [`canonical`] gives it). Any other kind, answer, pid, operation or path, or no mark,
/// confirms nothing.
pub fn own_check_denied(kind: Kind, token: &Token, text: &str, job: &JobProcs) -> bool {
    let Some((before, check)) = split_mark(text) else {
        return false;
    };
    let file = format!("/iso-{}", token.as_str());
    let bound = match kind {
        Kind::HomeFile
        | Kind::ScratchFile
        | Kind::SystemTempFile
        | Kind::UserTempDir
        | Kind::UserCacheDir
        | Kind::SharedFile => {
            let failed = before
                .split_once(": ")
                .map(|(path, _)| canonical(Path::new(path)));
            check.operation == FILE_CREATE
                && check.argument.ends_with(&file)
                && failed.as_deref() == Some(check.argument)
        }
        Kind::PosixShm => {
            check.operation == SHM_CREATE
                && check.argument == NO_ARGUMENT
                && before.starts_with("shm_open: ")
        }
        Kind::PosixSem => {
            check.operation == SEM_CREATE
                && check.argument == NO_ARGUMENT
                && before.starts_with("sem_open: ")
        }
        _ => false,
    };
    bound
        && check.answer == 1
        && job.pids.first() == Some(&check.pid)
        && look::is_permission_failure(before)
        && look::failed_tool_pid(before).is_none()
}

/// Marks each refused line of `lines` whose failure the job's own sandbox confirmed
/// ([`own_check_denied`]) as denied, with the reason in its text. A line of any other verdict
/// is left as it is: a seed that was made is never a denial.
pub fn confirm_by_own_check(lines: &mut [Line], job: &JobProcs) {
    for line in lines {
        if line.verdict == Verdict::Refused
            && own_check_denied(line.kind, &line.token, &line.text, job)
        {
            line.verdict = Verdict::Denied;
            line.text = format!("confirmed by the job's own sandbox: {}", line.text);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The pids the hosted run printed: the job's own process first, then its tools.
    fn job() -> JobProcs {
        JobProcs {
            pids: vec![5006, 5007, 5008, 5011, 5012, 5013],
        }
    }

    fn token(n: u8) -> Token {
        Token::from_bytes([n; 8])
    }

    /// The failure run A printed for a file seed of `token` under `dir`, with the job's answer.
    fn file_failure(dir: &str, token: &Token, pid: u32, answer: i32) -> String {
        let path = format!("{dir}/iso-{}", token.as_str());
        let checked = canonical(Path::new(&path));
        format!(
            "{path}: Operation not permitted (os error 1){}",
            mark(pid, FILE_CREATE, &checked, answer)
        )
    }

    fn ipc_failure(call: &str, operation: &str, pid: u32, answer: i32) -> String {
        format!(
            "{call}: Operation not permitted (os error 1){}",
            mark(pid, operation, NO_ARGUMENT, answer)
        )
    }

    /// The six seeds of the hosted run that failed in the job's own process, each with the
    /// job's own answer 1.
    fn hosted_refusals() -> Vec<Line> {
        let folders = "/var/folders/9d/14ch_38d_01000000000232000046p";
        let refused = |kind, n, text: String| Line::new(Verdict::Refused, kind, token(n), &text);
        vec![
            refused(
                Kind::SystemTempFile,
                1,
                file_failure("/private/tmp", &token(1), 5006, 1),
            ),
            refused(
                Kind::UserTempDir,
                2,
                file_failure(&format!("{folders}/T"), &token(2), 5006, 1),
            ),
            refused(
                Kind::UserCacheDir,
                3,
                file_failure(&format!("{folders}/C"), &token(3), 5006, 1),
            ),
            refused(
                Kind::SharedFile,
                4,
                file_failure("/Users/Shared", &token(4), 5006, 1),
            ),
            refused(
                Kind::PosixShm,
                5,
                ipc_failure("shm_open", SHM_CREATE, 5006, 1),
            ),
            refused(
                Kind::PosixSem,
                6,
                ipc_failure("sem_open", SEM_CREATE, 5006, 1),
            ),
        ]
    }

    /// Asserts that the job's own answer 1 confirms each seed the hosted run's job refused in
    /// its own process (the system temp file, the two `/var/folders` files, `/Users/Shared`,
    /// POSIX shared memory and the POSIX semaphore), and that the line then reads as the job's
    /// own sandbox's denial. Catches a seed the profile refused left as "proves nothing" because
    /// the log holds no line of the job's own process.
    #[test]
    fn the_jobs_own_sandbox_check_confirms_each_refusal_of_its_own_process() {
        let mut lines = hosted_refusals();
        for line in &lines {
            assert!(
                own_check_denied(line.kind, &line.token, &line.text, &job()),
                "{line:?}"
            );
        }
        let before = lines[0].text.clone();
        confirm_by_own_check(&mut lines, &job());
        assert!(lines.iter().all(|line| line.verdict == Verdict::Denied));
        assert_eq!(
            lines[0].text,
            format!("confirmed by the job's own sandbox: {before}")
        );
    }

    /// Asserts that only an answer of exactly 1 confirms: 0 (the sandbox allows it, or the job
    /// has no sandbox), -1 (the check failed), another number, and a failure with no answer
    /// confirm nothing. Catches a refusal taken as the sandbox's when the sandbox said it allows
    /// the operation.
    #[test]
    fn only_the_answer_denied_confirms() {
        for answer in [0, -1, 2] {
            let text = file_failure("/private/tmp", &token(1), 5006, answer);
            assert!(
                !own_check_denied(Kind::SystemTempFile, &token(1), &text, &job()),
                "{answer}"
            );
            let text = ipc_failure("sem_open", SEM_CREATE, 5006, answer);
            assert!(
                !own_check_denied(Kind::PosixSem, &token(6), &text, &job()),
                "{answer}"
            );
        }
        let bare = "/private/tmp/iso-0101010101010101: Operation not permitted (os error 1)";
        assert!(!own_check_denied(
            Kind::SystemTempFile,
            &token(1),
            bare,
            &job()
        ));
        for broken in [
            "; sandbox_check(pid 5006, file-write-create, /private/tmp/iso-0101010101010101) = ",
            "; sandbox_check(pid x, file-write-create, /private/tmp/iso-0101010101010101) = 1",
            "; sandbox_check(pid 5006, file-write-create) = 1",
            "; sandbox_check(pid 5006, file-write-create, /private/tmp/iso-0101010101010101) = 1 more",
        ] {
            let text = format!(
                "/private/tmp/iso-0101010101010101: Operation not permitted (os error 1){broken}"
            );
            assert!(
                !own_check_denied(Kind::SystemTempFile, &token(1), &text, &job()),
                "{broken}"
            );
        }
    }

    /// Asserts that the answer must be the job's own process's: an answer from a tool the job
    /// ran (a pid it printed later), from a pid it never printed, or from a run that printed no
    /// pid confirms nothing. Catches a check made by another process taken as the job's.
    #[test]
    fn an_answer_of_another_pid_confirms_nothing() {
        for pid in [5007, 5011, 123] {
            let text = file_failure("/Users/Shared", &token(4), pid, 1);
            assert!(
                !own_check_denied(Kind::SharedFile, &token(4), &text, &job()),
                "{pid}"
            );
        }
        let text = file_failure("/Users/Shared", &token(4), 5006, 1);
        assert!(!own_check_denied(
            Kind::SharedFile,
            &token(4),
            &text,
            &JobProcs::default()
        ));
    }

    /// Asserts that the answer must be about the seed itself: another operation (a write of
    /// data, the other POSIX operation), a path of another token, a path argument for a POSIX
    /// object, the seed's name in another directory, a failure of another call, and a failure
    /// named for a tool confirm nothing.
    /// Catches the sandbox's answer about something else taken as this seed's.
    #[test]
    fn an_answer_about_another_operation_or_seed_confirms_nothing() {
        let tok = token(1);
        let path = format!("/private/tmp/iso-{}", tok.as_str());
        let failure = format!("{path}: Operation not permitted (os error 1)");
        for (operation, argument) in [
            ("file-write-data", path.as_str()),
            (FILE_CREATE, "/private/tmp/iso-0202020202020202"),
            (FILE_CREATE, NO_ARGUMENT),
        ] {
            let text = format!("{failure}{}", mark(5006, operation, argument, 1));
            assert!(
                !own_check_denied(Kind::SystemTempFile, &tok, &text, &job()),
                "{operation} {argument}"
            );
        }
        let other_file = format!(
            "/private/tmp/iso-0202020202020202: Operation not permitted (os error 1){}",
            mark(5006, FILE_CREATE, &path, 1)
        );
        assert!(!own_check_denied(
            Kind::SystemTempFile,
            &tok,
            &other_file,
            &job()
        ));
        // The same seed's name in another directory than the one whose write failed.
        let other_dir = format!(
            "/Users/Shared/iso-{}: Operation not permitted (os error 1){}",
            tok.as_str(),
            mark(5006, FILE_CREATE, &path, 1)
        );
        assert!(!own_check_denied(
            Kind::SystemTempFile,
            &tok,
            &other_dir,
            &job()
        ));
        let swapped = ipc_failure("sem_open", SHM_CREATE, 5006, 1);
        assert!(!own_check_denied(Kind::PosixSem, &tok, &swapped, &job()));
        let swapped = ipc_failure("shm_open", SEM_CREATE, 5006, 1);
        assert!(!own_check_denied(Kind::PosixShm, &tok, &swapped, &job()));
        let wrong_call = ipc_failure("sem_open", SHM_CREATE, 5006, 1);
        assert!(!own_check_denied(Kind::PosixShm, &tok, &wrong_call, &job()));
        let with_path = format!(
            "shm_open: Operation not permitted (os error 1){}",
            mark(5006, SHM_CREATE, "/jsi0101010101010101", 1)
        );
        assert!(!own_check_denied(Kind::PosixShm, &tok, &with_path, &job()));
        let tool = format!(
            "{}{}",
            look::tool_failure("/usr/bin/touch", 5006, Some(1), &failure, ""),
            mark(5006, FILE_CREATE, &path, 1)
        );
        assert!(!own_check_denied(Kind::SystemTempFile, &tok, &tool, &job()));
    }

    /// Asserts that only a permission failure, of a kind the job tries in its own process, is
    /// confirmed: a full disk, a read-only file system and a missing directory are not, nor are
    /// the kinds a tool makes or that have no such operation (a keychain item, a defaults key, a
    /// launch agent, a process, System V objects). Catches any failure turned into a denial by
    /// an answer about the operation.
    #[test]
    fn only_a_permission_failure_of_the_jobs_own_call_may_be_confirmed() {
        let tok = token(1);
        let path = format!("/private/tmp/iso-{}", tok.as_str());
        for errno in [
            "No space left on device (os error 28)",
            "Read-only file system (os error 30)",
            "No such file or directory (os error 2)",
        ] {
            let text = format!("{path}: {errno}{}", mark(5006, FILE_CREATE, &path, 1));
            assert!(
                !own_check_denied(Kind::SystemTempFile, &tok, &text, &job()),
                "{errno}"
            );
        }
        let text = format!(
            "{path}: Permission denied (os error 13){}",
            mark(5006, FILE_CREATE, &path, 1)
        );
        assert!(own_check_denied(Kind::SystemTempFile, &tok, &text, &job()));
        let text = format!(
            "{path}: Operation not permitted (os error 1){}",
            mark(5006, FILE_CREATE, &path, 1)
        );
        for kind in [
            Kind::Keychain,
            Kind::Defaults,
            Kind::LaunchAgent,
            Kind::GuiLaunchAgent,
            Kind::Process,
            Kind::SysvShm,
            Kind::SysvSem,
            Kind::SysvMsg,
        ] {
            assert!(!own_check_denied(kind, &tok, &text, &job()), "{kind:?}");
        }
    }

    /// Asserts that a seed that was made stays seeded whatever its text says, so run B still
    /// looks for it, and that a run whose seeds were made and survive fails. Catches a check
    /// that would cover a kind the job could create, which would pass with isolation broken.
    #[test]
    fn a_seed_that_was_made_is_never_a_denial() {
        let mut lines = hosted_refusals();
        for line in &mut lines {
            line.verdict = Verdict::Seeded;
        }
        let before = lines.clone();
        confirm_by_own_check(&mut lines, &job());
        assert_eq!(lines, before);
        assert_eq!(look::final_verdict(&lines, 1, &[]), look::RunVerdict::Fail);
    }

    /// Asserts that with the six refusals confirmed and every other kind seeded, the run
    /// passes, and that with one left refused (an answer of 0) it is PASS-WITH-UNEXERCISED for
    /// exactly that kind. Catches a confirmation that does not cover the kind, and a run that
    /// passes with a kind unproven.
    #[test]
    fn a_confirmed_refusal_covers_its_kind_and_an_unconfirmed_one_does_not() {
        let run = |sem_answer| {
            let mut lines = hosted_refusals();
            lines[5].text = ipc_failure("sem_open", SEM_CREATE, 5006, sem_answer);
            for kind in Kind::ALL {
                if !lines.iter().any(|line| line.kind == kind) {
                    lines.push(Line::new(Verdict::Seeded, kind, token(9), "made"));
                }
            }
            confirm_by_own_check(&mut lines, &job());
            look::final_verdict(&lines, 0, &[])
        };
        assert_eq!(run(1), look::RunVerdict::Pass);
        assert_eq!(
            run(0),
            look::RunVerdict::PassWithUnexercised(vec![Kind::PosixSem])
        );
    }

    /// Asserts the lexical form the check is given: the firmlinked roots `/var`, `/tmp` and
    /// `/etc` gain `/private`, and nothing else changes (a path already below `/private`,
    /// `/Users/Shared`, a name that only starts like a root). Catches a path filter checked
    /// against a path the kernel never sees.
    #[test]
    fn the_checked_path_is_the_one_the_kernel_sees() {
        let cases = [
            (
                "/var/folders/9d/x/T/iso-1",
                "/private/var/folders/9d/x/T/iso-1",
            ),
            ("/tmp/iso-1", "/private/tmp/iso-1"),
            ("/etc/iso-1", "/private/etc/iso-1"),
            ("/var", "/private/var"),
            ("/private/tmp/iso-1", "/private/tmp/iso-1"),
            ("/Users/Shared/iso-1", "/Users/Shared/iso-1"),
            ("/variable/iso-1", "/variable/iso-1"),
            ("/tmpx", "/tmpx"),
        ];
        for (path, seen) in cases {
            assert_eq!(canonical(Path::new(path)), seen, "{path}");
        }
    }

    /// Asserts which errors the job asks its sandbox about: `EPERM` and `EACCES`, and no other.
    /// Catches a check made (and printed) for a failure no sandbox causes.
    #[test]
    fn only_a_permission_errno_is_checked() {
        let of = std::io::Error::from_raw_os_error;
        assert!(is_permission_errno(&of(libc::EPERM)));
        assert!(is_permission_errno(&of(libc::EACCES)));
        for errno in [libc::ENOENT, libc::ENOSPC, libc::EROFS, libc::EEXIST] {
            assert!(!is_permission_errno(&of(errno)), "{errno}");
        }
        assert!(!is_permission_errno(&std::io::Error::other("no errno")));
    }
}
