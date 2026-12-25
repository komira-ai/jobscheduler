# =============================================================================
# prediction.mojo: what placement predicted for one attempt of a job when it
# placed it (`Prediction`): the job's own CPU and memory, by its class's curve
# (or its kind's) or as one flat number and why, its kind's curve when its
# class has none, and the host's CPU and memory as the placer projected them
# over the next 128 s and the rest of its horizon, beside which a report lays
# what the job and its host then used.
#
# The port of `js_types::prediction` (crates/js-types/src/prediction.rs).
#
# A prediction is made under `--placement-curves shadow` and `on` only, when
# the placer has profiles and per-host tables to predict from. It is kept with
# the attempt's allocation and, once the allocation is freed, with its ended
# booking, in the bytes `Prediction.encode` writes: a format byte, then fields
# each written as a tag byte, a length and the value. A reader skips a tag it
# does not know, so a later release may add fields; a field it needs that is
# missing, or a value it cannot read, reads as no prediction, never as an
# error.
#
# Differences from the Rust code: `Slots.as_slice` returns a copy of the
# values; `HostProjection.with` is `with_` (`with` is a Mojo keyword); a
# `CpuBasis` or `MemoryBasis` that is not a curve holds an all-zero `curve`,
# and a `CpuBasis` that is not `Gated` holds `checks` of all `False`, neither
# meaningful.
# =============================================================================

# The slots of a prediction: 64 of 2 s, then one from 128 s on (`Slots`).
comptime PREDICTION_SLOTS: Int = 65

# The format byte `Prediction.encode` writes first.
comptime _FORMAT: UInt8 = 1

# The tags of a prediction's fields.
comptime _AT_MS: UInt8 = 1
comptime _MODE: UInt8 = 2
comptime _CPU_FLAT: UInt8 = 3
comptime _CPU_BASIS: UInt8 = 4
comptime _CPU_CURVE: UInt8 = 5
comptime _CPU_FLAGS: UInt8 = 6
comptime _MEMORY_FLAT: UInt8 = 7
comptime _MEMORY_BASIS: UInt8 = 8
comptime _MEMORY_CURVE: UInt8 = 9
comptime _HOST_CPU: UInt8 = 10
comptime _HOST_MEMORY: UInt8 = 11
comptime _CPU_KIND_CURVE: UInt8 = 12

# One more than the last tag this release reads: the size of the table
# decoding fills.
comptime _FIELDS: Int = 13

# The tags of `CpuBasis` and `MemoryBasis`, in the order of their variants.
comptime _CURVE: UInt8 = 0
comptime _NAMED: UInt8 = 1
comptime _NO_PROFILE: UInt8 = 2
comptime _GATED: UInt8 = 3
comptime _UNSCORED: UInt8 = 3
comptime _HELD_OUT: UInt8 = 4


