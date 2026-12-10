//! The run's mounts and working directory in the Linux guest's boot: when they are made, in
//! which order and with which command lines, what a run that cannot have them is told, and
//! how they are undone before the reboot. Over the recording system and tools of
//! `serve_linux_tests.rs`; the directories are made below a scratch directory and nothing is
//! mounted.

use std::net::Shutdown;
use std::rc::Rc;

use js_guest::mounts::{GuestMount, GuestMountMode, MOUNTS_FILE, MountTable};
use js_guest::wire::{
    End, GuestMsg, HostMsg, Refusal, RunRequest, VERSION, read_frame, write_frame,
};

use super::tests::{
    Boot, Fake, INPUTS_DISK, Log, OUTPUTS_DISK, Recording, TOKEN, counting, dialing, scripted,
    serve_dialed, true_command,
};
use super::*;
use crate::guest_system::CommandSystem;

/// The directory the guest finds its disks in, by drive id.
const DISKS: &str = "/dev/disk/by-id";

/// The error a boot ends with when the host never comes back after its connection ended.
const NO_HOST: &str = "dialing the host on vsock port 5002: the host is not there";

fn mount_at(index: u32, target: &Path, mode: GuestMountMode, no_exec: bool) -> GuestMount {
    GuestMount {
        index,
        target: target.display().to_string(),
        mode,
        no_exec,
    }
}

/// Writes `mounts` as the table in the boot's inputs directory.
fn write_table(boot: &Boot, mounts: Vec<GuestMount>) {
    let text = serde_json::to_string(&MountTable { mounts }).expect("table");
    std::fs::write(boot.args.inputs.join(MOUNTS_FILE), text).expect("table written");
}

/// Serves `args` over one dialed connection that carries `runs`. The host's end stays open
/// until it has read `expect` messages of the guest, then it closes. Returns what the boot
/// ended with and the messages.
fn serve_runs(
    system: &dyn GuestSystem,
    args: ServeArgs,
    runs: Vec<RunRequest>,
    expect: usize,
    log: &Log,
) -> (Result<(), String>, Vec<GuestMsg>) {
    let (mut host, guest) = scripted(None);
    for run in runs {
        write_frame(&mut host, &HostMsg::Run(run).encode()).expect("run");
    }
    let reading = std::thread::spawn(move || {
        let mut said = Vec::new();
        for _ in 0..expect {
            let frame = read_frame(&mut host).expect("a message of the guest");
            said.push(GuestMsg::decode(&frame).expect("a message"));
        }
        // The guest may have closed its end already.
        let _ = host.shutdown(Shutdown::Both);
        said
    });
    let result = serve_dialed(system, args, vec![guest], log, &Rc::default());
    (result, reading.join().expect("the host's reader"))
}

/// What the guest did after its three disk calls, without the dials.
fn after_disks(log: &Log) -> Vec<String> {
    let log = log.borrow();
    log.iter()
        .skip(3)
        .filter(|c| !c.starts_with("dial"))
        .cloned()
        .collect()
}

/// The disk of the read-only mount `index`.
fn disk(index: u32) -> String {
    format!("{DISKS}/virtio-inputs-{index}")
}

fn refused_bad_request(detail: &str) -> GuestMsg {
    GuestMsg::Refused {
        reason: Refusal::BadRequest,
        detail: detail.to_owned(),
    }
}

/// A command that prints its working directory.
fn pwd_command(cwd: &str) -> RunRequest {
    RunRequest {
        argv: vec!["/bin/sh".into(), "-c".into(), "pwd".into()],
        env: vec![("PATH".into(), "/usr/bin:/bin".into())],
        cwd: cwd.into(),
        ..RunRequest::default()
    }
}

