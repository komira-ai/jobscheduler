# =============================================================================
# accel_vocab.mojo: the validated tokens of the accelerator vocabulary and the
# alias table: `Vendor`, `Model`, `FormFactor`, `Interconnect`, the error
# `AccelError`, the table of families and spellings (`families`, `aliases`)
# and `Model.canonical`, which resolves a name through it.
#
# The first part of `js_types::accel` (crates/js-types/src/accel.rs); the rest
# of that file is in accel.mojo, which imports this module. Rust holds it all
# in one file; the port keeps each file under 1000 lines, and the table has to
# sit with `Model`, whose `canonical` reads it.
#
# The alias table is the only place a canonical name is defined. It maps every
# spelling (`nvidia-a100-sxm4-80gb`) to its canonical family and its variant's
# facts. `js_types.accel` documents the rest of the vocabulary.
#
# What the port does differently from Rust:
#
#   - The Rust constants `FAMILIES` and `ALIASES` are static arrays of structs.
#     Mojo has no such public constant, so each is a function returning a
#     fresh `List`: `families()` and `aliases()`. Every other constant is a
#     `comptime` of the same name.
#   - `Vendor` and `Model` are built by `parse`; the keyword constructor
#     `Vendor(_unchecked=text)` and `Model(_unchecked=text)` is for text already
#     known to be valid (the table's names), checks nothing, and is for this
#     module alone (its keyword starts with an underscore).
#   - A whole number is read as Rust's `str::parse` reads an unsigned one:
#     decimal digits with one optional leading `+`, no other sign, no space
#     (`parse_unsigned`, used by this module and accel.mojo only).
# =============================================================================

from ._debug import debug_quoted

# Bytes in a GiB.
comptime _GIB: UInt64 = 1073741824
# The longest vendor name.
comptime _VENDOR_MAX: Int = 32
# The longest interconnect kind.
comptime _KIND_MAX: Int = 32

# The family of Apple silicon's integrated GPU, the class a Mac's agent
# reports.
comptime APPLE_M: StaticString = "apple-m"
# The family of the NVIDIA A10. A provider names it through this constant, so
# the table stays the one place the name is spelt.
comptime NVIDIA_A10: StaticString = "nvidia-a10"
# The family of the NVIDIA A100.
comptime NVIDIA_A100: StaticString = "nvidia-a100"
# The family of the NVIDIA B200.
comptime NVIDIA_B200: StaticString = "nvidia-b200"
# The family of the NVIDIA H100.
comptime NVIDIA_H100: StaticString = "nvidia-h100"
# The family of the NVIDIA RTX A6000.
comptime NVIDIA_RTX_A6000: StaticString = "nvidia-rtx-a6000"