@fieldwise_init
struct Slots(Copyable, Movable, Equatable):
    """One value per slot, exactly `PREDICTION_SLOTS` of them: slot `k < 64`
    covers the two seconds from `2k` s on, and slot 64 everything from 128 s
    on. A job's slots count from its start; a host's from the moment of the
    prediction. For a host booked by curve, slot `k < 64` is the largest total
    of the host's sum over those two seconds, less what the scheduler holds
    beyond its jobs (`HostProjection.residual`), and slot 64 the same over the
    rest of the sum's horizon."""

    var _v: List[UInt64]

    @staticmethod
    def new(var values: List[UInt64]) -> Optional[Slots]:
        """`values` as slots; none unless there are exactly
        `PREDICTION_SLOTS` of them."""
        if len(values) != PREDICTION_SLOTS:
            return Optional[Slots]()
        return Optional[Slots](Slots(values^))

    @staticmethod
    def _zeros() -> Slots:
        """Slots of 65 zeros: the neutral value of a field a variant does not
        carry."""
        var values = List[UInt64]()
        for _ in range(PREDICTION_SLOTS):
            values.append(0)
        return Slots(values^)

    def get(self, slot: Int) -> UInt64:
        """The value of `slot` (0 or more); a slot past the last is the last's
        (the slot from 128 s on)."""
        var last = PREDICTION_SLOTS - 1
        if slot > last:
            return self._v[last]
        return self._v[slot]

    def as_slice(self) -> List[UInt64]:
        """The values, slot by slot."""
        return self._v.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct CurveMode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The placement mode a prediction was made under
    (`--placement-curves`)."""

    var _v: UInt8

    def __init__(out self, v: UInt8):
        self._v = v

    # `shadow`: every job is booked flat; the curves are only judged by.
    comptime Shadow = CurveMode(0)
    # `on`: a job whose class has a curve is booked by it on a curve host.
    comptime On = CurveMode(1)

    def as_str(self) -> StaticString:
        """Its name as the flag spells it: `shadow` or `on`."""
        if self == Self.Shadow:
            return "shadow"
        return "on"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self == Self.Shadow:
            writer.write("Shadow")
        else:
            writer.write("On")


@fieldwise_init
struct CurveChecks(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The four checks of a class's CPU curve, each `True` when it held
    (`docs/design/placement-profiles-live.md`, section 4). A record of a
    release before they became measurements was made while they gated the
    curve: a class booked its curve only while all four held."""

    # Check 1: the profile scored 16 runs.
    var scored: Bool
    # Check 2: the curve's error was at most 80% of the flat level's.
    var shaped: Bool
    # Check 3: at most 3 of the scored runs peaked more than 25% above their
    # predicted peak.
    var calibrated: Bool
    # Check 4: at least 12 of the last 16 runs carried a usable CPU series.
    var usable: Bool

    def failed(self) -> List[String]:
        """The names of the checks that failed, in order: `scored`, `shaped`,
        `calibrated`, `usable`."""
        var out = List[String]()
        if not self.scored:
            out.append("scored")
        if not self.shaped:
            out.append("shaped")
        if not self.calibrated:
            out.append("calibrated")
        if not self.usable:
            out.append("usable")
        return out^

    def _bits(self) -> UInt8:
        """The checks as four bits, bit 0 `scored` to bit 3 `usable`, each set
        when it held."""
        var bits = UInt8(0)
        if self.scored:
            bits |= 1
        if self.shaped:
            bits |= 2
        if self.calibrated:
            bits |= 4
        if self.usable:
            bits |= 8
        return bits

    @staticmethod
    def _of_bits(bits: UInt8) -> CurveChecks:
        """The checks of `CurveChecks._bits`."""
        return CurveChecks(
            (bits & 1) != 0, (bits & 2) != 0, (bits & 4) != 0, (bits & 8) != 0
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scored == other.scored
            and self.shaped == other.shaped
            and self.calibrated == other.calibrated
            and self.usable == other.usable
        )


struct CpuBasis(Copyable, Movable, Equatable, Writable):
    """What a job's CPU was predicted from. Build a variant with the static
    method of its name; ask with its `is_` method. `curve` is meaningful only
    for `Curve`, `checks` only for `Gated`."""

    var _tag: UInt8
    # `Curve`: its class has a curve (it has kept a CPU run; in a record of a
    # release before, it passed its four checks), or its class has none and
    # its kind's curve books it (`CpuPrediction.kind_curve`): that curve, in
    # millicores per slot of its age.
    var curve: Slots
    # `Gated`: its class's profile has no curve, so it fails at least one of
    # the four checks, which are given: its flat number. From the release that
    # books a curve from a class's first CPU run, that is a profile that has
    # kept no CPU run.
    var checks: CurveChecks

    def __init__(out self, tag: UInt8, var curve: Slots, checks: CurveChecks):
        self._tag = tag
        self.curve = curve^
        self.checks = checks

    @staticmethod
    def Curve(var curve: Slots) -> Self:
        """Its class has a curve, or its class has none and its kind's curve
        books it: that curve, in millicores per slot of its age."""
        return Self(_CURVE, curve^, CurveChecks(False, False, False, False))

    @staticmethod
    def Named() -> Self:
        """The job named its CPU: it is predicted to use what it named."""
        return Self(
            _NAMED, Slots._zeros(), CurveChecks(False, False, False, False)
        )

    @staticmethod
    def NoProfile() -> Self:
        """Its class keeps no profile (no run learned yet, evicted, or no host
        known): its flat number."""
        return Self(
            _NO_PROFILE, Slots._zeros(), CurveChecks(False, False, False, False)
        )

    @staticmethod
    def Gated(checks: CurveChecks) -> Self:
        """Its class's profile has no curve, so it fails at least one of the
        four checks, which are given: its flat number."""
        return Self(_GATED, Slots._zeros(), checks)

    def is_curve(self) -> Bool:
        """Whether this is `Curve`."""
        return self._tag == _CURVE

    def is_named(self) -> Bool:
        """Whether this is `Named`."""
        return self._tag == _NAMED

    def is_no_profile(self) -> Bool:
        """Whether this is `NoProfile`."""
        return self._tag == _NO_PROFILE

    def is_gated(self) -> Bool:
        """Whether this is `Gated`."""
        return self._tag == _GATED

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _CURVE:
            return self.curve == other.curve
        if self._tag == _GATED:
            return self.checks == other.checks
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._tag == _CURVE:
            writer.write("Curve")
        elif self._tag == _NAMED:
            writer.write("Named")
        elif self._tag == _NO_PROFILE:
            writer.write("NoProfile")
        else:
            writer.write("Gated")