/// Proves the run's mounts are made in order of target, parents first, however the table
/// lists them: a read-only mount is a disk found by its drive id, `noexec` only when the
/// table says so, and the read-write mount is a new directory of the outputs disk bound at
/// its target; then the working directory; and that all of it exists when the command starts
/// (the command tests for its directories) and is undone in the reverse order before the
/// outputs are unmounted and the guest reboots. Catches a child mounted before its parent
/// (hidden by it), the put mount bound from the wrong directory, a mount made after the
/// command started, and the outputs disk left busy by a bind at the reboot.
#[test]
fn mounts_are_made_parents_first_before_the_command_and_undone_in_reverse() {
    let mut boot = Boot::new(Transport::Vsock(5002));
    let (work, deep, put) = (
        boot.under("work"),
        boot.under("work/deep"),
        boot.under("work/put"),
    );
    boot.args.workdir = Some(work.clone());
    write_table(
        &boot,
        vec![
            mount_at(2, &put, GuestMountMode::ReadWrite, false),
            mount_at(1, &deep, GuestMountMode::ReadOnly, false),
            mount_at(0, &work, GuestMountMode::ReadOnly, true),
        ],
    );
    let outputs = boot.args.outputs.clone();
    let mut command = true_command();
    let script = format!("test -d {} && test -d {}", deep.display(), put.display());
    command.argv = vec!["/bin/sh".into(), "-c".into(), script];
    let log = Log::default();
    let system = Fake::new(&log);
    let (result, messages) = serve_runs(&system, boot.args, vec![command], 3, &log);

    assert_eq!(result, Ok(()));
    let (w, d, p) = (work.display(), deep.display(), put.display());
    let o = outputs.display();
    assert_eq!(
        after_disks(&log),
        [
            format!("mkdir {w}"),
            format!("mount-tree {} {w} noexec", disk(0)),
            format!("mkdir {d}"),
            format!("mount-tree {} {d}", disk(1)),
            format!("mkdir {p}"),
            format!("mkdir {o}/m/2"),
            format!("bind {o}/m/2 {p}"),
            format!("mkdir {w}"),
            "sync".to_owned(),
            format!("umount {p}"),
            format!("umount {d}"),
            format!("umount {w}"),
            format!("umount {o}"),
            "reboot".to_owned(),
        ]
    );
    assert!(
        matches!(messages[1], GuestMsg::Started { .. }),
        "{messages:?}"
    );
    assert!(matches!(&messages[2], GuestMsg::Exited(e) if e.end == End::Exited(0)));
    assert_eq!(messages.len(), 3);
}

/// Proves that, given a working directory that no mount gives, the guest makes it and an
/// empty `cwd` is that directory, and a relative `cwd` lies below it. Catches a command that
/// runs in the inputs share when a working directory was set, and a working directory
/// that is not made.
#[test]
fn the_command_runs_in_the_workdir_and_a_relative_cwd_lies_below_it() {
    for (cwd, below) in [("", ""), ("sub", "sub")] {
        let mut boot = Boot::new(Transport::Vsock(5002));
        let work = boot.under("work");
        boot.args.workdir = Some(work.clone());
        if !below.is_empty() {
            std::fs::create_dir_all(work.join(below)).expect("a directory a mount gave");
        }
        let stdout = boot.args.outputs.join("stdout");
        let log = Log::default();
        let system = Fake::new(&log);
        let (result, messages) = serve_runs(&system, boot.args, vec![pwd_command(cwd)], 3, &log);

        assert_eq!(result, Ok(()));
        assert!(matches!(&messages[2], GuestMsg::Exited(e) if e.end == End::Exited(0)));
        let want = work.join(below).canonicalize().expect("canonical");
        let said = std::fs::read_to_string(stdout).expect("stdout");
        assert_eq!(said, format!("{}\n", want.display()), "cwd {cwd:?}");
        assert_eq!(after_disks(&log)[0], format!("mkdir {}", work.display()));
    }
}

