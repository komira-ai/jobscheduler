# =============================================================================
# launch.mojo: the launch side's records: the names and ids of instances, the
# image a boot disk is made from, the status an instance is in, the labels that
# mark what this scheduler launched, the request that inserts an instance, and
# the zone operation the cloud answers a change with. They are the package's
# own words; the cloud's JSON is read into them once, by the client of the
# port.
#
# The port of `launch.rs` of the Rust crate js-provider-gce. A name or an id
# that may be refused is built by a static `new` that answers an `Optional`.
# `Page<Instance>` is `InstancePage` (no generic is needed), and a duration is
# whole seconds.
# =============================================================================

from crypto import hex_lower, sha256_string
from js_elastic import AcquireId, HostRef, HostStatus, SchedulerId

from .error import ErrorReason
from .model import AttachedAccelerator, MachineTypeName, Project, Zone

# The label that holds the id of the scheduler that launched the instance, in
# the label grammar (`label_value`).
comptime SCHEDULER_LABEL = "js-scheduler"

# The label that holds the id of the acquire the instance was launched for, in
# the label grammar (`label_value`).
comptime ACQUIRE_LABEL = "js-acquire-id"

# The prefix of the key of a label made from one of the acquire's labels.
comptime LABEL_PREFIX = "js-label-"

# The key of the metadata item that holds the boot payload: `user-data`, the
# key cloud-init's Compute Engine data source reads its user data from.
comptime PAYLOAD_KEY = "user-data"

# The longest name, label key and label value the cloud takes.
comptime MAX_NAME: Int = 63

# The longest instance id: the cloud's ids are unsigned 64-bit numbers, at most
# 20 digits.
comptime _MAX_ID_DIGITS: Int = 20

# The largest 64-bit number, the largest 20-digit id.
comptime _MAX_ID = "18446744073709551615"

# The first character of a label value that is a hash of the id, not the id.
comptime _HASHED: UInt8 = 0x5F

# The longest unknown status kept.
comptime _STATUS_KEPT: Int = 40


def _lower(b: UInt8) -> Bool:
    """Whether `b` is a lower-case ASCII letter."""
    return b >= 0x61 and b <= 0x7A


def _digit(b: UInt8) -> Bool:
    """Whether `b` is an ASCII digit."""
    return b >= 0x30 and b <= 0x39


def _plain_value_byte(b: UInt8) -> Bool:
    """The characters of a label value written as it is; a value written as a
    hash starts with `_`, which is not one of them."""
    return _lower(b) or _digit(b) or b == 0x2D


def label_value(id: String) -> String:
    """The value a label carries for the id `id` (a scheduler id or an acquire
    id): the id as it is when it is at most 63 lower-case letters, digits and
    `-`; otherwise `_` and the first 62 lower-case hexadecimal digits of the
    SHA-256 of the id. Either way it is a value of the label grammar, and two
    ids never share a value: a value written as it is holds no `_`, and a
    hashed one starts with it."""
    var plain = id.byte_length() <= MAX_NAME
    if plain:
        for b in id.as_bytes():
            if not _plain_value_byte(b):
                plain = False
                break
    if plain:
        return id
    var digest = sha256_string(id)
    var hex = hex_lower(Span(digest))
    return "_" + String(hex[byte = 0 : MAX_NAME - 1])


def id_of_label(value: String) -> Optional[String]:
    """The id a label value of `label_value` was made from, when the value
    holds it as it is; nothing for a hashed value, which no longer holds
    it."""
    var bytes = value.as_bytes()
    if len(bytes) > 0 and bytes[0] == _HASHED:
        return Optional[String]()
    return Optional[String](value)


def is_label_value(text: String) -> Bool:
    """Whether `text` is a value of the label grammar: at most 63 lower-case
    letters, digits, `_` and `-`, possibly none."""
    if text.byte_length() > MAX_NAME:
        return False
    for b in text.as_bytes():
        if not (_plain_value_byte(b) or b == _HASHED):
            return False
    return True


