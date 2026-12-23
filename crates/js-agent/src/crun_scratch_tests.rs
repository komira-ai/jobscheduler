//! `js-agent crun-scratch` as a command: its command line, what it prints and its exit status,
//! over the host in memory; and the scratch volume flags as the agent's parser reads them.

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::ExitCode;

use clap::Parser;

use super::fake::Fake;
use super::{MOUNT_POINT, VERB, Volume, dispatch, parse, run};
use crate::Cli;

const LINE: [&str; 8] = [
    "js-agent",
    VERB,
    "--flags-file",
    "/etc/js-agent/flags",
    "--hand-image",
    "/var/lib/js-agent-scratch-q.img",
    "--agent-cgroup",
    "/sys/fs/cgroup/jobscheduler.slice/js-agent-crun.service",
];

fn words(words: &[&str]) -> Vec<OsString> {
    words.iter().map(OsString::from).collect()
}

/// The verb's exit status, standard output and standard error over `host`.
fn ran(args: &[&str], host: &Fake) -> (ExitCode, String, String) {
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let code = run(&words(args), &mut out, &mut err, host);
    (
        code,
        String::from_utf8(out).unwrap(),
        String::from_utf8(err).unwrap(),
    )
}

/// The agent's flags `extra` after a server and a pool, as the agent parses them.
fn agent(extra: &[&str]) -> Result<Cli, clap::Error> {
    let mut args = vec![
        "js-agent",
        "--server=https://leases.example:7300",
        "--pool=farm",
    ];
    args.extend_from_slice(extra);
    Cli::try_parse_from(args)
}

/// The package unit's command line is one the verb takes; one without its flags, or with a flag
/// it does not take, is refused with exit status 2 and the usage, and changes nothing.
#[test]
fn the_command_line_names_the_flags_file_the_hand_image_and_the_agent_cgroup() {
    let args = parse(&words(&LINE)).unwrap();
    assert_eq!(args.flags_file, PathBuf::from("/etc/js-agent/flags"));
    assert_eq!(
        args.hand_image,
        PathBuf::from("/var/lib/js-agent-scratch-q.img")
    );
    assert_eq!(
        args.agent_cgroup,
        PathBuf::from("/sys/fs/cgroup/jobscheduler.slice/js-agent-crun.service")
    );
    let host = Fake::new(None);
    let (code, out, err) = ran(&["js-agent", VERB, "--flags-file", "/f"], &host);
    assert_eq!(code, ExitCode::from(2));
    assert!(out.is_empty());
    assert!(
        err.starts_with("error: the following required arguments"),
        "{err}"
    );
    assert!(host.calls().is_empty());
}

/// A host whose flags set no scratch volume (or have no flags file) is left as it is: exit 0,
/// one line, nothing run. Catches a start that makes or mounts anything on the old nodes and the
/// machine image, which have no setting.
#[test]
fn a_host_with_no_volume_setting_is_left_as_it_is() {
    let host = Fake::new(None);
    let (code, out, err) = ran(&LINE, &host);
    assert_eq!(code, ExitCode::SUCCESS);
    assert_eq!(
        out,
        "crun-scratch: /etc/js-agent/flags sets no scratch volume: nothing is changed\n"
    );
    assert!(err.is_empty());
    assert!(host.calls().is_empty());
}

/// A flags file the verb cannot read fails the start with its reason on standard error.
#[test]
fn an_unreadable_flags_file_fails_the_start() {
    let mut host = Fake::new(None);
    host.volume = Err("/etc/js-agent/flags: not a regular file".to_owned());
    let (code, out, err) = ran(&LINE, &host);
    assert_eq!(code, ExitCode::from(1));
    assert!(out.is_empty());
    assert_eq!(
        err,
        "crun-scratch: /etc/js-agent/flags: not a regular file\n"
    );
}

/// An image setting runs the image's rules and prints each line it says; a device setting that
/// fails prints its refusal on standard error and exits 1.
#[test]
fn an_image_setting_is_made_and_a_device_refusal_exits_one() {
    let mut host = Fake::new(Some(Volume::Image {
        path: "/var/lib/js-agent-scratch.img".into(),
        gib: 1,
    }));
    host.mounts_as = Some(Fake::loop_mount(
        "/var/lib/js-agent-scratch.img",
        "rw,prjquota",
    ));
    let (code, out, err) = ran(&LINE, &host);
    assert_eq!(code, ExitCode::SUCCESS, "{err}");
    assert_eq!(
        out,
        format!(
            "crun-scratch: made /var/lib/js-agent-scratch.img: 1 GiB, sparse, XFS\n\
             crun-scratch: mounted /var/lib/js-agent-scratch.img at {MOUNT_POINT} with \
             loop,prjquota\n"
        )
    );
    assert!(err.is_empty());

    let host = Fake::new(Some(Volume::Device("/dev/sdb1".into())));
    let (code, out, err) = ran(&LINE, &host);
    assert_eq!(code, ExitCode::from(1));
    assert!(out.is_empty());
    assert_eq!(
        err,
        format!(
            "crun-scratch: nothing is mounted at {MOUNT_POINT}: the setting names /dev/sdb1, \
             which the host mounts itself (this unit never mounts or formats a partition)\n"
        )
    );
}

