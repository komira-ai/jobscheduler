//! `kbf-guest serve`: serves the host's one command of the boot, on a Unix socket it binds
//! (the macOS guest and the tests) or on a connection it makes to the host over virtio
//! sockets (the Linux guest, see `serve_linux.rs`).

use std::io::Read as _;
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::process::ExitCode;

use js_guest::server::{Agent, Config, HELLO_TIMEOUT};
use js_guest::session;
use js_guest::wire::TOKEN_LEN;

/// How the agent reaches the host.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Transport {
    /// Bind this Unix socket and wait for the host (the macOS guest).
    Unix(PathBuf),
    /// Dial this port of the host over virtio sockets (the Linux guest).
    Vsock(u32),
}

impl Transport {
    /// The transport the flags name: exactly one of the socket and the port.
    pub(crate) fn from_flags(
        unix_socket: Option<PathBuf>,
        vsock_port: Option<u32>,
    ) -> Result<Self, String> {
        match (unix_socket, vsock_port) {
            (Some(socket), None) => Ok(Self::Unix(socket)),
            (None, Some(port)) => Ok(Self::Vsock(port)),
            _ => Err("give exactly one of --unix-socket and --vsock-port".to_owned()),
        }
    }
}

/// Whether `--root-guest` may be given: only the Linux guest's unit passes it, which is a
/// `serve` that dials over virtio sockets on Linux. The Mac's guest stays non-root, and a
/// Unix socket is served as on a Mac, so with either the flag is refused.
pub(crate) fn root_allowed(is_linux: bool, root_guest: bool, vsock: bool) -> Result<(), String> {
    if root_guest && !(is_linux && vsock) {
        return Err(
            "kbf-guest: --root-guest is only for serve with --vsock-port in a Linux guest"
                .to_owned(),
        );
    }
    Ok(())
}

/// Whether `--workdir` may be given: only with `--vsock-port`, the Linux guest's dial. A Unix
/// socket is served as on a Mac, where the command's working directory is in the inputs
/// share.
pub(crate) fn workdir_allowed(workdir: bool, vsock: bool) -> Result<(), String> {
    if workdir && !vsock {
        return Err("kbf-guest: --workdir is only for serve with --vsock-port".to_owned());
    }
    Ok(())
}

/// What `serve` was started with.
#[derive(Clone, Debug)]
pub(crate) struct ServeArgs {
    /// How the agent reaches the host.
    pub(crate) transport: Transport,
    /// The file or block device that holds the token.
    pub(crate) token_file: PathBuf,
    /// The inputs directory: a share, or the mount point of the inputs disk.
    pub(crate) inputs: PathBuf,
    /// The outputs directory: a share, or the mount point of the outputs disk.
    pub(crate) outputs: PathBuf,
    /// The directory of the command's working directory, apart from `inputs`, if the run has
    /// one (the Linux guest's `/work`).
    pub(crate) workdir: Option<PathBuf>,
    /// The block device to mount read-only at `inputs`, if the inputs are a disk.
    pub(crate) inputs_disk: Option<PathBuf>,
    /// The block device to format and mount at `outputs`, if the outputs are a disk.
    pub(crate) outputs_disk: Option<PathBuf>,
}

/// The exit status of `serve`: 0 once the host's command has run, 1 with the reason on
/// stderr otherwise.
pub(crate) fn serve_exit(served: Result<(), String>) -> ExitCode {
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("kbf-guest: {e}");
            ExitCode::FAILURE
        }
    }
}

pub(crate) fn serve(args: ServeArgs) -> Result<(), String> {
    let token = read_token(&args.token_file)?;
    serve_here(args, token)
}

/// `serve` on a Linux guest: disks, then a Unix socket or the dial to the host.
#[cfg(target_os = "linux")]
fn serve_here(args: ServeArgs, token: [u8; TOKEN_LEN]) -> Result<(), String> {
    crate::serve_linux::serve(
        &crate::guest_system::CommandSystem(crate::guest_system::Processes),
        args,
        token,
        &mut crate::serve_linux::Links::real(),
    )
}

/// `serve` anywhere else: a Unix socket only. The dial, the disks and the working directory
/// are the Linux guest's.
#[cfg(not(target_os = "linux"))]
fn serve_here(args: ServeArgs, token: [u8; TOKEN_LEN]) -> Result<(), String> {
    match args.transport {
        Transport::Unix(socket)
            if args.inputs_disk.is_none()
                && args.outputs_disk.is_none()
                && args.workdir.is_none() =>
        {
            serve_on(&bind(&socket)?, token, args.inputs, args.outputs)
        }
        _ => Err(
            "--vsock-port, --inputs-disk, --outputs-disk and --workdir run inside a Linux guest"
                .into(),
        ),
    }
}

/// The most of the token file that is read: the seed disk is 4 KiB.
const TOKEN_FILE_MAX: u64 = 4096;

