//! The line protocol across releases (B8): the mounts of `boot`, the booked disk of its size,
//! the outputs of `run_command` and the copy of `collect` are optional. A line of the previous
//! release, without them, parses on this one as a call without them; a line of this release,
//! with them, parses on a reader of the previous release, which skips them.
//!
//! [`previous`] is the previous release's reader: its request and reply types as they were
//! before the fields existed, field for field and with the same serde attributes. The types
//! that did not change (`VmName`, `ExecEnd`, `VmError`) are this release's.

use std::path::PathBuf;

use js_vm_lease::protocol::{Reply, Request};
use js_vm_lease::{
    Collected, ExecEnd, ExecRequest, OutputCopied, OutputCopy, OwnerIds, VmMount, VmMountMode,
    VmName, VmSize,
};

/// The protocol's types as the previous release has them.
mod previous {
    use std::path::PathBuf;

    use js_vm_lease::{ExecEnd, VmError, VmName};
    use serde::{Deserialize, Serialize};

    #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
    pub struct VmSize {
        pub cpus: u32,
        pub memory_mib: u64,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    pub struct ExecRequest {
        pub argv: Vec<String>,
        pub env: Vec<(String, String)>,
        pub timeout_ms: u64,
    }

    #[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
    pub struct Collected {
        pub stdout: Vec<u8>,
        pub stderr: Vec<u8>,
        pub truncated: bool,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    #[serde(tag = "op", rename_all = "snake_case")]
    pub enum Request {
        Clone {
            vm: VmName,
        },
        Boot {
            vm: VmName,
            size: VmSize,
            #[serde(default, skip_serializing_if = "Option::is_none")]
            cgroup: Option<PathBuf>,
        },
        WaitReady {
            vm: VmName,
        },
        RunCommand {
            vm: VmName,
            request: ExecRequest,
        },
        Kill {
            vm: VmName,
        },
        Collect {
            vm: VmName,
            tail_bytes: usize,
        },
        Stop {
            vm: VmName,
        },
        Destroy {
            vm: VmName,
        },
        Leftovers,
    }

    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    #[serde(tag = "reply", rename_all = "snake_case")]
    pub enum Reply {
        Done,
        Ended { end: ExecEnd },
        Collected { output: Collected },
        Names { names: Vec<VmName> },
        Failed { error: VmError },
        Refused { why: String },
    }
}

fn vm(name: &str) -> VmName {
    VmName::new(name).unwrap()
}

const SIZE: VmSize = VmSize {
    cpus: 2,
    memory_mib: 4096,
    disk_bytes: None,
};

/// [`SIZE`] as the previous release has it.
const OLD_SIZE: previous::VmSize = previous::VmSize {
    cpus: 2,
    memory_mib: 4096,
};

/// The mounts of a job with one tree and a put mount.
fn mounts() -> Vec<VmMount> {
    vec![
        VmMount {
            index: 0,
            target: "/work/src".to_owned(),
            no_exec: true,
            mode: VmMountMode::ReadOnly {
                source: PathBuf::from("/srv/trees/a"),
            },
        },
        VmMount {
            index: 1,
            target: "/work/.kbf-out".to_owned(),
            no_exec: false,
            mode: VmMountMode::ReadWrite,
        },
    ]
}

fn copy() -> OutputCopy {
    OutputCopy {
        index: 1,
        outputs: vec!["pack".to_owned()],
        put_dir: PathBuf::from("/srv/put/run-1"),
        owner: OwnerIds {
            uid: 101_000,
            gid: 101_000,
        },
    }
}

fn exec(outputs: Vec<String>) -> ExecRequest {
    ExecRequest {
        argv: vec!["make".to_owned()],
        env: vec![("A".to_owned(), "1".to_owned())],
        timeout_ms: 1000,
        outputs,
    }
}

/// Parses `line` as this release's request.
fn now(line: &str) -> Request {
    serde_json::from_str(line).unwrap()
}

/// Parses `line` as the previous release's request.
fn before(line: &str) -> previous::Request {
    serde_json::from_str(line).unwrap()
}

/// Asserts that each line the previous release writes for the calls that gained a field (a
/// boot, a command, a collect, and the reply to a collect) parses on this release as the same
/// call without the new field, and that this release writes the same call without the field as
/// exactly that line. Catches a new field made required, which would make a new `js-vmm`
/// refuse every line of an agent of the previous release.
#[test]
fn a_line_of_the_previous_release_parses_as_a_call_without_the_new_fields() {
    let old = previous::Request::Boot {
        vm: vm("run-1"),
        size: OLD_SIZE,
        cgroup: Some(PathBuf::from("/sys/fs/cgroup/j/vm-1/vmm")),
    };
    let line = serde_json::to_string(&old).unwrap();
    let boot = Request::Boot {
        vm: vm("run-1"),
        size: SIZE,
        cgroup: Some(PathBuf::from("/sys/fs/cgroup/j/vm-1/vmm")),
        mounts: Vec::new(),
    };
    assert_eq!(now(&line), boot);
    assert_eq!(serde_json::to_string(&boot).unwrap(), line);

    let old = previous::Request::RunCommand {
        vm: vm("run-1"),
        request: previous::ExecRequest {
            argv: vec!["make".to_owned()],
            env: vec![("A".to_owned(), "1".to_owned())],
            timeout_ms: 1000,
        },
    };
    let line = serde_json::to_string(&old).unwrap();
    let run = Request::RunCommand {
        vm: vm("run-1"),
        request: exec(Vec::new()),
    };
    assert_eq!(now(&line), run);
    assert_eq!(serde_json::to_string(&run).unwrap(), line);

    let old = previous::Request::Collect {
        vm: vm("run-1"),
        tail_bytes: 8192,
    };
    let line = serde_json::to_string(&old).unwrap();
    let collect = Request::Collect {
        vm: vm("run-1"),
        tail_bytes: 8192,
        copy: None,
    };
    assert_eq!(now(&line), collect);
    assert_eq!(serde_json::to_string(&collect).unwrap(), line);

    let old = previous::Reply::Collected {
        output: previous::Collected {
            stdout: b"out".to_vec(),
            stderr: b"err".to_vec(),
            truncated: false,
        },
    };
    let line = serde_json::to_string(&old).unwrap();
    let reply = Reply::Collected {
        output: Collected {
            stdout: b"out".to_vec(),
            stderr: b"err".to_vec(),
            truncated: false,
            outputs: Vec::new(),
        },
    };
    assert_eq!(serde_json::from_str::<Reply>(&line).unwrap(), reply);
    assert_eq!(serde_json::to_string(&reply).unwrap(), line);
}

/// Asserts that each line this release writes with the new fields set (a boot with mounts and
/// a booked disk, a command with outputs, a collect with a copy, a reply with how the copies
/// went) parses on the previous release's reader as the call it knew, the new fields skipped. Catches a field that
/// an older reader would refuse (a renamed tag, a changed type of a known field), which would
/// make an older `js-vmm` fail every VM run of a newer agent.
#[test]
fn a_line_with_the_new_fields_parses_on_the_previous_release_which_skips_them() {
    let boot = Request::Boot {
        vm: vm("run-1"),
        size: VmSize {
            disk_bytes: Some(5 << 30),
            ..SIZE
        },
        cgroup: None,
        mounts: mounts(),
    };
    let line = serde_json::to_string(&boot).unwrap();
    assert!(line.contains(r#""mounts":["#), "{line}");
    assert!(line.contains(r#""disk_bytes":5368709120"#), "{line}");
    assert_eq!(
        before(&line),
        previous::Request::Boot {
            vm: vm("run-1"),
            size: OLD_SIZE,
            cgroup: None,
        }
    );
    assert_eq!(now(&line), boot);

    let run = Request::RunCommand {
        vm: vm("run-1"),
        request: exec(vec!["m/1/pack".to_owned()]),
    };
    let line = serde_json::to_string(&run).unwrap();
    assert!(line.contains(r#""outputs":["m/1/pack"]"#), "{line}");
    assert_eq!(
        before(&line),
        previous::Request::RunCommand {
            vm: vm("run-1"),
            request: previous::ExecRequest {
                argv: vec!["make".to_owned()],
                env: vec![("A".to_owned(), "1".to_owned())],
                timeout_ms: 1000,
            },
        }
    );
    assert_eq!(now(&line), run);

    let collect = Request::Collect {
        vm: vm("run-1"),
        tail_bytes: 8192,
        copy: Some(copy()),
    };
    let line = serde_json::to_string(&collect).unwrap();
    assert!(line.contains(r#""copy":{"#), "{line}");
    assert_eq!(
        before(&line),
        previous::Request::Collect {
            vm: vm("run-1"),
            tail_bytes: 8192,
        }
    );
    assert_eq!(now(&line), collect);

    let reply = Reply::Collected {
        output: Collected {
            stdout: b"out".to_vec(),
            stderr: Vec::new(),
            truncated: true,
            outputs: vec![OutputCopied {
                path: "pack".to_owned(),
                error: Some("not a regular file".to_owned()),
            }],
        },
    };
    let line = serde_json::to_string(&reply).unwrap();
    assert_eq!(
        serde_json::from_str::<previous::Reply>(&line).unwrap(),
        previous::Reply::Collected {
            output: previous::Collected {
                stdout: b"out".to_vec(),
                stderr: Vec::new(),
                truncated: true,
            },
        }
    );
    assert_eq!(serde_json::from_str::<Reply>(&line).unwrap(), reply);
}

/// Asserts that the lines of the calls whose fields did not change are the same on both
/// releases, read either way. Catches a change of the protocol's tags or of a field of
/// another call made with the new fields.
#[test]
fn the_calls_that_gained_nothing_read_the_same_on_both_releases() {
    let pairs = [
        (
            Request::Clone { vm: vm("a") },
            previous::Request::Clone { vm: vm("a") },
        ),
        (
            Request::WaitReady { vm: vm("a") },
            previous::Request::WaitReady { vm: vm("a") },
        ),
        (
            Request::Kill { vm: vm("a") },
            previous::Request::Kill { vm: vm("a") },
        ),
        (
            Request::Stop { vm: vm("a") },
            previous::Request::Stop { vm: vm("a") },
        ),
        (
            Request::Destroy { vm: vm("a") },
            previous::Request::Destroy { vm: vm("a") },
        ),
        (Request::Leftovers, previous::Request::Leftovers),
    ];
    for (new, old) in pairs {
        let line = serde_json::to_string(&new).unwrap();
        assert_eq!(line, serde_json::to_string(&old).unwrap());
        assert_eq!(before(&line), old);
        assert_eq!(now(&line), new);
    }
    let ended = Reply::Ended {
        end: ExecEnd::Exited(0),
    };
    let line = serde_json::to_string(&ended).unwrap();
    assert_eq!(
        serde_json::from_str::<previous::Reply>(&line).unwrap(),
        previous::Reply::Ended {
            end: ExecEnd::Exited(0)
        }
    );
}