/// Proves that without a working directory the guest works as it did: the command runs in
/// the inputs share, no directory is made, and the boot ends as before. Catches a
/// working directory that is made or used by default.
#[test]
fn without_a_workdir_the_command_runs_in_the_inputs_share() {
    let boot = Boot::new(Transport::Vsock(5002));
    let (inputs, outputs) = (boot.args.inputs.clone(), boot.args.outputs.clone());
    let log = Log::default();
    let system = Fake::new(&log);
    let (result, _) = serve_runs(&system, boot.args, vec![pwd_command("")], 3, &log);

    assert_eq!(result, Ok(()));
    let said = std::fs::read_to_string(outputs.join("stdout")).expect("stdout");
    let want = inputs.canonicalize().expect("canonical");
    assert_eq!(said, format!("{}\n", want.display()));
    assert_eq!(
        after_disks(&log),
        [
            "sync".to_owned(),
            format!("umount {}", outputs.display()),
            "reboot".to_owned()
        ]
    );
}

/// Proves a request refused by what it holds (no program, a `cwd` that is no directory) does
/// not use the boot's run, and the mounts are made once however many requests come before
/// the one that runs. Catches mounts made twice (the second mount fails on a busy target),
/// and a refusal that ends the boot.
#[test]
fn refused_requests_leave_the_mounts_to_be_made_once_for_the_run_that_starts() {
    let mut boot = Boot::new(Transport::Vsock(5002));
    let work = boot.under("work");
    boot.args.workdir = Some(work.clone());
    write_table(
        &boot,
        vec![mount_at(0, &work, GuestMountMode::ReadOnly, false)],
    );
    let mut no_program = true_command();
    no_program.argv.clear();
    let mut no_cwd = true_command();
    no_cwd.cwd = "absent".into();
    let log = Log::default();
    let system = Fake::new(&log);
    let runs = vec![no_program, no_cwd, true_command()];
    let (result, messages) = serve_runs(&system, boot.args, runs, 5, &log);

    assert_eq!(result, Ok(()));
    assert_eq!(messages[1], refused_bad_request("argv is empty"));
    assert_eq!(
        messages[2],
        refused_bad_request(
            "cwd \"absent\" is not a directory inside the command's base directory"
        )
    );
    assert!(
        matches!(messages[3], GuestMsg::Started { .. }),
        "{messages:?}"
    );
    let log = log.borrow();
    assert_eq!(
        log.iter().filter(|c| c.starts_with("mount-tree")).count(),
        1
    );
    assert_eq!(log.last().map(String::as_str), Some("reboot"));
}

/// Proves a table that cannot be read refuses every run as a bad request naming the table,
/// and the boot neither mounts nor reboots: a table with a text that is not one, and a table
/// that mounts over the guest's own `/inputs`. Catches a run that starts without the
/// mounts its job asked for, and a refusal that reboots the guest.
#[test]
fn a_table_that_cannot_be_read_refuses_every_run_and_mounts_nothing() {
    let reserved = r#"{"mounts":[{"index":0,"target":"/inputs/x","mode":"read_only"}]}"#;
    for (text, exact) in [
        (
            reserved,
            Some(
                "reading the mount table: mount 0: target \"/inputs/x\" is at or below the guest's /inputs",
            ),
        ),
        ("not json", None),
    ] {
        let mut boot = Boot::new(Transport::Vsock(5002));
        boot.args.workdir = Some(boot.under("work"));
        std::fs::write(boot.args.inputs.join(MOUNTS_FILE), text).expect("table written");
        let log = Log::default();
        let system = Fake::new(&log);
        let runs = vec![true_command(), true_command()];
        let (result, messages) = serve_runs(&system, boot.args, runs, 3, &log);

        assert_eq!(result, Err(NO_HOST.to_owned()));
        assert_eq!(messages.len(), 3, "{messages:?}");
        assert_eq!(messages[1], messages[2]);
        let GuestMsg::Refused { reason, detail } = &messages[1] else {
            panic!("not refused: {messages:?}");
        };
        assert_eq!(*reason, Refusal::BadRequest);
        match exact {
            Some(exact) => assert_eq!(detail, exact),
            None => {
                assert!(detail.starts_with("reading the mount table: "), "{detail}");
                assert!(detail.contains("is not a mount table"), "{detail}");
            }
        }
        assert_eq!(after_disks(&log), Vec::<String>::new());
    }
}

