# =============================================================================
# model.mojo: the typed answers.
#
# The port of the part of `model.rs` of the Rust crate js-provider-lambdalabs
# that the watcher uses, and its launch request, firewall ruleset and ssh key.
#
# What differs from the Rust crate: `Instance.first_healthy` is milliseconds
# since the Unix epoch (UTC), not a date-time; the text of a value is Rust's
# `Debug` of it where the type has no `Display`.
# =============================================================================

from js_elastic import HostRef, HostStatus, Secret
from js_types._debug import debug_quoted


def _opt_text_eq(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both absent or both present and equal."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


def _write_opt_text(opt: Optional[String], mut writer: Some[Writer]):
    """Writes `opt` as Rust's `Debug` writes an `Option<String>`."""
    if opt:
        writer.write("Some(", debug_quoted(opt.value()), ")")
    else:
        writer.write("None")


struct InvalidInstanceId(Copyable, Movable, Equatable, Writable):
    """Text that is not an instance id."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence that names the rule."""
        writer.write("an instance id is 1 to 64 letters, digits, '-' or '_'")


struct InstanceId(Copyable, Movable, Equatable, Comparable, Writable):
    """The id of an instance: 1 to 64 ASCII letters, digits, `-` or `_`. It
    becomes a path segment of a request, so nothing else is accepted. Written
    as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(text: String) raises InvalidInstanceId -> Self:
        """The id `text`. Raises `InvalidInstanceId` when `text` is empty,
        longer than 64 characters or holds any other character."""
        var n = text.byte_length()
        if n < 1 or n > 64:
            raise InvalidInstanceId()
        for b in text.as_bytes():
            var ok = (
                (b >= 0x30 and b <= 0x39)
                or (b >= 0x41 and b <= 0x5A)
                or (b >= 0x61 and b <= 0x7A)
                or b == 0x2D
                or b == 0x5F
            )
            if not ok:
                raise InvalidInstanceId()
        return Self(_checked=text)

    @staticmethod
    def made(var text: String) -> Self:
        """An id the package made itself from letters and digits."""
        return Self(_checked=text)

    def as_str(self) -> String:
        """The id as text."""
        return self._text

    def host_ref(self) -> HostRef:
        """The id as the scheduler knows the machine."""
        return HostRef(self._text)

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
struct Tag(Copyable, Movable, Equatable, Writable):
    """A tag of an instance."""

    # The key.
    var key: String
    # The value.
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the tag as Rust's `Debug` does."""
        writer.write("Tag { key: ", debug_quoted(self.key), ", value: ", debug_quoted(self.value), " }")


@fieldwise_init
struct Region(Copyable, Movable, Equatable, Writable):
    """A region."""

    # The region code, such as `us-west-1`.
    var name: String
    # The region's description.
    var description: String

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.description == other.description

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the region as Rust's `Debug` does."""
        writer.write(
            "Region { name: ", debug_quoted(self.name), ", description: ", debug_quoted(self.description), " }"
        )


struct Architecture(Copyable, Movable, Equatable, Writable):
    """The CPU architecture of an instance type: `X86_64`, `Arm64`, or any
    other text (or none) as `Other`. Written as Rust's `Debug` does."""

    var _tag: Int
    var _text: String

    def __init__(out self, tag: Int, var text: String):
        self._tag = tag
        self._text = text^

    @staticmethod
    def X86_64() -> Self:
        """`x86_64`."""
        return Self(0, String())

    @staticmethod
    def Arm64() -> Self:
        """`arm64`."""
        return Self(1, String())

    @staticmethod
    def Other(var text: String) -> Self:
        """Anything else, or nothing."""
        return Self(2, text^)

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag != 2 or self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `X86_64`, `Arm64` or `Other("text")`."""
        if self._tag == 0:
            writer.write("X86_64")
        elif self._tag == 1:
            writer.write("Arm64")
        else:
            writer.write("Other(", debug_quoted(self._text), ")")


@fieldwise_init
struct InstanceTypeOffer(Copyable, Movable, Equatable, Writable):
    """An instance type as `GET /instance-types` describes it."""

    # The type's name, such as `gpu_1x_a10`.
    var name: String
    # The type's description.
    var description: String
    # The GPU as free text. Do not parse it: the GPU class comes from the
    # agent.
    var gpu_description: String
    # Price in US cents per hour.
    var price_cents_per_hour: UInt64
    # Virtual CPUs.
    var vcpus: Int
    # Memory in GiB.
    var memory_gib: Int
    # Storage in GiB.
    var storage_gib: Int
    # GPUs.
    var gpus: Int
    # The CPU architecture.
    var architecture: Architecture
    # The regions that have capacity for this type now.
    var regions: List[Region]

    def has_capacity(self) -> Bool:
        """Whether any region has capacity now."""
        return len(self.regions) > 0

    def available_in(self, name: String) -> Bool:
        """Whether the region `name` has capacity now."""
        for region in self.regions:
            if region.name == name:
                return True
        return False

    def __eq__(self, other: Self) -> Bool:
        if (
            self.name != other.name
            or self.description != other.description
            or self.gpu_description != other.gpu_description
            or self.price_cents_per_hour != other.price_cents_per_hour
            or self.vcpus != other.vcpus
            or self.memory_gib != other.memory_gib
            or self.storage_gib != other.storage_gib
            or self.gpus != other.gpus
            or self.architecture != other.architecture
            or len(self.regions) != len(other.regions)
        ):
            return False
        for i in range(len(self.regions)):
            if self.regions[i] != other.regions[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the offer as Rust's `Debug` does."""
        writer.write(
            "InstanceTypeOffer { name: ",
            debug_quoted(self.name),
            ", description: ",
            debug_quoted(self.description),
            ", gpu_description: ",
            debug_quoted(self.gpu_description),
            ", price_cents_per_hour: ",
            self.price_cents_per_hour,
            ", vcpus: ",
            self.vcpus,
            ", memory_gib: ",
            self.memory_gib,
            ", storage_gib: ",
            self.storage_gib,
            ", gpus: ",
            self.gpus,
            ", architecture: ",
            self.architecture,
            ", regions: [",
        )
        for i in range(len(self.regions)):
            if i > 0:
                writer.write(", ")
            writer.write(self.regions[i])
        writer.write("] }")


@fieldwise_init
struct Instance(Copyable, Movable, Equatable, Writable):
    """An instance as `GET /instances` describes it."""

    # The id.
    var id: InstanceId
    # The name, when one was set.
    var name: Optional[String]
    # The status.
    var status: HostStatus
    # The region's code.
    var region: String
    # The instance type's name.
    var instance_type: String
    # The public IPv4 address, when it has one.
    var ip: Optional[String]
    # The private IPv4 address, when it has one.
    var private_ip: Optional[String]
    # The hostname, when one was assigned.
    var hostname: Optional[String]
    # When the instance first became healthy, in milliseconds since the Unix
    # epoch (UTC); none while it never has, or when the API's timestamp cannot
    # be read. For logs only: there is no field for the launch time.
    var first_healthy: Optional[Int64]
    # The tags.
    var tags: List[Tag]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.id != other.id
            or not _opt_text_eq(self.name, other.name)
            or self.status != other.status
            or self.region != other.region
            or self.instance_type != other.instance_type
            or not _opt_text_eq(self.ip, other.ip)
            or not _opt_text_eq(self.private_ip, other.private_ip)
            or not _opt_text_eq(self.hostname, other.hostname)
            or len(self.tags) != len(other.tags)
        ):
            return False
        if self.first_healthy and other.first_healthy:
            if self.first_healthy.value() != other.first_healthy.value():
                return False
        elif Bool(self.first_healthy) != Bool(other.first_healthy):
            return False
        for i in range(len(self.tags)):
            if self.tags[i] != other.tags[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the instance as Rust's `Debug` does."""
        writer.write("Instance { id: ", debug_quoted(self.id.as_str()), ", name: ")
        _write_opt_text(self.name, writer)
        writer.write(
            ", status: ",
            self.status,
            ", region: ",
            debug_quoted(self.region),
            ", instance_type: ",
            debug_quoted(self.instance_type),
            ", ip: ",
        )
        _write_opt_text(self.ip, writer)
        writer.write(", private_ip: ")
        _write_opt_text(self.private_ip, writer)
        writer.write(", hostname: ")
        _write_opt_text(self.hostname, writer)
        writer.write(", first_healthy: ")
        if self.first_healthy:
            writer.write("Some(", self.first_healthy.value(), ")")
        else:
            writer.write("None")
        writer.write(", tags: [")
        for i in range(len(self.tags)):
            if i > 0:
                writer.write(", ")
            writer.write(self.tags[i])
        writer.write("] }")


struct LaunchRequest(Movable, Writable):
    """What one launch asks for. The ssh key is one name: Lambda takes exactly
    one. The user data can hold the network's secrets, so the request has no
    copy and no equality, and its text form prints `***` for the data."""

    # The region's code.
    var region: String
    # The instance type's name.
    var instance_type: String
    # The name of the ssh key the account holds, to put on the instance.
    var ssh_key: String
    # The name to give the instance (1 to 64 characters).
    var name: String
    # The tags to put on the instance.
    var tags: List[Tag]
    # What the instance boots with (cloud-init user data), delivered as it is;
    # none sends no user data.
    var user_data: Optional[Secret]
    # The ids of the firewall rulesets to attach. A ruleset can only be attached
    # at launch, and must be in the instance's region.
    var firewall_ruleset_ids: List[String]

    def __init__(
        out self,
        *,
        var region: String,
        var instance_type: String,
        var ssh_key: String,
        var name: String,
        var tags: List[Tag],
        var user_data: Optional[Secret],
        var firewall_ruleset_ids: List[String],
    ):
        self.region = region^
        self.instance_type = instance_type^
        self.ssh_key = ssh_key^
        self.name = name^
        self.tags = tags^
        self.user_data = user_data^
        self.firewall_ruleset_ids = firewall_ruleset_ids^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the request as Rust's `Debug` does, with `***` for the user
        data."""
        writer.write(
            "LaunchRequest { region: ",
            debug_quoted(self.region),
            ", instance_type: ",
            debug_quoted(self.instance_type),
            ", ssh_key: ",
            debug_quoted(self.ssh_key),
            ", name: ",
            debug_quoted(self.name),
            ", tags: [",
        )
        for i in range(len(self.tags)):
            if i > 0:
                writer.write(", ")
            writer.write(self.tags[i])
        writer.write("], user_data: ")
        if self.user_data:
            writer.write("Some(***)")
        else:
            writer.write("None")
        writer.write(", firewall_ruleset_ids: [")
        for i in range(len(self.firewall_ruleset_ids)):
            if i > 0:
                writer.write(", ")
            writer.write(debug_quoted(self.firewall_ruleset_ids[i]))
        writer.write("] }")


@fieldwise_init
struct FirewallRuleset(Copyable, Movable, Equatable, Writable):
    """A firewall ruleset of the account."""

    # The id, which a launch names it by.
    var id: String
    # The name.
    var name: String
    # The region's code; a ruleset belongs to one region.
    var region: String
    # How many rules it holds. A ruleset with none lets nothing in.
    var rules: Int

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.name == other.name
            and self.region == other.region
            and self.rules == other.rules
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the ruleset as Rust's `Debug` does."""
        writer.write(
            "FirewallRuleset { id: ",
            debug_quoted(self.id),
            ", name: ",
            debug_quoted(self.name),
            ", region: ",
            debug_quoted(self.region),
            ", rules: ",
            self.rules,
            " }",
        )


@fieldwise_init
struct SshKey(Copyable, Movable, Equatable, Writable):
    """An ssh key of the account. The private half, if the API made the key, is
    never read."""

    # The id.
    var id: String
    # The name, which a launch names it by.
    var name: String

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the key as Rust's `Debug` does."""
        writer.write("SshKey { id: ", debug_quoted(self.id), ", name: ", debug_quoted(self.name), " }")
