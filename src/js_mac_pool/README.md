# js_mac_pool

The Seatbelt policy and profile of the macOS native pool, and the pool's Xcode catalog and open-file budget, in Mojo
(`docs/design/mojo-jobscheduler.md`, step J35): the port of the Rust crate `js-mac-pool`. It is pure: no clock, no sleep,
no socket, no hashed collection, no pointer in a public signature. It reads the file system only to resolve an Xcode
app, to scan for setuid files and to check a program and the `PATH` directories (through komira's `libc`); the Darwin
calls that run a profile are the callers'.

The examples below are built and run as tests with the package.

## A policy becomes a profile and its parameters

Every path of a policy is a `-D` parameter of the profile, never part of its text.

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_mac_pool import AbsPath, Caps, MountGrant, MountTrees, Net, Policy, Profile, ReadModel, SlotLayout

var layout = SlotLayout(
    AbsPath.parse("/Volumes/work/run"),
    Optional[AbsPath](),
    List[AbsPath](),
    List[AbsPath](),
    List[MountGrant](),
    Optional[MountTrees](),
)
var profile = Profile.for_policy(Policy.base(layout, Caps(Net.off(), ReadModel.Open)))
assert_equal(profile.params()[0].name, "RUN")
assert_equal(profile.params()[0].value, "/Volumes/work/run")
assert_false("/Volumes/work/run" in profile.text())
```

## A path that is not plain, absolute and normal is refused

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_mac_pool import AbsPath, PathError

var refused = False
try:
    _ = AbsPath.parse("/a/../b")
except e:
    refused = e == PathError.not_normal()
assert_true(refused)
```

## The open-file budget of a host

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_mac_pool import HostFiles, NonZeroU32, budget

var host = HostFiles.parse("491520\n10240\n")
var got = budget(host, None, NonZeroU32.new(2))
assert_equal(got.per_process(), UInt64(10240))
```