/// Proves each step of a mount that fails refuses the run as a bad request naming the mount
/// (or the working directory), stops there with nothing after it, is not retried by the next
/// request (which gets the same answer), and does not reboot the guest. Catches a failed
/// mount that lets the command start, one that is tried again, and a failure that names no
/// mount.
#[test]
fn a_mount_that_fails_refuses_the_run_and_is_not_tried_again() {
    for step in [
        "mkdir-ro-target",
        "mount-ro",
        "mkdir-outputs-dir",
        "mkdir-put-target",
        "bind",
        "mkdir-workdir",
    ] {
        let mut boot = Boot::new(Transport::Vsock(5002));
        let (ro, put, work) = (boot.under("ro"), boot.under("put"), boot.under("work"));
        let m1 = boot.args.outputs.join("m/1");
        boot.args.workdir = Some(work.clone());
        write_table(
            &boot,
            vec![
                mount_at(0, &ro, GuestMountMode::ReadOnly, false),
                mount_at(1, &put, GuestMountMode::ReadWrite, false),
            ],
        );
        let (failing, detail) = match step {
            "mkdir-ro-target" => (format!("mkdir {}", ro.display()), mounting(0, &ro)),
            "mount-ro" => ("mount-tree".to_owned(), mounting(0, &ro)),
            "mkdir-outputs-dir" => (format!("mkdir {}", m1.display()), mounting(1, &put)),
            "mkdir-put-target" => (format!("mkdir {}", put.display()), mounting(1, &put)),
            "bind" => ("bind".to_owned(), mounting(1, &put)),
            _ => (
                format!("mkdir {}", work.display()),
                "the working directory: refused".to_owned(),
            ),
        };
        let log = Log::default();
        let system = Fake::new(&log).failing(failing.as_str());
        let runs = vec![true_command(), true_command()];
        let (result, messages) = serve_runs(&system, boot.args, runs, 3, &log);

        assert_eq!(result, Err(NO_HOST.to_owned()), "{step}");
        assert_eq!(
            messages[1..],
            [refused_bad_request(&detail), refused_bad_request(&detail)],
            "{step}"
        );
        let calls = after_disks(&log);
        assert!(
            calls.last().is_some_and(|c| c.starts_with(&failing)),
            "{calls:?}"
        );
        assert_eq!(calls.iter().filter(|c| c.starts_with(&failing)).count(), 1);
        assert!(!calls.contains(&"reboot".to_owned()), "{calls:?}");
    }
}

/// The refusal of a failed step of the mount `index` at `target`.
fn mounting(index: u32, target: &Path) -> String {
    format!("mounting {index} at {}: refused", target.display())
}

/// Proves an unmount that fails at the end of the boot is reported and the others and the
/// reboot still follow, in the reverse order. Catches an end of the boot that stops at the
/// first mount that is busy, where the guest would stay up and the host's wait would run to
/// its limit.
#[test]
fn a_mount_that_cannot_be_unmounted_does_not_keep_the_guest_from_rebooting() {
    let boot = Boot::new(Transport::Vsock(5002));
    let (work, deep) = (boot.under("work"), boot.under("work/deep"));
    write_table(
        &boot,
        vec![
            mount_at(0, &work, GuestMountMode::ReadOnly, false),
            mount_at(1, &deep, GuestMountMode::ReadOnly, false),
        ],
    );
    let outputs = boot.args.outputs.display().to_string();
    let log = Log::default();
    let system = Fake::new(&log).failing(format!("umount {}", deep.display()));
    let (result, _) = serve_runs(&system, boot.args, vec![true_command()], 3, &log);

    assert_eq!(result, Ok(()));
    let calls = after_disks(&log);
    assert_eq!(
        calls[calls.len() - 5..],
        [
            "sync".to_owned(),
            format!("umount {}", deep.display()),
            format!("umount {}", work.display()),
            format!("umount {outputs}"),
            "reboot".to_owned(),
        ]
    );
}