def is_label_key(text: String) -> Bool:
    """Whether `text` is a key of the label grammar: 1 to 63 lower-case
    letters, digits, `_` and `-`, starting with a letter."""
    var bytes = text.as_bytes()
    return len(bytes) > 0 and _lower(bytes[0]) and is_label_value(text)


def is_resource_name(text: String) -> Bool:
    """Whether `text` is a name of the cloud's resource grammar: 1 to 63
    lower-case letters, digits and `-`, starting with a letter and not ending
    with `-`."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    if n < 1 or n > MAX_NAME:
        return False
    if not _lower(bytes[0]) or bytes[n - 1] == 0x2D:
        return False
    for b in bytes:
        if not _plain_value_byte(b):
            return False
    return True


struct InstanceName(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of an instance, as the cloud's resource grammar has it
    (`is_resource_name`). Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The name `text`, or nothing when it is not a name of the resource
        grammar."""
        if is_resource_name(text):
            return Optional[Self](Self(_checked=text))
        return Optional[Self]()

    def as_str(self) -> String:
        """The name as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name's text."""
        writer.write(self._text)


struct InstanceId(Copyable, Movable, Equatable, Comparable, Writable):
    """The cloud's id of an instance: an unsigned 64-bit number written in
    decimal, with no leading zero. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The id `text`, or nothing when it is not 1 to 20 decimal digits
        with no leading zero that fit 64 bits."""
        var bytes = text.as_bytes()
        var n = len(bytes)
        if n < 1 or n > _MAX_ID_DIGITS or bytes[0] == 0x30:
            return Optional[Self]()
        for b in bytes:
            if not _digit(b):
                return Optional[Self]()
        if n == _MAX_ID_DIGITS and text > String(_MAX_ID):
            return Optional[Self]()
        return Optional[Self](Self(_checked=text))

    @staticmethod
    def numbered(n: UInt64) -> Self:
        """The id of the `n`th instance the fake cloud inserts (the first for
        zero)."""
        if n == 0:
            return Self(_checked="1")
        return Self(_checked=String(n))

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        # Both are decimal numbers with no leading zero: the shorter is smaller.
        var a = self._text.byte_length()
        var b = other._text.byte_length()
        if a != b:
            return a < b
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self == other or self < other

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return self == other or other < self

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id's text."""
        writer.write(self._text)