@fieldwise_init
struct CpuPrediction(Copyable, Movable, Equatable):
    """What placement predicted of a job's CPU."""

    # Its flat number, in millicores: what its allocation books in every mode.
    var flat_millis: UInt64
    # What it was predicted from.
    var basis: CpuBasis
    # Whether its host judged it by its curve: under `on`, on a host the
    # settings book by curve, for a class that books its curve. Otherwise the
    # host judged its flat number.
    var booked_by_curve: Bool
    # The curve of its kind (the class its `size-fallback` label names), in
    # millicores per slot of its age, when its own class has no curve and its
    # kind has one (in a record of a release before curves were booked from a
    # class's first run: no curve that passed its four checks, and a kind's
    # that did): the curve its kind would book it by. With a `CpuBasis.Curve`
    # basis that curve is this one, and booked it (`--placement-kind-curves
    # on`); with any other basis it booked nothing (`shadow`). Empty for a job
    # whose class has a curve, that names no kind or whose kind has none, and
    # in a prediction of a release before the field.
    var kind_curve: Optional[Slots]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.flat_millis == other.flat_millis
            and self.basis == other.basis
            and self.booked_by_curve == other.booked_by_curve
            and _slots_equal(self.kind_curve, other.kind_curve)
        )


struct MemoryBasis(Copyable, Movable, Equatable, Writable):
    """What a job's memory was predicted from. Build a variant with the static
    method of its name; ask with its `is_` method. `curve` is meaningful only
    for `Curve`."""

    var _tag: UInt8
    # `Curve`: its class has a memory curve: in MiB per slot of its age,
    # rounded up. Nothing books it; the memory shadow projects by it.
    var curve: Slots

    def __init__(out self, tag: UInt8, var curve: Slots):
        self._tag = tag
        self.curve = curve^

    @staticmethod
    def Curve(var curve: Slots) -> Self:
        """Its class has a memory curve: in MiB per slot of its age, rounded
        up. Nothing books it; the memory shadow projects by it."""
        return Self(_CURVE, curve^)

    @staticmethod
    def Named() -> Self:
        """The job named its memory."""
        return Self(_NAMED, Slots._zeros())

    @staticmethod
    def NoProfile() -> Self:
        """Its class keeps no profile."""
        return Self(_NO_PROFILE, Slots._zeros())

    @staticmethod
    def Unscored() -> Self:
        """Its class's memory profile has scored fewer than 16 runs: it has no
        curve yet."""
        return Self(_UNSCORED, Slots._zeros())

    @staticmethod
    def HeldOut() -> Self:
        """One of its class's last scored runs held more memory than it was
        charged (its host's memory ended it): its class reads no curve until
        that run leaves the window."""
        return Self(_HELD_OUT, Slots._zeros())

    def is_curve(self) -> Bool:
        """Whether this is `Curve`."""
        return self._tag == _CURVE

    def is_named(self) -> Bool:
        """Whether this is `Named`."""
        return self._tag == _NAMED

    def is_no_profile(self) -> Bool:
        """Whether this is `NoProfile`."""
        return self._tag == _NO_PROFILE

    def is_unscored(self) -> Bool:
        """Whether this is `Unscored`."""
        return self._tag == _UNSCORED

    def is_held_out(self) -> Bool:
        """Whether this is `HeldOut`."""
        return self._tag == _HELD_OUT

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _CURVE:
            return self.curve == other.curve
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._tag == _CURVE:
            writer.write("Curve")
        elif self._tag == _NAMED:
            writer.write("Named")
        elif self._tag == _NO_PROFILE:
            writer.write("NoProfile")
        elif self._tag == _UNSCORED:
            writer.write("Unscored")
        else:
            writer.write("HeldOut")