/// The token in `token_file`: 64 hex digits, then optionally whitespace and NUL padding, as
/// a file the host wrote or the seed block device holds them. Anything else is refused,
/// so that a seed that is short, garbled or not a token cannot be served.
pub(crate) fn read_token(token_file: &std::path::Path) -> Result<[u8; TOKEN_LEN], String> {
    let mut bytes = Vec::new();
    std::fs::File::open(token_file)
        .and_then(|f| f.take(TOKEN_FILE_MAX).read_to_end(&mut bytes))
        .map_err(|e| format!("reading {}: {e}", token_file.display()))?;
    let end = bytes
        .iter()
        .rposition(|b| *b != 0 && !b.is_ascii_whitespace())
        .map_or(0, |i| i + 1);
    let start = bytes[..end]
        .iter()
        .position(|b| !b.is_ascii_whitespace())
        .unwrap_or(end);
    hex::decode(&bytes[start..end])
        .ok()
        .and_then(|b| b.try_into().ok())
        .ok_or_else(|| {
            format!(
                "{} does not hold {} hex digits",
                token_file.display(),
                TOKEN_LEN * 2
            )
        })
}

/// The listener on `socket`.
pub(crate) fn bind(socket: &std::path::Path) -> Result<UnixListener, String> {
    UnixListener::bind(socket).map_err(|e| format!("binding {}: {e}", socket.display()))
}

/// The agent for this boot.
pub(crate) fn agent(
    token: [u8; TOKEN_LEN],
    inputs: PathBuf,
    outputs: PathBuf,
    workdir: Option<PathBuf>,
) -> Agent {
    Agent::new(Config {
        token,
        inputs,
        workdir,
        outputs,
        session: session::manager_name(),
        hello_timeout: HELLO_TIMEOUT,
    })
}

