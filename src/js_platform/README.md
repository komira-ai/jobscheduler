# js_platform

The container platform of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, sections 1.2 and 2.2): the port of the
Rust crate `js-platform`. It keeps the name of a platform (`PlatformId`), what a platform could ever run
(`PlatformCaps`, with `admits` and `union`) and the three required calls of `ContainerPlatform` (`id`, `capabilities`,
`can_ever_serve`). The five calls of a hostless platform's job and the error they answer are not ported: no platform
implements them. The three `BTreeSet`s of the capabilities are `MemberSet`s, kept on komira's `SortedSet`. It is pure:
it reads no clock and opens no socket.

The examples below are built and run as tests with the package.

## What a platform could ever run

`PlatformCaps.admits` says whether a request's operating system, architecture and GPU model are inside the sets. GPU
models are compared by their family, so a request for one variant is admitted by a platform that lists another.

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from js_platform import MemberSet, PlatformCaps
from js_types import Arch, JobNetwork, Os, Requirements, Resources

var oses = MemberSet[Os]()
_ = oses.insert(Os.Linux)
var arches = MemberSet[Arch]()
_ = arches.insert(Arch.X86_64)
var gpus = MemberSet[String]()
_ = gpus.insert("nvidia-a100-sxm4-80gb")
var caps = PlatformCaps.new(oses^, arches^, gpus^, False)

var asked = Requirements(
    resources=Resources.new(1000, UInt64(1) << 30, 1, Optional[String]("nvidia-a100")),
    disk_bytes=None,
    os=Optional[String]("linux"),
    arch=None,
    isa_level=None,
    os_version=None,
    exec=None,
    accelerator=None,
    network=JobNetwork.None_,
    host_ports=List[UInt16](),
    layered_rootfs=False,
    vm_mounts=False,
    mount_providers=List[String](),
)
assert_true(caps.admits(asked))
asked.os = Optional[String]("macos")
assert_false(caps.admits(asked))
```

## A union of two platforms

`union` adds the sets of another platform and offers a whole host when either does.

<!-- mojo-hidden from std.testing import assert_true, assert_equal -->
```mojo
from js_platform import MemberSet, PlatformCaps, PlatformId
from js_types import Arch, Os

var linux = MemberSet[Os]()
_ = linux.insert(Os.Linux)
var mac = MemberSet[Os]()
_ = mac.insert(Os.Macos)
var ours = PlatformCaps.new(linux^, MemberSet[Arch](), MemberSet[String](), False)
var theirs = PlatformCaps.new(mac^, MemberSet[Arch](), MemberSet[String](), True)
var both = ours^.union(theirs)
assert_equal(len(both.os), 2)
assert_true(both.whole_host)
assert_equal(String(PlatformId("ours")), "ours")
```

## A platform behind the trait

A platform is a struct that implements the three required calls of `ContainerPlatform`; a function bounded by the trait
asks any platform the same three questions. Here a platform that could never serve a job answers `False`.

```mojo module
from std.testing import assert_false, assert_true

from js_platform import ContainerPlatform, PlatformCaps, PlatformId
from js_types import JobNetwork, Requirements, Resources


@fieldwise_init
struct Idle(ContainerPlatform, Copyable, Movable):
    def id(self) -> PlatformId:
        return PlatformId("idle")

    def capabilities(self) -> PlatformCaps:
        return PlatformCaps()

    def can_ever_serve(self, r: Requirements) -> Bool:
        return False


def name_of[P: ContainerPlatform](platform: P) -> PlatformId:
    return platform.id()


def caps_of[P: ContainerPlatform](platform: P) -> PlatformCaps:
    return platform.capabilities()


def serves[P: ContainerPlatform](platform: P, r: Requirements) -> Bool:
    return platform.can_ever_serve(r)


def main() raises:
    var asked = Requirements(
        resources=Resources.new(1000, UInt64(1) << 30, 0, Optional[String]()),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )
    assert_true(name_of(Idle()) == PlatformId("idle"))
    assert_true(caps_of(Idle()) == PlatformCaps())
    assert_false(serves(Idle(), asked))
```