@fieldwise_init
struct MemoryPrediction(Copyable, Movable, Equatable):
    """What placement predicted of a job's memory."""

    # Its flat booking, in MiB rounded up: what its allocation books in every
    # mode.
    var flat_mib: UInt64
    # What it was predicted from.
    var basis: MemoryBasis

    def __eq__(self, other: Self) -> Bool:
        return self.flat_mib == other.flat_mib and self.basis == other.basis


@fieldwise_init
struct HostProjection(Copyable, Movable, Equatable):
    """A host as the placer projected it when it placed the job, before the
    job was added: what its live jobs were charged at each slot from that
    moment, what its readings showed beyond them (carried to every slot), and
    the most it could be booked. In millicores for CPU, in MiB rounded up for
    memory."""

    # What the host's live jobs were charged at each slot ahead (on a curve
    # host, the largest total of its sum over the slot, readings' corrections
    # included, less the residual).
    var charged: Slots
    # What the host's readings showed beyond the charges, at every slot; on a
    # curve host, what the scheduler holds beyond the host's jobs (leases and
    # VMs), the same at every slot.
    var residual: UInt64
    # The most the host could be booked: its cores (a host booked by curve has
    # no CPU slack; another has its cores times the CPU slack), or its
    # bookable memory.
    var limit: UInt64

    def with_(self, slot: Int, booking: UInt64) -> UInt64:
        """The projection at `slot` with `booking` added: the charges, the
        residual and the job's own booking there. Saturates at the largest
        `UInt64`."""
        return _saturating_add(
            _saturating_add(self.charged.get(slot), self.residual), booking
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.charged == other.charged
            and self.residual == other.residual
            and self.limit == other.limit
        )