struct InstanceKey(Copyable, Movable, Equatable):
    """Which instance of a zone a call names: by its name, or by its id (the
    `instance` parameter of `instances.get` and `instances.delete` takes
    either)."""

    # Whether the key is the id (otherwise the name).
    var by_id: Bool
    var _text: String

    def __init__(out self, by_id: Bool, var text: String):
        self.by_id = by_id
        self._text = text^

    @staticmethod
    def Name(var name: InstanceName) -> Self:
        """By name."""
        return Self(False, name.as_str())

    @staticmethod
    def Id(var id: InstanceId) -> Self:
        """By id."""
        return Self(True, id.as_str())

    def as_str(self) -> String:
        """The key as the path of a call writes it."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self.by_id == other.by_id and self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct InstanceRef(Copyable, Movable, Equatable):
    """One instance of one zone of one project, as `instances.get` and
    `instances.delete` name it."""

    # The project.
    var project: Project
    # The zone.
    var zone: Zone
    # The instance.
    var instance: InstanceKey

    def __eq__(self, other: Self) -> Bool:
        return self.project == other.project and self.zone == other.zone and self.instance == other.instance

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def host_ref(zone: Zone, id: InstanceId) -> HostRef:
    """The scheduler's reference to an instance: `<zone>/<id>`, such as
    `us-central1-a/1234567890123456789`. The id never names another instance,
    so a stale reference can never reach a newer instance of the same name."""
    return HostRef(zone.as_str() + "/" + id.as_str())


def parse_host_ref(reference: HostRef) -> Optional[Tuple[Zone, InstanceId]]:
    """The zone and id a reference of `host_ref` names, or nothing for text
    that is not one."""
    var text = reference.as_str()
    var bytes = text.as_bytes()
    var slash = -1
    for i in range(len(bytes)):
        if bytes[i] == 0x2F:
            slash = i
            break
    if slash < 0:
        return Optional[Tuple[Zone, InstanceId]]()
    var id = InstanceId.new(String(unsafe_from_utf8=bytes[slash + 1 :]))
    if not id:
        return Optional[Tuple[Zone, InstanceId]]()
    try:
        var zone = Zone.new(String(unsafe_from_utf8=bytes[0:slash]))
        return Optional[Tuple[Zone, InstanceId]]((zone^, id.take()))
    except:
        return Optional[Tuple[Zone, InstanceId]]()


struct ImagePath(Copyable, Movable, Equatable, Comparable, Writable):
    """A machine image a boot disk is made from: a global image of a project
    (`projects/<project>/global/images/<image>`) or the newest image of a
    family (`projects/<project>/global/images/family/<family>`), as
    `initializeParams.sourceImage` takes it. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) -> Optional[Self]:
        """The path `text`, or nothing when it is neither form: `projects/`, a
        project id, `/global/images/`, then an image name or `family/` and a
        family name, each of the resource grammar."""
        var none = Optional[Self]()
        if not text.startswith("projects/"):
            return none^
        var rest = String(text[byte = 9 : text.byte_length()])
        var bytes = rest.as_bytes()
        var slash = -1
        for i in range(len(bytes)):
            if bytes[i] == 0x2F:
                slash = i
                break
        if slash < 0:
            return none^
        try:
            _ = Project.new(String(unsafe_from_utf8=bytes[0:slash]))
        except:
            return none^
        var tail = String(unsafe_from_utf8=bytes[slash + 1 :])
        if not tail.startswith("global/images/"):
            return none^
        var name = String(tail[byte = 14 : tail.byte_length()])
        if name.startswith("family/"):
            var family = String(name[byte = 7 : name.byte_length()])
            name = family^
        if not is_resource_name(name):
            return none^
        return Optional[Self](Self(_checked=text))

    def as_str(self) -> String:
        """The path as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the path's text."""
        writer.write(self._text)


def _status_names() -> List[String]:
    """The statuses the cloud documents, by name, in the order of the tags of
    `InstanceStatus`."""
    return [
        "PROVISIONING",
        "STAGING",
        "RUNNING",
        "STOPPING",
        "STOPPED",
        "SUSPENDING",
        "SUSPENDED",
        "TERMINATED",
        "REPAIRING",
    ]