/// Proves the command lines of a boot with mounts are the guest's own tools, and what they
/// do: a read-only mount of the disk by drive id with `ro,nosuid,nodev` (and `noexec` when
/// the table says so), a plain bind of the outputs directory, unmounts in reverse before the
/// outputs, the directories really made, and no token on any line. Catches a mount of
/// the wrong device or without `nosuid` and `nodev`, a bind that is read-only, and a token
/// passed to a program.
#[test]
fn the_command_lines_of_a_boot_with_mounts_are_the_guests_tools() {
    let mut boot = Boot::new(Transport::Vsock(5002));
    let (ro, put, work) = (boot.under("ro"), boot.under("put"), boot.under("work"));
    boot.args.workdir = Some(work.clone());
    write_table(
        &boot,
        vec![
            mount_at(0, &ro, GuestMountMode::ReadOnly, true),
            mount_at(1, &put, GuestMountMode::ReadWrite, false),
        ],
    );
    let (inputs, outputs) = (boot.args.inputs.clone(), boot.args.outputs.clone());
    let log = Log::default();
    let system = CommandSystem(Recording::default());
    let (result, _) = serve_runs(&system, boot.args, vec![true_command()], 3, &log);

    assert_eq!(result, Ok(()));
    let (i, o) = (inputs.display(), outputs.display());
    let lines = system.0.0.borrow();
    assert_eq!(
        *lines,
        [
            format!("mount -t ext4 -o ro {INPUTS_DISK} {i}"),
            format!("mkfs.ext4 -F -q {OUTPUTS_DISK}"),
            format!("mount -t ext4 {OUTPUTS_DISK} {o}"),
            format!("mount --bind {o}/m/1 {}", put.display()),
            format!(
                "mount -t ext4 -o ro,nosuid,nodev,noexec {} {}",
                disk(0),
                ro.display()
            ),
            "sync".to_owned(),
            format!("umount {}", ro.display()),
            format!("umount {}", put.display()),
            format!("umount {o}"),
            "systemctl reboot".to_owned(),
        ]
    );
    for made in [&ro, &put, &work, &outputs.join("m/1")] {
        assert!(made.is_dir(), "{} was not made", made.display());
    }
    for line in lines.iter() {
        assert!(!line.contains(&hex::encode(TOKEN)), "{line}");
    }
}

/// Proves a Unix socket served by a Linux guest reads no table, makes no mount and no
/// working directory, even with a table that could not be read and a working directory given:
/// the command is started. Catches the Mac path taking the Linux guest's mounts.
#[test]
fn a_unix_socket_boot_makes_no_mounts_and_no_workdir() {
    let mut boot = Boot::new(Transport::Unix(PathBuf::from("/unused/by/the/fake")));
    let work = boot.under("work");
    boot.args.workdir = Some(work.clone());
    std::fs::write(boot.args.inputs.join(MOUNTS_FILE), "not json").expect("table written");
    let socket = boot.args.inputs.with_file_name("agent.sock");
    let listener = UnixListener::bind(&socket).expect("bind");
    let mut host = UnixStream::connect(&socket).expect("connect");
    let hello = HostMsg::Hello {
        version: VERSION,
        token: TOKEN,
    };
    write_frame(&mut host, &hello.encode()).expect("hello");
    write_frame(&mut host, &HostMsg::Run(true_command()).encode()).expect("run");
    drop(host);

    let started = boot.args.outputs.join("stdout");
    let log = Log::default();
    let system = Fake::new(&log);
    let mut links = Links {
        bind: Box::new(move |_| Ok(listener.try_clone().expect("clone"))),
        dial: Box::new(dialing(vec![], &log)),
        pause: counting(&Rc::default()),
    };
    serve(&system, boot.args, TOKEN, &mut links).expect("served");

    assert_eq!(log.borrow().len(), 3, "{:?}", log.borrow());
    assert!(!work.exists());
    assert!(started.exists(), "the command was not started");
}