struct AccelError(Copyable, Movable, Equatable, Writable):
    """Why text is not an accelerator value. Built by the variant functions
    (`AccelError.BadVendor(text)`); each message is the Rust error's text.
    `value` is the text of every variant but `ModelConflict`, `key` the
    capability key of `BadNumber`, `stated` and `booked` the two models of
    `ModelConflict`; a field a variant does not carry is empty."""

    var _tag: UInt8
    var value: String
    var key: String
    var stated: String
    var booked: String

    def __init__(
        out self,
        tag: UInt8,
        var value: String,
        var key: String,
        var stated: String,
        var booked: String,
    ):
        self._tag = tag
        self.value = value^
        self.key = key^
        self.stated = stated^
        self.booked = booked^

    @staticmethod
    def BadVendor(var text: String) -> Self:
        """A vendor is not 1 to 32 of `a-z`, `0-9` and `-`."""
        return Self(0, text^, String(""), String(""), String(""))

    @staticmethod
    def BadModel(var text: String) -> Self:
        """A model is not lower-case letters and digits joined by single
        `-`."""
        return Self(1, text^, String(""), String(""), String(""))

    @staticmethod
    def BadInterconnect(var text: String) -> Self:
        """An interconnect is not `kind>=size`."""
        return Self(2, text^, String(""), String(""), String(""))

    @staticmethod
    def BadFormFactor(var text: String) -> Self:
        """A form factor is not `sxm` or `pcie`."""
        return Self(3, text^, String(""), String(""), String(""))

    @staticmethod
    def ModelConflict(var stated: String, var booked: String) -> Self:
        """A request's `accelerator.model` contradicts the GPU class it
        books: another family, or another variant of the same family.
        `stated` is the model the key names, `booked` the class the resources
        book."""
        return Self(4, String(""), String(""), stated^, booked^)

    @staticmethod
    def BadNumber(var key: String, var text: String) -> Self:
        """A count or a memory size is not a whole number in range; `key` is
        the capability key and `text` what it held."""
        return Self(5, text^, key^, String(""), String(""))

    def is_bad_vendor(self) -> Bool:
        """Whether this is `BadVendor`."""
        return self._tag == 0

    def is_bad_model(self) -> Bool:
        """Whether this is `BadModel`."""
        return self._tag == 1

    def is_bad_interconnect(self) -> Bool:
        """Whether this is `BadInterconnect`."""
        return self._tag == 2

    def is_bad_form_factor(self) -> Bool:
        """Whether this is `BadFormFactor`."""
        return self._tag == 3

    def is_model_conflict(self) -> Bool:
        """Whether this is `ModelConflict`."""
        return self._tag == 4

    def is_bad_number(self) -> Bool:
        """Whether this is `BadNumber`."""
        return self._tag == 5

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 4:
            return self.stated == other.stated and self.booked == other.booked
        if self._tag == 5:
            return self.key == other.key and self.value == other.value
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write(
                "vendor must be 1 to 32 of a-z, 0-9 and '-', not ",
                debug_quoted(self.value),
            )
        elif self._tag == 1:
            writer.write(
                "model must be lower case letters and digits joined by single '-', not ",
                debug_quoted(self.value),
            )
        elif self._tag == 2:
            writer.write(
                "interconnect must be kind>=size, such as nvlink-domain>=72, not ",
                debug_quoted(self.value),
            )
        elif self._tag == 3:
            writer.write(
                "form factor must be sxm or pcie, not ", debug_quoted(self.value)
            )
        elif self._tag == 4:
            writer.write(
                "accelerator.model ",
                debug_quoted(self.stated),
                " contradicts the booked gpu_class ",
                debug_quoted(self.booked),
            )
        else:
            writer.write(
                self.key, " must be a whole number, not ", debug_quoted(self.value)
            )