struct InstanceStatus(Copyable, Movable, Equatable):
    """The status of an instance, as the `status` of an instance resource
    spells it: one of the nine the cloud documents, or `Other` with the text of
    a status this release does not know (printable ASCII only, at most 40
    characters)."""

    var _tag: Int
    var _text: String

    def __init__(out self, tag: Int, var text: String):
        self._tag = tag
        self._text = text^

    @staticmethod
    def Provisioning() -> Self:
        """`PROVISIONING`: resources are being allocated."""
        return Self(0, String())

    @staticmethod
    def Staging() -> Self:
        """`STAGING`: resources are acquired and the instance is being
        prepared to boot."""
        return Self(1, String())

    @staticmethod
    def Running() -> Self:
        """`RUNNING`."""
        return Self(2, String())

    @staticmethod
    def Stopping() -> Self:
        """`STOPPING`: being stopped or deleted."""
        return Self(3, String())

    @staticmethod
    def Stopped() -> Self:
        """`STOPPED`."""
        return Self(4, String())

    @staticmethod
    def Suspending() -> Self:
        """`SUSPENDING`."""
        return Self(5, String())

    @staticmethod
    def Suspended() -> Self:
        """`SUSPENDED`."""
        return Self(6, String())

    @staticmethod
    def Terminated() -> Self:
        """`TERMINATED`: stopped, or ended by the cloud; it still exists."""
        return Self(7, String())

    @staticmethod
    def Repairing() -> Self:
        """`REPAIRING`: the cloud is repairing it after an internal error."""
        return Self(8, String())

    @staticmethod
    def Other(var text: String) -> Self:
        """A status this release does not know, as given."""
        return Self(9, text^)

    @staticmethod
    def parse(text: String) -> Self:
        """The status the cloud calls `text`; a name this release does not
        know is `Other` with its printable ASCII characters, at most 40."""
        var names = _status_names()
        for tag in range(len(names)):
            if names[tag] == text:
                return Self(tag, String())
        var kept = List[UInt8]()
        for b in text.as_bytes():
            if len(kept) >= _STATUS_KEPT:
                break
            if b >= 0x21 and b <= 0x7E:
                kept.append(b)
        return Self.Other(String(unsafe_from_utf8=Span(kept)))

    def status(self) -> HostStatus:
        """The status the scheduler reads this as. `PROVISIONING`, `STAGING`
        and `REPAIRING` are booting; `RUNNING` is active; `STOPPING` and
        `SUSPENDING` are terminating; `TERMINATED`, `STOPPED` and `SUSPENDED`
        are terminated: this provider never stops or suspends an instance, and
        one stopped or suspended by someone else runs no work. An unknown
        status is the scheduler's unknown, a machine that exists and may
        bill."""
        if self._tag == 0 or self._tag == 1 or self._tag == 8:
            return HostStatus.Booting()
        if self._tag == 2:
            return HostStatus.Active()
        if self._tag == 3 or self._tag == 5:
            return HostStatus.Terminating()
        if self._tag == 9:
            return HostStatus.Unknown(self._text)
        return HostStatus.Terminated()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Label(Copyable, Movable, Equatable, Comparable):
    """One label of an instance."""

    # The key.
    var key: String
    # The value.
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.key != other.key:
            return self.key < other.key
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self == other or self < other

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return self == other or other < self