/// Serves the host's one command on `listener` until it has run.
pub(crate) fn serve_on(
    listener: &UnixListener,
    token: [u8; TOKEN_LEN],
    inputs: PathBuf,
    outputs: PathBuf,
) -> Result<(), String> {
    let served = agent(token, inputs, outputs, None).serve(listener);
    served.map_err(|e| format!("accepting: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Catches an agent that failed to serve exiting 0 (launchd and the host both read the
    /// status), and one that served the command exiting non-zero.
    #[test]
    fn serve_exits_by_whether_the_command_was_served() {
        assert_eq!(serve_exit(Ok(())), ExitCode::SUCCESS);
        assert_eq!(serve_exit(Err("no".to_owned())), ExitCode::FAILURE);
    }

    /// Catches a listener that cannot be bound being reported as success or a panic: the
    /// host would then wait on a socket nothing serves.
    #[test]
    fn bind_reports_a_socket_it_cannot_bind() {
        let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-bind");
        let err = bind(&dir.join("no-such-dir").join("s.sock")).expect_err("cannot bind");
        assert!(err.starts_with("binding "), "{err}");
    }

    /// Catches a failed `accept` ending the agent as success: the host would be told the
    /// agent ran its command when it never listened. A listener that would block fails
    /// its `accept` at once.
    #[test]
    fn serve_reports_a_listener_that_cannot_accept() {
        let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-main-accept");
        let listener = UnixListener::bind(dir.join("s.sock")).expect("bind");
        listener.set_nonblocking(true).expect("nonblocking");
        let err = serve_on(
            &listener,
            [0; TOKEN_LEN],
            dir.to_path_buf(),
            dir.to_path_buf(),
        )
        .expect_err("accept fails");
        assert!(err.starts_with("accepting: "), "{err}");
    }

    /// The hex of a token whose bytes are all `byte`.
    fn hex_of(byte: u8) -> String {
        hex::encode([byte; TOKEN_LEN])
    }

    /// Writes `bytes` to a new file in a scratch directory and returns the directory and the
    /// file's path.
    fn token_file(name: &str, bytes: &[u8]) -> (crate::test_dir::TestDir, PathBuf) {
        let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), name);
        let path = dir.join("token");
        std::fs::write(&path, bytes).expect("write");
        (dir, path)
    }

    /// Proves a seed disk's form is read as the token: 64 hex digits, a newline, and zero
    /// bytes up to 4096, as the host writes `seed.img`, and also the plain file the Mac host
    /// writes (with and without a newline). Catches a reader that takes the padding for
    /// part of the token, or refuses the block device's size.
    #[test]
    fn the_seed_disk_and_a_plain_file_both_hold_the_token() {
        let mut seed = hex_of(0xab).into_bytes();
        seed.push(b'\n');
        seed.resize(4096, 0);
        for (name, bytes) in [
            ("kbf-guest-token-seed", seed),
            (
                "kbf-guest-token-line",
                format!("{}\n", hex_of(0xab)).into_bytes(),
            ),
            ("kbf-guest-token-bare", hex_of(0xab).into_bytes()),
            (
                "kbf-guest-token-spaced",
                format!(" \n{}\r\n", hex_of(0xab)).into_bytes(),
            ),
        ] {
            let (_dir, path) = token_file(name, &bytes);
            assert_eq!(read_token(&path), Ok([0xab; TOKEN_LEN]), "{name}");
        }
    }

    /// Proves a seed that is not a whole token is refused, naming the file: too few hex
    /// digits, an odd count, too many, a non-hex digit, an empty or all-zero disk, and
    /// text after the token. Catches a short or blank seed being accepted as a token (the
    /// zero-padded blank disk of a host that wrote nothing would decode to nothing), and
    /// one that is padded or cut.
    #[test]
    fn a_seed_that_is_not_a_whole_token_is_refused() {
        let good = hex_of(0xab);
        let mut garbage_after = format!("{good}\n").into_bytes();
        garbage_after.extend_from_slice(b"x\n");
        let cases: [(&str, Vec<u8>); 7] = [
            ("short", good.as_bytes()[..62].to_vec()),
            ("odd", good.as_bytes()[..63].to_vec()),
            ("long", format!("{good}ab").into_bytes()),
            ("nonhex", format!("{}zz", &good[..62]).into_bytes()),
            ("empty", Vec::new()),
            ("zeros", vec![0; 4096]),
            ("garbage", garbage_after),
        ];
        for (name, bytes) in cases {
            let (_dir, path) = token_file(&format!("kbf-guest-token-{name}"), &bytes);
            let err = read_token(&path).expect_err(name);
            assert_eq!(
                err,
                format!("{} does not hold 64 hex digits", path.display()),
                "{name}"
            );
        }
    }

    /// Proves a token file that cannot be read is reported with its path. Catches a read
    /// error taken for an empty token.
    #[test]
    fn a_token_file_that_cannot_be_read_is_reported() {
        let err =
            read_token(std::path::Path::new("/nonexistent/kbf-guest.token")).expect_err("no file");
        assert!(
            err.starts_with("reading /nonexistent/kbf-guest.token: "),
            "{err}"
        );
    }

    /// Proves `--root-guest` is allowed only for the dial on Linux, over every combination of
    /// system, flag and transport. Catches the flag accepted with a Unix socket (the Mac's
    /// guest would run as root) or off Linux, and the flag's absence refused.
    #[test]
    fn root_guest_is_allowed_only_for_the_dial_on_linux() {
        for is_linux in [false, true] {
            for vsock in [false, true] {
                assert_eq!(root_allowed(is_linux, false, vsock), Ok(()));
                let allowed = is_linux && vsock;
                assert_eq!(root_allowed(is_linux, true, vsock).is_ok(), allowed);
            }
        }
        let err = root_allowed(true, true, false).expect_err("refused");
        assert_eq!(
            err,
            "kbf-guest: --root-guest is only for serve with --vsock-port in a Linux guest"
        );
    }

    /// Proves `--workdir` is allowed only with the dial, over every combination. Catches the
    /// flag accepted with a Unix socket, where the Mac's command would silently work in the
    /// inputs share it was meant to leave.
    #[test]
    fn workdir_is_allowed_only_for_the_dial() {
        for vsock in [false, true] {
            assert_eq!(workdir_allowed(false, vsock), Ok(()));
        }
        assert_eq!(workdir_allowed(true, true), Ok(()));
        assert_eq!(
            workdir_allowed(true, false),
            Err("kbf-guest: --workdir is only for serve with --vsock-port".to_owned())
        );
    }

    /// Proves exactly one transport is accepted. Catches both being taken (the socket
    /// silently winning) and neither (a guest that serves nothing).
    #[test]
    fn exactly_one_transport_is_taken() {
        let socket = PathBuf::from("/s");
        assert_eq!(
            Transport::from_flags(Some(socket.clone()), None),
            Ok(Transport::Unix(socket.clone()))
        );
        assert_eq!(
            Transport::from_flags(None, Some(5002)),
            Ok(Transport::Vsock(5002))
        );
        assert!(Transport::from_flags(Some(socket), Some(5002)).is_err());
        assert!(Transport::from_flags(None, None).is_err());
    }

    /// Proves that off Linux the dial, the disks and a working directory are refused rather
    /// than ignored. Catches a macOS guest that took `--vsock-port` and
    /// served nothing.
    #[cfg(not(target_os = "linux"))]
    #[test]
    fn off_linux_the_dial_and_the_disks_are_refused() {
        let dir = crate::test_dir::TestDir::under(std::env::temp_dir(), "kbf-guest-serve-mac");
        let (_token_dir, token_file) = token_file("kbf-guest-token-mac", hex_of(1).as_bytes());
        let args = |transport, disk: Option<PathBuf>| ServeArgs {
            transport,
            token_file: token_file.clone(),
            inputs: dir.to_path_buf(),
            outputs: dir.to_path_buf(),
            inputs_disk: disk,
            outputs_disk: None,
            workdir: None,
        };
        let refused =
            "--vsock-port, --inputs-disk, --outputs-disk and --workdir run inside a Linux guest";
        assert_eq!(
            serve(args(Transport::Vsock(5002), None)),
            Err(refused.to_owned())
        );
        let socket = Transport::Unix(dir.join("s.sock"));
        assert_eq!(
            serve(args(socket, Some("/dev/x".into()))),
            Err(refused.to_owned())
        );
        let mut with_workdir = args(Transport::Unix(dir.join("w.sock")), None);
        with_workdir.workdir = Some(dir.join("work"));
        assert_eq!(serve(with_workdir), Err(refused.to_owned()));
    }
}
