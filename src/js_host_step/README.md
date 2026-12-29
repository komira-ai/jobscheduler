# js_host_step

The host-step layer of jobscheduler's host programs, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the port of the
Rust crate `js-host-step`. It is what a program that configures a Linux host does to it, as data: a `Planner` looks at the
host (read only) and records only the steps that would change it, and `execute` prints the plan (the dry run, the default
of every verb built on this package) or carries it out. A second run finds nothing to change and prints `nothing to do`.

- **The host** (`Host`, a trait): the effective user and group, `canonical`, `stat`, `read`, `read_limited`, `write`,
  `mkdir`, `remove` and `run`. Its vocabulary: `Kind`, `Meta`, `Ids`, `Cmd` (`arg`, `add_args`, `as_user`, `line`, `argv`),
  `RunOutput`, `HostError` (a kind and a message) and the constants `DRY_RUN_NOTE`, `NOTHING_TO_DO`, `SYSTEMCTL`, `GETENT`,
  `RUNUSER`, `USERADD`.
- **The plan**: `Account`, `Mode`, `UnitVerb`, `Step` (`Dir`, `File`, `Absent`, `User`, `Unit`, `Run`; `describe` gives its
  line, and what it writes as text names the size of a file's bytes, never the bytes), `Plan`, `Planner` (`dir`, `file`,
  `absent`, `user`, `unit`, `run`, `unit_is`, `service`, `finish`), `ids`, `execute`, `ExecError` and the `Sink` a plan is
  written to (`StringSink`).
- **`RealHost`**: the machine, or a directory standing in for `/` (`RealHost.under`, `RealHost.trusting`). Every change walks
  from the root one component at a time with `openat(O_NOFOLLOW | O_DIRECTORY)`, so a symbolic link in a directory on the way
  is refused instead of followed; a directory is made with `mkdirat`, and mode and owner are set on the open descriptor; a
  file is written to a temporary name in its directory, synced, renamed over the target, and the directory synced. Programs run
  with no shell, no environment and no standard input.
- **`FakeHost`** (`Node`): a file tree in memory and a runner that is fail closed: a command it was not told about is an error
  naming the line. Every test of a verb built on this package uses it.

What differs from the Rust crate: a Rust `&dyn Host` is a generic `H: Host` a call takes as `mut host` (a command run is
recorded), a Rust `io::Result` is a call that `raises HostError`, `Output` is `RunOutput` (the standard library and komira
already have an `Output`), `Cmd.args` is `Cmd.arguments` with the method `add_args`, an owner is `Ids` and not a tuple, and the
plan is written to a `Sink` and not an `io::Write`. The package reads no environment variable.

The examples below are built and run as tests with the package.

## A dry run

A plan names a path, a mode, an owner and a size, never a file's contents, and a dry run changes nothing:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_host_step import Account, DRY_RUN_NOTE, FakeHost, Mode, Planner, StringSink, execute

var host = FakeHost(0)
host.add_user("svc", 900)
var key = List[UInt8]()
key.extend(Span("TOPSECRET".as_bytes()))
var planner = Planner()
assert_true(planner.dir(host, "/srv/x", 0o700, Account("svc", "svc")))
assert_true(planner.file(host, "/srv/x/key", 0o600, Account.root(), key))
var out = StringSink()
execute(planner.finish(), Mode.DRY_RUN, host, out)
assert_equal(
    out.text,
    "DRY-RUN: mkdir /srv/x mode 0700 owner svc:svc\n"
    + "DRY-RUN: write /srv/x/key mode 0600 owner root:root (9 bytes)\n"
    + DRY_RUN_NOTE
    + "\n",
)
assert_false("TOPSECRET" in out.text)
assert_false(Bool(host.node("/srv/x")))
```

## An apply, and the rerun

An apply does each step with the mode and owner asked for; the plan made again afterwards is empty:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_host_step import Account, FakeHost, Kind, Mode, NOTHING_TO_DO, Planner, StringSink, execute

var host = FakeHost(0)
host.add_user("svc", 900)
var body = List[UInt8]()
body.extend(Span("abc".as_bytes()))
var svc = Account("svc", "svc")

var first = Planner()
_ = first.dir(host, "/srv/x", 0o750, svc)
_ = first.file(host, "/srv/x/f", 0o640, svc, body)
var applied = StringSink()
execute(first.finish(), Mode.APPLY, host, applied)
assert_true(applied.text.startswith("+ mkdir /srv/x mode 0750 owner svc:svc\n"))
assert_equal(host.node("/srv/x/f").value().uid, 900)
assert_equal(host.node("/srv/x").value().kind, Kind.DIR)

var second = Planner()
assert_false(second.dir(host, "/srv/x", 0o750, svc))
assert_false(second.file(host, "/srv/x/f", 0o640, svc, body))
var again = StringSink()
execute(second.finish(), Mode.APPLY, host, again)
assert_equal(again.text, NOTHING_TO_DO + "\n")
```

## The real host under a directory

`RealHost.under` takes every path below a directory; a file is written with exactly its mode, and a symbolic link on the way
is refused:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.os import listdir, remove, rmdir, symlink
from std.os.path import realpath
from std.tempfile import mkdtemp

from libc.path_calls import lstat

from js_host_step import Ids, Kind, RealHost

var root = realpath(mkdtemp())
var me = lstat(root).value()
var owner = Ids(Int(me.uid), Int(me.gid))
var host = RealHost.under(root)
var text = List[UInt8]()
text.extend(Span("first".as_bytes()))
host.mkdir("/etc/x", 0o750, owner)
host.write("/etc/x/f", 0o640, owner, text)
var meta = host.stat("/etc/x/f").value()
assert_equal(meta.kind, Kind.FILE)
assert_equal(meta.mode, 0o640)
assert_equal(meta.size, 5)
assert_true(host.read("/etc/x/f").value() == text)
symlink("/etc/x", root + "/link")
var refused = String()
try:
    _ = host.read("/link/f")
except e:
    refused = e.text()
assert_equal(refused, "refused: /link/f: link is a symbolic link; give the real path")
host.remove("/etc/x/f")
remove(root + "/link")
rmdir(root + "/etc/x")
rmdir(root + "/etc")
assert_equal(len(listdir(root)), 0)
rmdir(root)
```
