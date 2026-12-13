//! `js-lease-server`: see the library docs. The binary adds one thing to the library: on Linux,
//! the process's allocator.

/// The process's allocator on Linux. The release links musl, whose malloc takes one lock for the
/// whole process on every allocation and free, so the runtime's threads queue on it; mimalloc
/// keeps a heap per thread and takes no process-wide lock on that path. It is declared here, not
/// in the library, so the library's other users (the in-process server, the tests of crates that
/// link it) keep their own allocator. Linux only: the server ships for Linux alone, and a macOS
/// build (the workspace's tests and lint there) keeps the system allocator.
#[cfg(target_os = "linux")]
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn main() -> std::process::ExitCode {
    js_lease_server::main()
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::GLOBAL;

    /// Asserts that mimalloc answers from inside the process through the very static the binary
    /// names as its global allocator, and that it is mimalloc's 3.x line, the one the
    /// `mimalloc` crate builds by default. It catches a binary whose global allocator is gone or
    /// is another type (this test then no longer compiles), and a build that links the 2.x line
    /// (the crate's `v2` feature) or nothing that answers mimalloc's version call.
    #[test]
    fn the_global_allocator_is_mimalloc() {
        // `major * 10000 + minor * 100 + patch`, by mimalloc's own encoding.
        assert_eq!(GLOBAL.version() / 10000, 3);
    }
}
