# =============================================================================
# caps.mojo: `PlatformCaps`, what a platform could ever run.
#
# The port of `PlatformCaps` and the private `family` of
# `crates/js-platform/src/lib.rs`. The three `BTreeSet`s are `MemberSet`s
# (members.mojo); `admits` reads the request's `os` and `arch` as text, as the
# Rust code does, and a name that is not an operating system or an
# architecture is in no set. `union` consumes the capabilities it extends, as
# the Rust method takes `self` by value.
# =============================================================================

from js_types import Arch, Model, Os, Requirements

from .members import MemberSet


def _family(text: String) -> String:
    """The canonical family of a model name through the alias table, or the
    text itself when it is not a model name."""
    try:
        return Model.parse(text).canonical().model.as_str()
    except:
        return text.copy()


struct PlatformCaps(Copyable, Equatable, Movable):
    """What a platform could ever run, in the vocabulary of design section 3.8
    as far as it exists today: operating systems, architectures, accelerator
    models, and whether a job may have a host whole. A job that needs
    something outside these is never served by the platform, however long it
    waits.

    Host ports and network levels are not here yet: the capability vocabulary
    has no term for them, and the step that adds them there adds them here."""

    # The operating systems.
    var os: MemberSet[Os]
    # The CPU architectures, in the one spelling.
    var arch: MemberSet[Arch]
    # The accelerator models, as the agent spells a GPU class
    # (`nvidia-a100-sxm4-80gb`) or as a canonical family (`nvidia-a100`); both
    # are compared by their family.
    var accelerators: MemberSet[String]
    # Whether a job may have one of the platform's hosts whole.
    var whole_host: Bool

    def __init__(out self):
        """The capabilities of nothing: every set empty, no whole host."""
        self.os = MemberSet[Os]()
        self.arch = MemberSet[Arch]()
        self.accelerators = MemberSet[String]()
        self.whole_host = False

    def __init__(
        out self,
        var os: MemberSet[Os],
        var arch: MemberSet[Arch],
        var accelerators: MemberSet[String],
        whole_host: Bool,
    ):
        """Capabilities of `os`, `arch` and `accelerators`, with a whole host
        when `whole_host`."""
        self.os = os^
        self.arch = arch^
        self.accelerators = accelerators^
        self.whole_host = whole_host

    @staticmethod
    def new(
        var os: MemberSet[Os],
        var arch: MemberSet[Arch],
        var accelerators: MemberSet[String],
        whole_host: Bool,
    ) -> Self:
        """Capabilities of `os`, `arch` and `accelerators`, with a whole host
        when `whole_host`."""
        return Self(os^, arch^, accelerators^, whole_host)

    def admits(self, r: Requirements) -> Bool:
        """Whether these capabilities admit `r`: the operating system and the
        architecture it names, when it names one, are in the sets; and a
        request for GPUs finds the family of its model (its
        `accelerator.model`, else its GPU class) among the families of the
        accelerators, through the alias table, so a request for one variant
        is admitted by a platform that lists another of the family or the
        family itself. A name that is not an operating system or an
        architecture is in no set. Sizes are not compared: capabilities say
        what kind of host exists, not how big."""
        var os_met = True
        if r.os:
            os_met = False
            try:
                os_met = self.os.contains(Os.parse(r.os.value()))
            except:
                pass
        var arch_met = True
        if r.arch:
            arch_met = False
            try:
                arch_met = self.arch.contains(Arch.parse(r.arch.value()))
            except:
                pass
        var model = Optional[String]()
        if r.accelerator and r.accelerator.value().model:
            model = Optional[String](r.accelerator.value().model.value().as_str())
        else:
            model = r.resources.gpu_class()
        var gpus_met = True
        if model:
            gpus_met = False
            var want = _family(model.value())
            var own = self.accelerators.to_list()
            for i in range(len(own)):
                if _family(own[i]) == want:
                    gpus_met = True
                    break
        return os_met and arch_met and gpus_met

    def union(var self, other: Self) -> Self:
        """These capabilities with `other`'s added: the union of the sets, and
        a whole host when either offers one."""
        self.os.extend(other.os)
        self.arch.extend(other.arch)
        self.accelerators.extend(other.accelerators)
        self.whole_host = self.whole_host or other.whole_host
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.os == other.os
            and self.arch == other.arch
            and self.accelerators == other.accelerators
            and self.whole_host == other.whole_host
        )
