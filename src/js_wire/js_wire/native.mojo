# =============================================================================
# native.mojo: what a native job is made of: the network it asks for, where an
# input is placed, what an output is, the inputs of its run directory and the
# outputs the agent collects.
#
# The port of crates/js-agent-wire/src/native.rs, less what needs `RunSpec`
# or `JobSpec`. Rust's `native` and `run` read each other; a Mojo package has
# no import cycle, so the two bodies (`NativeSpec` and `RunSpec`) and their
# checks and conversions live in `run.mojo`, and `native::check_job` waits for
# `JobSpec` (it is ported with it).
#
# Every enum here decodes only the values this version knows: an unknown one
# is a `DecodeError`, which inside a reply reads as an unknown command, so an
# agent never runs a job whose confinement it cannot read.
#
# `InputRef` is an enum with data in Rust; here one struct with a tag `kind`
# (`INPUT_STAGE`, `INPUT_MOUNT` or `INPUT_TREE`) and every field of the three
# variants. A field of another variant holds its empty value (an empty string,
# `ReadOnly`, `Fail`). Build one with `InputRef.stage`, `InputRef.mount` or
# `InputRef.tree`.
# =============================================================================

from json import JsonValue

from .codec import (
    DecodeError,
    begin_object,
    def_string,
    def_value,
    end_object,
    expect_object,
    Sep,
    put_string,
    read_string,
    req_string,
    unknown_variant,
    write_string,
)

# The prefix of a program that names an entrypoint of the job's bundle.
comptime BUNDLE_PROGRAM_PREFIX: StaticString = "@bundle/"

# The most bytes an entrypoint name has.
comptime BUNDLE_ENTRYPOINT_MAX: Int = 64

# The tag of `InputRef.stage`: a tree the agent admitted earlier.
comptime INPUT_STAGE: UInt8 = 0
# The tag of `InputRef.mount`: a directory below a configured mount root.
comptime INPUT_MOUNT: UInt8 = 1
# The tag of `InputRef.tree`: the retired tree named by digest.
comptime INPUT_TREE: UInt8 = 2