/// The dispatch answers the verb alone, and on this machine reads only the flags file it is
/// given: an absent one is no setting.
#[test]
fn the_dispatch_answers_the_verb_alone() {
    let (mut out, mut err) = (Vec::new(), Vec::new());
    assert_eq!(
        dispatch(&words(&["js-agent", "crun-gpu-dropin"]), &mut out, &mut err),
        None
    );
    assert_eq!(dispatch(&words(&["js-agent"]), &mut out, &mut err), None);
    assert!(out.is_empty() && err.is_empty());

    let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "crun-scratch-dispatch");
    let absent = dir.path().join("flags");
    let mut line = LINE.map(str::to_owned).to_vec();
    line[3] = absent.display().to_string();
    let line: Vec<OsString> = line.into_iter().map(OsString::from).collect();
    let code = dispatch(&line, &mut out, &mut err);
    assert_eq!(code, Some(ExitCode::SUCCESS));
    assert_eq!(
        String::from_utf8(out).unwrap(),
        format!(
            "crun-scratch: {} sets no scratch volume: nothing is changed\n",
            absent.display()
        )
    );
    assert!(err.is_empty());
}

/// The agent takes an image with its size, or a device, and either is the volume the verb
/// reads; with none of the flags there is no volume.
#[test]
fn the_agent_takes_an_image_with_its_size_or_a_device() {
    let cli = agent(&[
        "--scratch-image=/var/lib/js-agent-scratch.img",
        "--scratch-image-gib=100",
    ])
    .unwrap();
    assert_eq!(
        cli.os.scratch.volume(),
        Some(Volume::Image {
            path: "/var/lib/js-agent-scratch.img".into(),
            gib: 100
        })
    );
    let cli = agent(&["--scratch-device", "/dev/disk/by-label/scratch"]).unwrap();
    assert_eq!(
        cli.os.scratch.volume(),
        Some(Volume::Device("/dev/disk/by-label/scratch".into()))
    );
    assert_eq!(agent(&[]).unwrap().os.scratch.volume(), None);
}

/// The agent refuses an image without its size, a size without an image, an image beside a
/// device, a size of 0 or one whose bytes do not fit 64 bits, and a path that is not absolute
/// and plain. The config hook parses the flags file as the agent does, so it refuses each too.
#[test]
fn the_agent_refuses_an_image_without_its_size_and_other_wrong_settings() {
    let refused = |extra: &[&str]| agent(extra).unwrap_err();
    let missing = refused(&["--scratch-image=/var/lib/js-agent-scratch.img"]);
    assert_eq!(
        missing.kind(),
        clap::error::ErrorKind::MissingRequiredArgument
    );
    assert!(
        missing.to_string().contains("--scratch-image-gib <GIB>"),
        "{missing}"
    );
    let alone = refused(&["--scratch-image-gib=100"]);
    assert_eq!(
        alone.kind(),
        clap::error::ErrorKind::MissingRequiredArgument
    );
    assert!(
        alone.to_string().contains("--scratch-image <PATH>"),
        "{alone}"
    );
    let both = refused(&[
        "--scratch-image=/var/lib/x.img",
        "--scratch-image-gib=1",
        "--scratch-device=/dev/sdb1",
    ]);
    assert_eq!(both.kind(), clap::error::ErrorKind::ArgumentConflict);
    for gib in ["0", "17179869184"] {
        let wrong = refused(&["--scratch-image=/var/lib/x.img", "--scratch-image-gib", gib]);
        assert_eq!(
            wrong.kind(),
            clap::error::ErrorKind::ValueValidation,
            "{gib}"
        );
    }
    for path in ["var/lib/x.img", "/var/lib/../x.img", "/var/lib//x.img"] {
        let wrong = refused(&["--scratch-device", path]);
        assert_eq!(wrong.kind(), clap::error::ErrorKind::ValueValidation);
        assert!(
            wrong.to_string().contains(&format!(
                "{path:?} is not an absolute path of plain components"
            )),
            "{wrong}"
        );
    }
}