@fieldwise_init
struct Instance(Copyable, Movable, Equatable):
    """One instance, as `instances.get` and `instances.aggregatedList` give
    it."""

    # `id`.
    var id: InstanceId
    # `name`.
    var name: String
    # `status`.
    var status: InstanceStatus
    # `labels`.
    var labels: List[Label]
    # `machineType`: the type's name, not its URL.
    var machine_type: MachineTypeName
    # `zone`: the zone's name, not its URL.
    var zone: Zone

    def label(self, key: String) -> Optional[String]:
        """The value of the label `key`, if the instance has one."""
        for i in range(len(self.labels)):
            if self.labels[i].key == key:
                return Optional[String](self.labels[i].value)
        return Optional[String]()

    def host_ref(self) -> HostRef:
        """The scheduler's reference to the instance."""
        return host_ref(self.zone, self.id)

    def __eq__(self, other: Self) -> Bool:
        if (
            self.id != other.id
            or self.name != other.name
            or self.status != other.status
            or self.machine_type != other.machine_type
            or self.zone != other.zone
            or len(self.labels) != len(other.labels)
        ):
            return False
        for i in range(len(self.labels)):
            if self.labels[i] != other.labels[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct ProvisioningModel(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The provisioning model of an instance (`scheduling.provisioningModel`)."""

    var _v: UInt8

    # `STANDARD`.
    comptime Standard = ProvisioningModel(_v=0)
    # `SPOT`: the cloud may preempt it.
    comptime Spot = ProvisioningModel(_v=1)

    def name(self) -> String:
        """The model as the API spells it."""
        if self._v == 0:
            return "STANDARD"
        return "SPOT"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct HostMaintenance(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What the cloud does on a host maintenance event
    (`scheduling.onHostMaintenance`)."""

    var _v: UInt8

    # `TERMINATE`: the instance is stopped, and it is not moved to another
    # host.
    comptime Terminate = HostMaintenance(_v=0)

    def name(self) -> String:
        """The setting as the API spells it."""
        return "TERMINATE"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct TerminationAction(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What the cloud does to an instance it ends: at a Spot preemption, or
    when its run duration is reached (`scheduling.instanceTerminationAction`)."""

    var _v: UInt8

    # `DELETE`: the instance is deleted, so it never lingers as `TERMINATED`.
    comptime Delete = TerminationAction(_v=0)

    def name(self) -> String:
        """The action as the API spells it."""
        return "DELETE"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Scheduling(Copyable, Movable, Equatable):
    """The `scheduling` of an inserted instance."""

    # `provisioningModel`.
    var provisioning_model: ProvisioningModel
    # `onHostMaintenance`.
    var on_host_maintenance: HostMaintenance
    # `automaticRestart`.
    var automatic_restart: Bool
    # `instanceTerminationAction`, when one is set.
    var termination_action: Optional[TerminationAction]
    # `maxRunDuration`, in whole seconds, when one is set: the cloud ends the
    # instance once it has run this long.
    var max_run_duration_s: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.provisioning_model != other.provisioning_model
            or self.on_host_maintenance != other.on_host_maintenance
            or self.automatic_restart != other.automatic_restart
        ):
            return False
        if Bool(self.termination_action) != Bool(other.termination_action):
            return False
        if self.termination_action and self.termination_action.value() != other.termination_action.value():
            return False
        if Bool(self.max_run_duration_s) != Bool(other.max_run_duration_s):
            return False
        if self.max_run_duration_s and self.max_run_duration_s.value() != other.max_run_duration_s.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Payload(Copyable, Movable, Equatable, Writable):
    """The boot payload of an inserted instance, as one metadata item: the
    bytes the machine reads at boot. They can hold a secret, so the written
    form says how many there are and never what they are."""

    var _text: String

    def __init__(out self, var text: String):
        self._text = text^

    def expose(self) -> String:
        """The text. Call it only to send it, or to check what was sent."""
        return self._text

    def len(self) -> Int:
        """How many bytes there are."""
        return self._text.byte_length()

    def is_empty(self) -> Bool:
        """Whether there are none."""
        return self._text.byte_length() == 0

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Payload(<n> bytes)`."""
        writer.write("Payload(", self._text.byte_length(), " bytes)")


struct RequestId(Copyable, Movable, Equatable, Comparable, Writable):
    """The `requestId` of an insert: a UUID the cloud remembers for a while, so
    that a repeated insert with it is the same insert. It is derived from the
    scheduler and the acquire, so every retry of one acquire carries the same
    one. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def derive(acquire: AcquireId, scheduler: SchedulerId) -> Self:
        """The request id of the insert for `acquire` by `scheduler`: the
        first 16 bytes of the SHA-256 of the scheduler id, a newline and the
        acquire id, with the version nibble set to 8 and the variant bits to
        `10` (a version 8 UUID, RFC 9562), written as 32 lower-case
        hexadecimal digits in the groups 8-4-4-4-12."""
        var digest = sha256_string(scheduler.as_str() + "\n" + acquire.as_str())
        var bytes = List[UInt8]()
        for i in range(16):
            bytes.append(digest[i])
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        var hex = hex_lower(Span(bytes))
        return Self(
            _checked=String(
                hex[byte=0:8], "-", hex[byte=8:12], "-", hex[byte=12:16], "-", hex[byte=16:20], "-", hex[byte=20:32]
            )
        )

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id's text."""
        writer.write(self._text)


@fieldwise_init
struct NetworkInterface(Copyable, Movable, Equatable):
    """The network interface of an inserted instance: the network and
    subnetwork it is attached to, as resource paths, with no external
    address."""

    # `network`.
    var network: String
    # `subnetwork`.
    var subnetwork: String

    def __eq__(self, other: Self) -> Bool:
        return self.network == other.network and self.subnetwork == other.subnetwork

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _same_u64(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


@fieldwise_init
struct InsertRequest(Copyable, Movable, Equatable):
    """One insert: `instances.insert` for a single instance."""

    # The project.
    var project: Project
    # The zone.
    var zone: Zone
    # `name`.
    var name: InstanceName
    # `machineType`: the type's name in the zone.
    var machine_type: MachineTypeName
    # `scheduling`.
    var scheduling: Scheduling
    # The boot disk's `initializeParams.sourceImage`.
    var image: ImagePath
    # The boot disk's `initializeParams.diskSizeGb`, when the offer asks for a
    # size; the image's own size otherwise.
    var disk_size_gb: Optional[UInt64]
    # `guestAccelerators`: the accelerators attached to the instance, when the
    # machine type takes attached ones and the offer has them.
    var accelerators: Optional[AttachedAccelerator]
    # `labels`.
    var labels: List[Label]
    # The metadata item `PAYLOAD_KEY`: the boot payload.
    var payload: Payload
    # `networkInterfaces`: one.
    var network: NetworkInterface
    # The `requestId` query parameter.
    var request_id: RequestId

    def __eq__(self, other: Self) -> Bool:
        if (
            self.project != other.project
            or self.zone != other.zone
            or self.name != other.name
            or self.machine_type != other.machine_type
            or self.scheduling != other.scheduling
            or self.image != other.image
            or not _same_u64(self.disk_size_gb, other.disk_size_gb)
            or Bool(self.accelerators) != Bool(other.accelerators)
            or len(self.labels) != len(other.labels)
            or self.payload != other.payload
            or self.network != other.network
            or self.request_id != other.request_id
        ):
            return False
        if self.accelerators and self.accelerators.value() != other.accelerators.value():
            return False
        for i in range(len(self.labels)):
            if self.labels[i] != other.labels[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct ListFilter(Copyable, Movable):
    """Which instances `instances.aggregatedList` is asked for: those that
    carry every one of these labels (a `filter` of `labels.<key> = "<value>"`
    terms joined by `AND`), from the page `page_token` names (the first page
    when absent)."""

    # The project.
    var project: Project
    # The labels.
    var labels: List[Label]
    # The `pageToken` of the page asked for.
    var page_token: Optional[String]


@fieldwise_init
struct InstancePage(Copyable, Movable):
    """One page of a list of instances."""

    # The rows of the page.
    var items: List[Instance]
    # `nextPageToken`, when there is a further page.
    var next_page_token: Optional[String]
    # Whether the answer named a scope it could not reach (`unreachables`), so
    # that the page is not whole.
    var unreachable: Bool


@fieldwise_init
struct OperationRef(Copyable, Movable, Equatable):
    """One zone operation of one project, as `zoneOperations.get` names it."""

    # The project.
    var project: Project
    # The zone.
    var zone: Zone
    # The operation's `name`.
    var name: String

    def __eq__(self, other: Self) -> Bool:
        return self.project == other.project and self.zone == other.zone and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct OperationStatus(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The `status` of an operation."""

    var _v: UInt8

    # `PENDING`.
    comptime Pending = OperationStatus(_v=0)
    # `RUNNING`.
    comptime Running = OperationStatus(_v=1)
    # `DONE`: finished, with an error or without.
    comptime Done = OperationStatus(_v=2)

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The status the cloud calls `text`, or nothing for a name this
        release does not know."""
        if text == "PENDING":
            return Optional[Self](Self.Pending)
        if text == "RUNNING":
            return Optional[Self](Self.Running)
        if text == "DONE":
            return Optional[Self](Self.Done)
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Operation(Copyable, Movable, Equatable):
    """A zone operation: what the cloud answers an insert or a delete with, and
    what `zoneOperations.get` reads."""

    # Which operation it is.
    var reference: OperationRef
    # `status`.
    var status: OperationStatus
    # `targetId`: the id of the instance the operation is about, when the
    # answer gives one.
    var target_id: Optional[InstanceId]
    # `error.errors[].code`, in order: empty while the operation has not
    # failed.
    var error_codes: List[ErrorReason]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.reference != other.reference
            or self.status != other.status
            or Bool(self.target_id) != Bool(other.target_id)
            or len(self.error_codes) != len(other.error_codes)
        ):
            return False
        if self.target_id and self.target_id.value() != other.target_id.value():
            return False
        for i in range(len(self.error_codes)):
            if self.error_codes[i] != other.error_codes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def failed(self) -> Bool:
        """Whether the operation finished with an error."""
        return self.status == OperationStatus.Done and len(self.error_codes) > 0