@fieldwise_init
struct NetworkLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How much network a native job asks for. An absent value is `Off`. It is
    not the level of a container job (`js_types.JobNetwork`), which a native
    job leaves `none`, but three of its values are that level on a Mac:
    `off` is `none`, `on` is `allow-list` and `open` is `open`.

    A Mac agent refuses a start that asks for more than its
    `--native-network` allows and never runs it with less. An agent from
    before `Open` (or `LoopbackUnix`) reads that value as one it does not
    know: the start fails to decode and runs nothing."""

    var _v: UInt8

    # The job level `none`: loopback alone under every `--native-network` but
    # `off`, and no network under `off`.
    comptime Off = NetworkLevel(_v=0)
    # The loopback interface only.
    comptime Loopback = NetworkLevel(_v=1)
    # The loopback interface, and binding and connecting Unix sockets below
    # the run's own directory. A server sends it only to a host that reports
    # the capability `UNIX_SOCKETS`.
    comptime LoopbackUnix = NetworkLevel(_v=2)
    # The network, limited to the endpoints of the pool's packet filter.
    comptime On = NetworkLevel(_v=3)
    # The network with no filter: any address the Mac can reach.
    comptime Open = NetworkLevel(_v=4)

    def name(self) -> StaticString:
        """The wire text: `off`, `loopback`, `loopback_unix`, `on` or
        `open`."""
        if self._v == 0:
            return "off"
        elif self._v == 1:
            return "loopback"
        elif self._v == 2:
            return "loopback_unix"
        elif self._v == 3:
            return "on"
        return "open"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """A level from its wire text; any other text is refused."""
        var text = read_string(v, "NetworkLevel")
        if text == "off":
            return Self.Off
        elif text == "loopback":
            return Self.Loopback
        elif text == "loopback_unix":
            return Self.LoopbackUnix
        elif text == "on":
            return Self.On
        elif text == "open":
            return Self.Open
        raise unknown_variant("NetworkLevel", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct Placement(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether an input is changed by the job. An absent value is
    `ReadOnly`."""

    var _v: UInt8

    # The job reads the input and cannot change it.
    comptime ReadOnly = Placement(_v=0)
    # The job gets its own writable copy.
    comptime Writable = Placement(_v=1)

    def name(self) -> StaticString:
        """The wire text: `read_only` or `writable`."""
        if self._v == 0:
            return "read_only"
        return "writable"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """A placement from its wire text; any other text is refused."""
        var text = read_string(v, "Placement")
        if text == "read_only":
            return Self.ReadOnly
        elif text == "writable":
            return Self.Writable
        raise unknown_variant("Placement", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct OutputKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a declared output is. An absent value is `File`."""

    var _v: UInt8

    # One regular file.
    comptime File = OutputKind(_v=0)
    # A directory and what is below it.
    comptime Dir = OutputKind(_v=1)

    def name(self) -> StaticString:
        """The wire text: `file` or `dir`."""
        if self._v == 0:
            return "file"
        return "dir"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """A kind from its wire text; any other text is refused."""
        var text = read_string(v, "OutputKind")
        if text == "file":
            return Self.File
        elif text == "dir":
            return Self.Dir
        raise unknown_variant("OutputKind", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct TreeUnavailable(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Retired with the tree input, which no server sends: what a tree input
    asked of an agent that could not attach the tree for a reason that is not
    the tree's own. It has no catch-all value: an agent that reads a value it
    does not know fails the decode of that one start. An absent value is
    `Fail`."""

    var _v: UInt8

    # The start was to fail with `TREE_UNAVAILABLE`.
    comptime Fail = TreeUnavailable(_v=0)
    # The job was to start without the tree, its `dest` an empty directory,
    # and stage the inputs itself.
    comptime JobStages = TreeUnavailable(_v=1)

    def name(self) -> StaticString:
        """The wire text: `fail` or `job_stages`."""
        if self._v == 0:
            return "fail"
        return "job_stages"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """A value from its wire text; any other text is refused."""
        var text = read_string(v, "TreeUnavailable")
        if text == "fail":
            return Self.Fail
        elif text == "job_stages":
            return Self.JobStages
        raise unknown_variant("TreeUnavailable", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


def _placement_or_default(v: JsonValue) raises DecodeError -> Placement:
    """The member `placement` of `v`, or `ReadOnly` when it is absent."""
    var given = def_value(v, "placement")
    if given:
        return Placement.from_json(given.value())
    return Placement.ReadOnly


struct InputRef(Copyable, Movable, Equatable):
    """One input made visible inside a native job's run directory, at `dest`.
    The wire form is an object tagged by `type`: `stage`, `mount` or `tree`.
    The fields beside `kind` are those of the variants; see the header."""

    # `INPUT_STAGE`, `INPUT_MOUNT` or `INPUT_TREE`.
    var kind: UInt8
    # Stage: `sha256:` and 64 lower case hex digits, the content digest of a
    # tree the agent admitted earlier.
    var stage_id: String
    # Where it appears: relative, below the exec root, as a mount's `rel`.
    # (A tree's may be empty: the exec root itself, only if writable.)
    var dest: String
    # Stage and tree: whether the job may change it. Absent means read-only.
    var placement: Placement
    # Mount: the root's name, as `Mount.root_name`.
    var root_name: String
    # Mount: the path below the root, as `Mount.rel`; read-only.
    var rel: String
    # Tree (retired): `sha256:` and 64 lower case hex digits. Not a tree of
    # a stage's namespace: the two digests name different things.
    var digest: String
    # Tree: what it asked of an agent that could not attach the tree for a
    # reason that is not the tree's own. Absent means `Fail`.
    var unavailable: TreeUnavailable

    def __init__(
        out self,
        kind: UInt8,
        var stage_id: String,
        var dest: String,
        placement: Placement,
        var root_name: String,
        var rel: String,
        var digest: String,
        unavailable: TreeUnavailable,
    ):
        self.kind = kind
        self.stage_id = stage_id^
        self.dest = dest^
        self.placement = placement
        self.root_name = root_name^
        self.rel = rel^
        self.digest = digest^
        self.unavailable = unavailable

    @staticmethod
    def stage(var stage_id: String, var dest: String, placement: Placement = Placement.ReadOnly) -> Self:
        """A tree the agent admitted earlier, named by its content digest."""
        return Self(INPUT_STAGE, stage_id^, dest^, placement, String(), String(), String(), TreeUnavailable.Fail)

    @staticmethod
    def mount(var root_name: String, var rel: String, var dest: String) -> Self:
        """A directory below one of the agent's configured mount roots,
        read-only."""
        return Self(
            INPUT_MOUNT, String(), dest^, Placement.ReadOnly, root_name^, rel^, String(), TreeUnavailable.Fail
        )

    @staticmethod
    def tree(
        var digest: String,
        var dest: String,
        placement: Placement = Placement.ReadOnly,
        unavailable: TreeUnavailable = TreeUnavailable.Fail,
    ) -> Self:
        """Retired: a tree named by digest, which no server sends. It is
        decoded and validated so that a start holding one reads as it always
        did, and every runtime refuses such a start."""
        return Self(INPUT_TREE, String(), dest^, placement, String(), String(), digest^, unavailable)

    def is_stage(self) -> Bool:
        """Whether this is a stage input."""
        return self.kind == INPUT_STAGE

    def is_mount(self) -> Bool:
        """Whether this is a mount input."""
        return self.kind == INPUT_MOUNT

    def is_tree(self) -> Bool:
        """Whether this is a (retired) tree input."""
        return self.kind == INPUT_TREE

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object tagged by `type` (`stage`, `mount` or `tree`),
        with the members of that variant; `placement` and `unavailable` (and
        a tree's `dest`) default when absent. Any other tag is refused."""
        expect_object(v, "InputRef")
        var tag = req_string(v, "type")
        if tag == "stage":
            return Self.stage(req_string(v, "stage_id"), req_string(v, "dest"), _placement_or_default(v))
        elif tag == "mount":
            return Self.mount(req_string(v, "root_name"), req_string(v, "rel"), req_string(v, "dest"))
        elif tag == "tree":
            var unavailable = TreeUnavailable.Fail
            var given = def_value(v, "unavailable")
            if given:
                unavailable = TreeUnavailable.from_json(given.value())
            return Self.tree(req_string(v, "digest"), def_string(v, "dest"), _placement_or_default(v), unavailable)
        raise unknown_variant("InputRef", tag)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object, `type` first, then the members of the variant
        in declaration order (every one, defaults included)."""
        var sep = begin_object(buf)
        if self.kind == INPUT_STAGE:
            put_string(buf, sep, "type", "stage")
            put_string(buf, sep, "stage_id", self.stage_id)
            put_string(buf, sep, "dest", self.dest)
            self._put_placement(buf, sep)
        elif self.kind == INPUT_MOUNT:
            put_string(buf, sep, "type", "mount")
            put_string(buf, sep, "root_name", self.root_name)
            put_string(buf, sep, "rel", self.rel)
            put_string(buf, sep, "dest", self.dest)
        else:
            put_string(buf, sep, "type", "tree")
            put_string(buf, sep, "digest", self.digest)
            put_string(buf, sep, "dest", self.dest)
            self._put_placement(buf, sep)
            put_string(buf, sep, "unavailable", String(self.unavailable.name()))
        end_object(buf)

    def _put_placement(self, mut buf: List[UInt8], mut sep: Sep):
        """The member `placement`."""
        put_string(buf, sep, "placement", String(self.placement.name()))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.stage_id == other.stage_id
            and self.dest == other.dest
            and self.placement == other.placement
            and self.root_name == other.root_name
            and self.rel == other.rel
            and self.digest == other.digest
            and self.unavailable == other.unavailable
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct OutputSpec(Copyable, Movable, Equatable):
    """One path the agent collects when the job ends."""

    # Relative to the exec root, as a mount's `rel`.
    var path: String
    # A file or a directory. Absent means a file.
    var kind: OutputKind

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `{"path": .., "kind": ..}`; `kind` defaults to a file."""
        expect_object(v, "OutputSpec")
        var kind = OutputKind.File
        var given = def_value(v, "kind")
        if given:
            kind = OutputKind.from_json(given.value())
        return Self(req_string(v, "path"), kind)

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"path":..,"kind":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "path", self.path)
        put_string(buf, sep, "kind", String(self.kind.name()))
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