@fieldwise_init
struct Prediction(Copyable, Movable, Equatable):
    """What placement predicted for one attempt of a job on the host it placed
    it on (the module header)."""

    # When it was made, in milliseconds since the epoch: the placement walk's
    # time. A host's slots count from here.
    var at_ms: UInt64
    # The placement mode.
    var mode: CurveMode
    # The job's CPU.
    var cpu: CpuPrediction
    # The job's memory.
    var memory: MemoryPrediction
    # The host's CPU as the placer projected it, when it kept a CPU table of
    # the host (a host the settings name, or every host when they name none).
    # Empty otherwise.
    var host_cpu: Optional[HostProjection]
    # The host's memory as the placer's memory charge held it (the mean
    # charge: its jobs' rows, and its other leases with what its reading
    # showed beyond its jobs as the residual), when the host has a memory
    # capacity and a fresh reading. Empty otherwise.
    var host_memory: Optional[HostProjection]

    def cpu_at(self, slot: Int) -> UInt64:
        """The prediction's job CPU booking at `slot` of its age: its curve's,
        else its flat number."""
        if self.cpu.basis.is_curve():
            return self.cpu.basis.curve.get(slot)
        return self.cpu.flat_millis

    def memory_at(self, slot: Int) -> UInt64:
        """The prediction's job memory at `slot` of its age, in MiB: its
        curve's, else its flat booking."""
        if self.memory.basis.is_curve():
            return self.memory.basis.curve.get(slot)
        return self.memory.flat_mib

    def encode(self) -> List[UInt8]:
        """The prediction's bytes (the module header)."""
        var out = List[UInt8]()
        out.append(_FORMAT)
        _field(out, _AT_MS, _varint(self.at_ms))
        var mode = UInt8(2)
        if self.mode == CurveMode.Shadow:
            mode = 1
        _field(out, _MODE, [mode])
        _field(out, _CPU_FLAT, _varint(self.cpu.flat_millis))
        var cpu_basis = self.cpu.basis.copy()
        if cpu_basis.is_curve():
            _field(out, _CPU_BASIS, [UInt8(1)])
            _field(out, _CPU_CURVE, _slots(cpu_basis.curve))
        elif cpu_basis.is_named():
            _field(out, _CPU_BASIS, [UInt8(2)])
        elif cpu_basis.is_no_profile():
            _field(out, _CPU_BASIS, [UInt8(3)])
        else:
            _field(out, _CPU_BASIS, [UInt8(4), cpu_basis.checks._bits()])
        var flags = UInt8(0)
        if self.cpu.booked_by_curve:
            flags = 1
        _field(out, _CPU_FLAGS, [flags])
        if self.cpu.kind_curve:
            _field(out, _CPU_KIND_CURVE, _slots(self.cpu.kind_curve.value()))
        _field(out, _MEMORY_FLAT, _varint(self.memory.flat_mib))
        var memory_basis = self.memory.basis.copy()
        if memory_basis.is_curve():
            _field(out, _MEMORY_BASIS, [UInt8(1)])
            _field(out, _MEMORY_CURVE, _slots(memory_basis.curve))
        elif memory_basis.is_named():
            _field(out, _MEMORY_BASIS, [UInt8(2)])
        elif memory_basis.is_no_profile():
            _field(out, _MEMORY_BASIS, [UInt8(3)])
        elif memory_basis.is_unscored():
            _field(out, _MEMORY_BASIS, [UInt8(4)])
        else:
            _field(out, _MEMORY_BASIS, [UInt8(5)])
        _host_field(out, _HOST_CPU, self.host_cpu)
        _host_field(out, _HOST_MEMORY, self.host_memory)
        return out^

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Prediction]:
        """The prediction `bytes` hold, as `Prediction.encode` wrote them;
        none for bytes it cannot read: a later format byte, a field cut short,
        a value it does not know, or a field it needs missing. Tags it does
        not know are skipped, and a kind curve it cannot read reads as none,
        the rest of the prediction as written."""
        var none = Optional[Prediction]()
        if len(bytes) == 0 or bytes[0] != _FORMAT:
            return none^
        # The value of each tag this release reads, as a range of `bytes`; a
        # later field of the same tag replaces an earlier one.
        var starts = List[Int]()
        var ends = List[Int]()
        var seen = List[Bool]()
        for _ in range(_FIELDS):
            starts.append(0)
            ends.append(0)
            seen.append(False)
        var at = 1
        var total = len(bytes)
        while at < total:
            var tag = bytes[at]
            var len_read = _read_varint(bytes, at + 1, total)
            if not len_read:
                return none^
            var size = len_read.value().value
            var begin = len_read.value().next
            if size > UInt64(total - begin):
                return none^
            var end = begin + Int(size)
            if Int(tag) < _FIELDS:
                starts[Int(tag)] = begin
                ends[Int(tag)] = end
                seen[Int(tag)] = True
            at = end

        var at_ms = _field_number(bytes, starts, ends, seen, _AT_MS)
        if not at_ms:
            return none^
        if not seen[Int(_MODE)] or ends[Int(_MODE)] - starts[Int(_MODE)] != 1:
            return none^
        var mode_byte = bytes[starts[Int(_MODE)]]
        var mode = CurveMode.Shadow
        if mode_byte == 2:
            mode = CurveMode.On
        elif mode_byte != 1:
            return none^

        if not seen[Int(_CPU_BASIS)]:
            return none^
        var cb = starts[Int(_CPU_BASIS)]
        var cb_len = ends[Int(_CPU_BASIS)] - cb
        var cpu_basis: CpuBasis
        if cb_len == 1 and bytes[cb] == 1:
            if not seen[Int(_CPU_CURVE)]:
                return none^
            var curve = _read_slots(
                bytes, starts[Int(_CPU_CURVE)], ends[Int(_CPU_CURVE)]
            )
            if not curve:
                return none^
            cpu_basis = CpuBasis.Curve(curve.value().slots.copy())
        elif cb_len == 1 and bytes[cb] == 2:
            cpu_basis = CpuBasis.Named()
        elif cb_len == 1 and bytes[cb] == 3:
            cpu_basis = CpuBasis.NoProfile()
        elif cb_len == 2 and bytes[cb] == 4:
            cpu_basis = CpuBasis.Gated(CurveChecks._of_bits(bytes[cb + 1]))
        else:
            return none^

        if (
            not seen[Int(_CPU_FLAGS)]
            or ends[Int(_CPU_FLAGS)] - starts[Int(_CPU_FLAGS)] != 1
        ):
            return none^
        var flags = bytes[starts[Int(_CPU_FLAGS)]]

        if not seen[Int(_MEMORY_BASIS)]:
            return none^
        var mb = starts[Int(_MEMORY_BASIS)]
        var mb_len = ends[Int(_MEMORY_BASIS)] - mb
        var memory_basis: MemoryBasis
        if mb_len != 1:
            return none^
        if bytes[mb] == 1:
            if not seen[Int(_MEMORY_CURVE)]:
                return none^
            var curve = _read_slots(
                bytes, starts[Int(_MEMORY_CURVE)], ends[Int(_MEMORY_CURVE)]
            )
            if not curve:
                return none^
            memory_basis = MemoryBasis.Curve(curve.value().slots.copy())
        elif bytes[mb] == 2:
            memory_basis = MemoryBasis.Named()
        elif bytes[mb] == 3:
            memory_basis = MemoryBasis.NoProfile()
        elif bytes[mb] == 4:
            memory_basis = MemoryBasis.Unscored()
        elif bytes[mb] == 5:
            memory_basis = MemoryBasis.HeldOut()
        else:
            return none^

        var host_cpu = _read_host(bytes, starts, ends, seen, _HOST_CPU)
        if not host_cpu:
            return none^
        var host_memory = _read_host(bytes, starts, ends, seen, _HOST_MEMORY)
        if not host_memory:
            return none^
        var cpu_flat = _field_number(bytes, starts, ends, seen, _CPU_FLAT)
        if not cpu_flat:
            return none^
        var memory_flat = _field_number(bytes, starts, ends, seen, _MEMORY_FLAT)
        if not memory_flat:
            return none^
        # A kind curve it cannot read reads as none.
        var kind_curve = Optional[Slots]()
        if seen[Int(_CPU_KIND_CURVE)]:
            var whole = _read_slots(
                bytes, starts[Int(_CPU_KIND_CURVE)], ends[Int(_CPU_KIND_CURVE)]
            )
            if whole and whole.value().next == ends[Int(_CPU_KIND_CURVE)]:
                kind_curve = Optional[Slots](whole.value().slots.copy())
        return Optional[Prediction](
            Prediction(
                at_ms.value(),
                mode,
                CpuPrediction(
                    cpu_flat.value(),
                    cpu_basis^,
                    (flags & 1) != 0,
                    kind_curve^,
                ),
                MemoryPrediction(memory_flat.value(), memory_basis^),
                host_cpu.value().copy(),
                host_memory.value().copy(),
            )
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.at_ms == other.at_ms
            and self.mode == other.mode
            and self.cpu == other.cpu
            and self.memory == other.memory
            and _host_equal(self.host_cpu, other.host_cpu)
            and _host_equal(self.host_memory, other.host_memory)
        )


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, or the largest `UInt64` when the sum does not fit."""
    var sum = a + b
    if sum < a:
        return UInt64.MAX
    return sum


def _slots_equal(a: Optional[Slots], b: Optional[Slots]) -> Bool:
    """Whether two optional slot lists are both empty or hold equal slots."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _host_equal(a: Optional[HostProjection], b: Optional[HostProjection]) -> Bool:
    """Whether two optional projections are both empty or equal."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _varint(value: UInt64) -> List[UInt8]:
    """`value` as a LEB128 varint."""
    var out = List[UInt8]()
    var rest = value
    while True:
        var low = UInt8(rest & 0x7F)
        rest >>= 7
        if rest == 0:
            out.append(low)
            return out^
        out.append(low | 0x80)


@fieldwise_init
struct _VarintRead(ImplicitlyCopyable, Copyable, Movable):
    """A varint read: its value and the index of the byte after it."""

    var value: UInt64
    var next: Int


def _read_varint(
    bytes: List[UInt8], start: Int, end: Int
) -> Optional[_VarintRead]:
    """The LEB128 varint at `bytes[start:end]`'s start, and the index after
    it; none when it is cut short or does not fit 64 bits."""
    var value = UInt64(0)
    for at in range(start, end):
        var shift = (at - start) * 7
        var byte = bytes[at]
        var part = UInt64(byte & 0x7F)
        if shift > 63 or (shift == 63 and part > 1):
            return Optional[_VarintRead]()
        value |= part << UInt64(shift)
        if (byte & 0x80) == 0:
            return Optional[_VarintRead](_VarintRead(value, at + 1))
    return Optional[_VarintRead]()


def _whole_varint(bytes: List[UInt8], start: Int, end: Int) -> Optional[UInt64]:
    """The varint that is the whole of `bytes[start:end]`."""
    var read = _read_varint(bytes, start, end)
    if not read or read.value().next != end:
        return Optional[UInt64]()
    return Optional[UInt64](read.value().value)


def _field_number(
    bytes: List[UInt8],
    starts: List[Int],
    ends: List[Int],
    seen: List[Bool],
    tag: UInt8,
) -> Optional[UInt64]:
    """The number held by field `tag`, when it is present and its value is
    exactly one varint."""
    if not seen[Int(tag)]:
        return Optional[UInt64]()
    return _whole_varint(bytes, starts[Int(tag)], ends[Int(tag)])


def _slots(slots: Slots) -> List[UInt8]:
    """`slots` as varints, each the zigzag of its difference from the slot
    before (the first's from 0), taken modulo 2^64 so that every value reads
    back exactly: a curve that moves little takes a byte a slot."""
    var out = List[UInt8]()
    var before = UInt64(0)
    for i in range(PREDICTION_SLOTS):
        var value = slots._v[i]
        var delta = value - before
        # The difference as a two's complement number, zigzagged: 0, -1, 1, -2
        # to 0, 1, 2, 3.
        var negative = delta >> 63
        var zigzag = (delta << 1) ^ (UInt64(0) - negative)
        out.extend(_varint(zigzag))
        before = value
    return out^


@fieldwise_init
struct _SlotsRead(Copyable, Movable):
    """Slots read: the slots and the index of the byte after them."""

    var slots: Slots
    var next: Int


def _read_slots(
    bytes: List[UInt8], start: Int, end: Int
) -> Optional[_SlotsRead]:
    """The `PREDICTION_SLOTS` slots at the start of `bytes[start:end]`, as
    `_slots` wrote them, and the index after them."""
    var values = List[UInt64]()
    var before = UInt64(0)
    var at = start
    for _ in range(PREDICTION_SLOTS):
        var read = _read_varint(bytes, at, end)
        if not read:
            return Optional[_SlotsRead]()
        var zigzag = read.value().value
        at = read.value().next
        var delta = (zigzag >> 1) ^ (UInt64(0) - (zigzag & 1))
        before = before + delta
        values.append(before)
    return Optional[_SlotsRead](_SlotsRead(Slots(values^), at))


def _field(mut out: List[UInt8], tag: UInt8, value: List[UInt8]):
    """Appends the field `tag` holding `value` to `out`."""
    out.append(tag)
    out.extend(_varint(UInt64(len(value))))
    out.extend(Span(value))


def _host_field(mut out: List[UInt8], tag: UInt8, host: Optional[HostProjection]):
    """Appends the field `tag` holding `host`'s table to `out`, when there is
    one."""
    if not host:
        return
    var value = _slots(host.value().charged)
    value.extend(_varint(host.value().residual))
    value.extend(_varint(host.value().limit))
    _field(out, tag, value)


def _read_host(
    bytes: List[UInt8],
    starts: List[Int],
    ends: List[Int],
    seen: List[Bool],
    tag: UInt8,
) -> Optional[Optional[HostProjection]]:
    """The host table of field `tag`: an empty `Optional` of it when the field
    is absent, and none at all when it is present and cannot be read."""
    if not seen[Int(tag)]:
        return Optional[Optional[HostProjection]](Optional[HostProjection]())
    var end = ends[Int(tag)]
    var charged = _read_slots(bytes, starts[Int(tag)], end)
    if not charged:
        return Optional[Optional[HostProjection]]()
    var residual = _read_varint(bytes, charged.value().next, end)
    if not residual:
        return Optional[Optional[HostProjection]]()
    var limit = _whole_varint(bytes, residual.value().next, end)
    if not limit:
        return Optional[Optional[HostProjection]]()
    return Optional[Optional[HostProjection]](
        Optional[HostProjection](
            HostProjection(
                charged.value().slots.copy(), residual.value().value, limit.value()
            )
        )
    )