def _is_word_byte(b: UInt8) -> Bool:
    """Whether `b` is a lower-case ASCII letter or an ASCII digit."""
    return (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (
        b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
    )


def _dashed_words(text: String) -> Bool:
    """Whether `text` is lower-case letters and digits joined by single `-`,
    with no `-` at either end."""
    var bytes = text.as_bytes()
    var after_dash = True  # a leading `-`, or an empty word, is refused
    for i in range(len(bytes)):
        var b = bytes[i]
        if b == UInt8(ord("-")):
            if after_dash:
                return False
            after_dash = True
        elif _is_word_byte(b):
            after_dash = False
        else:
            return False
    return not after_dash


def parse_unsigned(text: String, max: UInt64) -> Optional[UInt64]:
    """`text` as the whole number Rust's `str::parse` reads for an unsigned
    type whose largest value is `max`: decimal digits, one optional leading
    `+`. None when it is anything else or past `max`."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var i = 0
    if n > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= n:
        return None
    var acc = UInt64(0)
    while i < n:
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        var digit = UInt64(c - UInt8(ord("0")))
        if acc > (max - digit) // 10:
            return None
        acc = acc * 10 + digit
        i += 1
    return Optional[UInt64](acc)


def same_optional[T: Equatable & Copyable & Movable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both are None, or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


struct Vendor(Copyable, Movable, Equatable, Comparable, Writable):
    """Who makes an accelerator: a lower-case token (`[a-z0-9-]{1,32}`). The
    set is open: a vendor no release knows is valid and matches only itself.
    Written as its text."""

    var _v: String

    # NVIDIA.
    comptime NVIDIA: StaticString = "nvidia"
    # Apple.
    comptime APPLE: StaticString = "apple"
    # The vendor of a spelling that names none.
    comptime UNKNOWN: StaticString = "unknown"

    def __init__(out self, *, _unchecked: String):
        """The vendor `_unchecked`, which the caller knows is valid; use
        `Vendor.parse` for any other text."""
        self._v = _unchecked.copy()

    @staticmethod
    def parse(text: String) raises AccelError -> Self:
        """The vendor `text`. Raises `AccelError.BadVendor` when `text` is
        not 1 to 32 of `a-z`, `0-9` and `-`."""
        var bytes = text.as_bytes()
        var ok = len(bytes) >= 1 and len(bytes) <= _VENDOR_MAX
        if ok:
            for i in range(len(bytes)):
                if not _is_word_byte(bytes[i]) and bytes[i] != UInt8(ord("-")):
                    ok = False
                    break
        if not ok:
            raise AccelError.BadVendor(text.copy())
        return Self(_unchecked=text)

    def as_str(self) -> String:
        """The vendor as text."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the vendor's text."""
        writer.write(self._v)


struct Model(Copyable, Movable, Equatable, Comparable, Writable):
    """An accelerator model name: lower-case letters and digits joined by
    single `-`, of any length (a GPU class the previous release took has no
    length bound, so neither does a model; a wire that carries one bounds its
    own text). It is a family (`nvidia-a100`) or a full spelling
    (`nvidia-a100-sxm4-80gb`) until the alias table resolves it; a name the
    table does not know stays as it is. Written as its text."""

    var _v: String

    def __init__(out self, *, _unchecked: String):
        """The model `_unchecked`, which the caller knows is valid; use
        `Model.parse` for any other text."""
        self._v = _unchecked.copy()

    @staticmethod
    def parse(text: String) raises AccelError -> Self:
        """The model `text`. Raises `AccelError.BadModel` when `text` is not
        lower-case words joined by single `-`."""
        if not _dashed_words(text):
            raise AccelError.BadModel(text.copy())
        return Self(_unchecked=text)

    def as_str(self) -> String:
        """The model as text."""
        return self._v.copy()

    def canonical(self) -> Resolved:
        """This name resolved through the alias table: a variant spelling
        becomes its family with that variant's facts, a family name stays
        itself with no variant, and a name the table does not know stays
        itself with `known` false."""
        var row = _alias_row(self._v)
        if row:
            var found = row.value().copy()
            return Resolved(
                model=Model(_unchecked=found.family),
                variant=Optional[Variant](
                    Variant(
                        memory_per_device=found.memory_gib * _GIB,
                        form_factor=found.form_factor,
                    )
                ),
                known=True,
            )
        return Resolved(
            model=self.copy(),
            variant=None,
            known=Bool(_family_row(self._v)),
        )

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the model's text."""
        writer.write(self._v)


struct FormFactor(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """How a device is built into its host: the variant fact the alias table
    carries beside memory. Written as its `name`."""

    var _v: UInt8

    # A socketed module (`sxm`), the form NVLink boards use.
    comptime Sxm = FormFactor(0)
    # A PCI Express card (`pcie`).
    comptime Pcie = FormFactor(1)

    def __init__(out self, v: UInt8):
        self._v = v

    def name(self) -> String:
        """The form factor's name in request syntax."""
        if self._v == 0:
            return String("sxm")
        return String("pcie")

    @staticmethod
    def parse(text: String) raises AccelError -> Self:
        """`sxm` or `pcie`. Raises `AccelError.BadFormFactor` for any other
        text."""
        if text == "sxm":
            return Self.Sxm
        if text == "pcie":
            return Self.Pcie
        raise AccelError.BadFormFactor(text.copy())

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the form factor's name."""
        writer.write(self.name())


struct Interconnect(Copyable, Movable, Equatable, Comparable, Writable):
    """How devices are linked: a kind and the size of the domain they share,
    written `kind>=size` (`nvlink-domain>=72`). No kind is enumerated: a kind
    no release knows matches only an identical kind."""

    var _kind: String
    var _size: UInt32

    def __init__(out self, *, _unchecked_kind: String, size: UInt32):
        self._kind = _unchecked_kind.copy()
        self._size = size

    @staticmethod
    def new(kind: String, size: UInt32) raises AccelError -> Self:
        """The interconnect of `kind` with a domain of `size` devices. Raises
        `AccelError.BadInterconnect` when `kind` is not lower-case words
        joined by single `-`, at most 32 long."""
        if len(kind.as_bytes()) <= _KIND_MAX and _dashed_words(kind):
            return Self(_unchecked_kind=kind, size=size)
        raise AccelError.BadInterconnect(kind + ">=" + String(size))

    @staticmethod
    def parse(text: String) raises AccelError -> Self:
        """The interconnect written `kind>=size`. Raises
        `AccelError.BadInterconnect` when `text` is not a kind, `>=` and a
        whole number."""
        var at = text.find(">=").or_else(-1)
        if at < 0:
            raise AccelError.BadInterconnect(text.copy())
        var size = parse_unsigned(String(text[byte = at + 2 :]), UInt64(UInt32.MAX))
        if not size:
            raise AccelError.BadInterconnect(text.copy())
        try:
            return Self.new(String(text[byte=0:at]), UInt32(size.value()))
        except:
            raise AccelError.BadInterconnect(text.copy())

    def kind(self) -> String:
        """The kind of link."""
        return self._kind.copy()

    def size(self) -> UInt32:
        """How many devices share one domain."""
        return self._size

    def satisfies(self, want: Interconnect) -> Bool:
        """Whether this interconnect serves `want`: the same kind, and a
        domain at least as large."""
        return self._kind == want._kind and self._size >= want._size

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._size == other._size

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self._kind != other._kind:
            return self._kind < other._kind
        return self._size < other._size

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `kind>=size`."""
        writer.write(self._kind, ">=", self._size)


@fieldwise_init
struct Alias(Copyable, Movable, Equatable):
    """One row of the alias table: a spelling, the canonical family it names
    and the facts of its variant.

    `spelling` is the spelling as a source gives it (`nvidia-smi`'s model
    name, lower case, words joined by `-`). `family` is the canonical family;
    one of `families()`. `memory_gib` is the memory of one device of this
    variant, in whole GiB (`nvidia-smi` and the vendor's data sheet state it
    in units of 2^30 bytes). `form_factor` is how this variant is built in."""

    var spelling: String
    var family: String
    var memory_gib: UInt64
    var form_factor: FormFactor

    def __eq__(self, other: Self) -> Bool:
        return (
            self.spelling == other.spelling
            and self.family == other.family
            and self.memory_gib == other.memory_gib
            and self.form_factor == other.form_factor
        )


@fieldwise_init
struct Family(Copyable, Movable, Equatable):
    """A canonical family and its vendor: `name` is the canonical family name,
    `vendor` who makes it."""

    var name: String
    var vendor: String

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.vendor == other.vendor


def families() -> List[Family]:
    """Every canonical family, sorted by name. This and `aliases` are the only
    place a canonical accelerator name is defined; a new accelerator is a new
    row in a release, and no flag, configuration key or environment variable
    adds or overrides one."""
    var out = List[Family]()
    # Apple silicon's integrated GPU, as the agent reports a Mac's (one
    # device, memory shared with the CPU, so none per device).
    out.append(Family(String(APPLE_M), String(Vendor.APPLE)))
    # NVIDIA A10: `nvidia-smi` prints `NVIDIA A10`, the family name itself.
    out.append(Family(String(NVIDIA_A10), String(Vendor.NVIDIA)))
    # NVIDIA A100, in SXM4 and PCIe forms with 40 or 80 GB.
    out.append(Family(String(NVIDIA_A100), String(Vendor.NVIDIA)))
    # NVIDIA B200: `nvidia-smi` prints `NVIDIA B200`, the family name itself.
    out.append(Family(String(NVIDIA_B200), String(Vendor.NVIDIA)))
    # NVIDIA H100, in SXM5 and PCIe forms.
    out.append(Family(String(NVIDIA_H100), String(Vendor.NVIDIA)))
    # NVIDIA RTX A6000: `nvidia-smi` prints `NVIDIA RTX A6000`, the family
    # name itself.
    out.append(Family(String(NVIDIA_RTX_A6000), String(Vendor.NVIDIA)))
    return out^


def aliases() -> List[Alias]:
    """Every spelling of a variant, sorted by spelling and searched by binary
    search. Only spellings read from a real source are rows; a spelling the
    table does not know passes through as its own model and matches only an
    identical one."""
    var out = List[Alias]()
    # `NVIDIA A100-PCIE-40GB`: A100 PCIe card with 40 GB HBM2 (NVIDIA A100 data
    # sheet).
    out.append(
        Alias(
            String("nvidia-a100-pcie-40gb"),
            String(NVIDIA_A100),
            UInt64(40),
            FormFactor.Pcie,
        )
    )
    # `NVIDIA A100-SXM4-40GB`: A100 SXM4 module with 40 GB HBM2 (NVIDIA A100
    # data sheet). The spelling is the agent spelling the design's alias table
    # names for this variant.
    out.append(
        Alias(
            String("nvidia-a100-sxm4-40gb"),
            String(NVIDIA_A100),
            UInt64(40),
            FormFactor.Sxm,
        )
    )
    # `NVIDIA A100-SXM4-80GB`: A100 SXM4 module with 80 GB HBM2e (NVIDIA A100
    # data sheet; `nvidia-smi` reports 81920 MiB). Read by the agent's
    # fixtures.
    out.append(
        Alias(
            String("nvidia-a100-sxm4-80gb"),
            String(NVIDIA_A100),
            UInt64(80),
            FormFactor.Sxm,
        )
    )
    # `NVIDIA H100 80GB HBM3`: H100 SXM5 module with 80 GB HBM3 (NVIDIA H100
    # data sheet; `nvidia-smi` reports 81559 MiB, below 80 GiB, so the nominal
    # size is what a request is compared with). Read by the agent's fixtures.
    out.append(
        Alias(
            String("nvidia-h100-80gb-hbm3"),
            String(NVIDIA_H100),
            UInt64(80),
            FormFactor.Sxm,
        )
    )
    # `NVIDIA H100 PCIe`: H100 PCIe card with 80 GB HBM2e (NVIDIA H100 data
    # sheet).
    out.append(
        Alias(
            String("nvidia-h100-pcie"),
            String(NVIDIA_H100),
            UInt64(80),
            FormFactor.Pcie,
        )
    )
    return out^


@fieldwise_init
struct Variant(Copyable, Movable, Equatable):
    """The facts of a variant the alias table knows: `memory_per_device` is
    the memory of one device, in bytes, and `form_factor` how it is built
    in."""

    var memory_per_device: UInt64
    var form_factor: FormFactor

    def __eq__(self, other: Self) -> Bool:
        return (
            self.memory_per_device == other.memory_per_device
            and self.form_factor == other.form_factor
        )


@fieldwise_init
struct Resolved(Copyable, Movable, Equatable):
    """A model name resolved through the alias table. `model` is the
    canonical family, or the name itself when the table does not know it.
    `variant` holds the facts of the variant the name spelled; None for a
    family name or an unknown name. `known` is whether the table knows the
    name, as a family or as a variant spelling."""

    var model: Model
    var variant: Optional[Variant]
    var known: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.model == other.model
            and same_optional(self.variant, other.variant)
            and self.known == other.known
        )

    def variant_spelling(self, spelling: Model) -> Optional[Model]:
        """`spelling` when it named a variant rather than its family; None
        otherwise."""
        if spelling != self.model:
            return Optional[Model](spelling.copy())
        return None


def _family_row(name: String) -> Optional[Family]:
    """The family row named `name`, if any (a binary search of `families`)."""
    var rows = families()
    var lo = 0
    var hi = len(rows)
    while lo < hi:
        var mid = (lo + hi) // 2
        if rows[mid].name == name:
            return Optional[Family](rows[mid].copy())
        if rows[mid].name < name:
            lo = mid + 1
        else:
            hi = mid
    return None


def _alias_row(spelling: String) -> Optional[Alias]:
    """The alias row spelled `spelling`, if any (a binary search of
    `aliases`)."""
    var rows = aliases()
    var lo = 0
    var hi = len(rows)
    while lo < hi:
        var mid = (lo + hi) // 2
        if rows[mid].spelling == spelling:
            return Optional[Alias](rows[mid].copy())
        if rows[mid].spelling < spelling:
            lo = mid + 1
        else:
            hi = mid
    return None


def vendor_of(model: Model) -> Vendor:
    """The vendor of `model`: the table's vendor for a name it knows; for an
    unknown name with a `-`, its first word when that is a vendor token (every
    agent spelling begins with its vendor, so a new accelerator still meets
    `vendor=nvidia`); else `Vendor.UNKNOWN`."""
    var row = _family_row(model.canonical().model.as_str())
    if row:
        return Vendor(_unchecked=row.value().vendor)
    var text = model.as_str()
    var dash = text.find("-").or_else(-1)
    if dash >= 0:
        try:
            return Vendor.parse(String(text[byte=0:dash]))
        except:
            pass
    return Vendor(_unchecked=String(Vendor.UNKNOWN))


