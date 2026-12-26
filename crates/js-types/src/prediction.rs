//! What placement predicted for one attempt of a job when it placed it ([`Prediction`]): the
//! job's own CPU and memory, by its class's curve (or its target class's, or its kind's) or as
//! one flat number and why, its kind's curve when neither its class nor its target class has
//! one, and the host's CPU and memory as the placer projected them over the next 128 s and the
//! rest of its horizon, beside which a report lays what the job and its host then used.
//!
//! A prediction is made under `--placement-curves shadow` and `on` only, when the placer has
//! profiles and per-host tables to predict from. It is kept with the attempt's allocation and,
//! once the allocation is freed, with its ended booking, in the bytes [`Prediction::encode`]
//! writes: a format byte, then fields each written as a tag byte, a length and the value. A
//! reader skips a tag it does not know, so a later release may add fields; a field it needs that
//! is missing, or a value it cannot read, reads as no prediction, never as an error.

/// The slots of a prediction: 64 of 2 s, then one from 128 s on ([`Slots`]).
pub const PREDICTION_SLOTS: usize = 65;

/// The format byte [`Prediction::encode`] writes first.
const FORMAT: u8 = 1;

/// The tags of a prediction's fields.
mod tag {
    pub(super) const AT_MS: u8 = 1;
    pub(super) const MODE: u8 = 2;
    pub(super) const CPU_FLAT: u8 = 3;
    pub(super) const CPU_BASIS: u8 = 4;
    pub(super) const CPU_CURVE: u8 = 5;
    pub(super) const CPU_FLAGS: u8 = 6;
    pub(super) const MEMORY_FLAT: u8 = 7;
    pub(super) const MEMORY_BASIS: u8 = 8;
    pub(super) const MEMORY_CURVE: u8 = 9;
    pub(super) const HOST_CPU: u8 = 10;
    pub(super) const HOST_MEMORY: u8 = 11;
    pub(super) const CPU_KIND_CURVE: u8 = 12;
}

/// One more than the last tag this release reads: the size of the table decoding fills.
const FIELDS: usize = tag::CPU_KIND_CURVE as usize + 1;

/// One value per slot, exactly [`PREDICTION_SLOTS`] of them: slot `k < 64` covers the two
/// seconds from `2k` s on, and slot 64 everything from 128 s on. A job's slots count from its
/// start; a host's from the moment of the prediction. For a host booked by curve, slot `k < 64`
/// is the largest total of the host's sum over those two seconds, less what the scheduler holds
/// beyond its jobs ([`HostProjection::residual`]), and slot 64 the same over the rest of the sum's
/// horizon.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Slots(Vec<u64>);

impl Slots {
    /// `values` as slots; `None` unless there are exactly [`PREDICTION_SLOTS`] of them.
    #[must_use]
    pub fn new(values: Vec<u64>) -> Option<Self> {
        (values.len() == PREDICTION_SLOTS).then_some(Self(values))
    }

    /// The value of `slot`; a slot past the last is the last's (the slot from 128 s on).
    #[must_use]
    pub fn get(&self, slot: usize) -> u64 {
        let last = PREDICTION_SLOTS - 1;
        self.0.get(slot.min(last)).copied().unwrap_or(0)
    }

    /// The values, slot by slot.
    #[must_use]
    pub fn as_slice(&self) -> &[u64] {
        &self.0
    }
}

/// The placement mode a prediction was made under (`--placement-curves`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CurveMode {
    /// `shadow`: every job is booked flat; the curves are only judged by.
    Shadow,
    /// `on`: a job whose class has a curve is booked by it on a curve host.
    On,
}

impl CurveMode {
    /// Its name as the flag spells it: `shadow` or `on`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Shadow => "shadow",
            Self::On => "on",
        }
    }
}

/// The four checks of a class's CPU curve, each `true` when it held
/// (`docs/design/placement-profiles-live.md`, section 4). A record of a release before they
/// became measurements was made while they gated the curve: a class booked its curve only
/// while all four held.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CurveChecks {
    /// Check 1: the profile scored 16 runs.
    pub scored: bool,
    /// Check 2: the curve's error was at most 80% of the flat level's.
    pub shaped: bool,
    /// Check 3: at most 3 of the scored runs peaked more than 25% above their predicted peak.
    pub calibrated: bool,
    /// Check 4: at least 12 of the last 16 runs carried a usable CPU series.
    pub usable: bool,
}

impl CurveChecks {
    /// The names of the checks that failed, in order: `scored`, `shaped`, `calibrated`,
    /// `usable`.
    #[must_use]
    pub fn failed(self) -> Vec<&'static str> {
        let all = [
            (self.scored, "scored"),
            (self.shaped, "shaped"),
            (self.calibrated, "calibrated"),
            (self.usable, "usable"),
        ];
        all.into_iter()
            .filter(|(held, _)| !held)
            .map(|(_, name)| name)
            .collect()
    }

    /// The checks as four bits, bit 0 `scored` to bit 3 `usable`, each set when it held.
    fn bits(self) -> u8 {
        u8::from(self.scored)
            | (u8::from(self.shaped) << 1)
            | (u8::from(self.calibrated) << 2)
            | (u8::from(self.usable) << 3)
    }

    /// The checks of [`CurveChecks::bits`].
    fn of_bits(bits: u8) -> Self {
        Self {
            scored: bits & 1 != 0,
            shaped: bits & 2 != 0,
            calibrated: bits & 4 != 0,
            usable: bits & 8 != 0,
        }
    }
}

/// What a job's CPU was predicted from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CpuBasis {
    /// Its class has a curve (it has kept a CPU run; in a record of a release before, it passed
    /// its four checks), or its class has none and its target class's curve books it, or neither
    /// has one and its kind's curve books it ([`CpuPrediction::kind_curve`]): that curve, in
    /// millicores per slot of its age.
    Curve(Slots),
    /// The job named its CPU: it is predicted to use what it named.
    Named,
    /// Its class keeps no profile (no run learned yet, evicted, or no host known): its flat
    /// number.
    NoProfile,
    /// Its class's profile has no curve, so it fails at least one of the four checks, which are
    /// given: its flat number. From the release that books a curve from a class's first CPU run,
    /// that is a profile that has kept no CPU run.
    Gated(CurveChecks),
}

/// What placement predicted of a job's CPU.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CpuPrediction {
    /// Its flat number, in millicores: what its allocation books in every mode.
    pub flat_millis: u64,
    /// What it was predicted from.
    pub basis: CpuBasis,
    /// Whether its host judged it by its curve: under `on`, on a host the settings book by curve,
    /// for a class that books its curve. Otherwise the host judged its flat number.
    pub booked_by_curve: bool,
    /// The curve of its kind (the class its `size-fallback` label names), in millicores per
    /// slot of its age, when neither its own class nor its target class (the class its
    /// `size-class` label names, when it also sends a history key) has a curve and its kind has
    /// one (in a record of a
    /// release before curves were booked from a class's first run: no curve that passed its four
    /// checks, and a kind's that did): the curve its kind would book it by. With a
    /// [`CpuBasis::Curve`] basis that curve is this one, and booked it
    /// (`--placement-kind-curves on`); with any other basis it booked nothing (`shadow`). `None`
    /// for a job whose class or target class has a curve (in a record of a release before the
    /// target was read for CPU: whose class has a curve), that names no kind or whose kind has
    /// none, and in a prediction of a release before the field.
    pub kind_curve: Option<Slots>,
}

/// What a job's memory was predicted from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MemoryBasis {
    /// Its class has a memory curve: in MiB per slot of its age, rounded up. Nothing books it;
    /// the memory shadow projects by it.
    Curve(Slots),
    /// The job named its memory.
    Named,
    /// Its class keeps no profile.
    NoProfile,
    /// Its class's memory profile has scored fewer than 16 runs: it has no curve yet.
    Unscored,
    /// One of its class's last scored runs held more memory than it was charged (its host's
    /// memory ended it): its class reads no curve until that run leaves the window.
    HeldOut,
}

/// What placement predicted of a job's memory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MemoryPrediction {
    /// Its flat booking, in MiB rounded up: what its allocation books in every mode.
    pub flat_mib: u64,
    /// What it was predicted from.
    pub basis: MemoryBasis,
}

/// A host as the placer projected it when it placed the job, before the job was added: what
/// its live jobs were charged at each slot from that moment, what its readings showed beyond
/// them (carried to every slot), and the most it could be booked. In millicores for CPU, in MiB
/// rounded up for memory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostProjection {
    /// What the host's live jobs were charged at each slot ahead (on a curve host, the largest
    /// total of its sum over the slot, readings' corrections included, less the residual).
    pub charged: Slots,
    /// What the host's readings showed beyond the charges, at every slot; on a curve host, what
    /// the scheduler holds beyond the host's jobs (leases and VMs), the same at every slot.
    pub residual: u64,
    /// The most the host could be booked: its cores (a host booked by curve has no CPU slack;
    /// another has its cores times the CPU slack), or its bookable memory.
    pub limit: u64,
}

impl HostProjection {
    /// The projection at `slot` with `booking` added: the charges, the residual and the job's
    /// own booking there.
    #[must_use]
    pub fn with(&self, slot: usize, booking: u64) -> u64 {
        self.charged
            .get(slot)
            .saturating_add(self.residual)
            .saturating_add(booking)
    }
}

/// What placement predicted for one attempt of a job on the host it placed it on (the module
/// docs).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Prediction {
    /// When it was made, in milliseconds since the epoch: the placement walk's time. A host's
    /// slots count from here.
    pub at_ms: u64,
    /// The placement mode.
    pub mode: CurveMode,
    /// The job's CPU.
    pub cpu: CpuPrediction,
    /// The job's memory.
    pub memory: MemoryPrediction,
    /// The host's CPU as the placer projected it, when it kept a CPU table of the host (a host
    /// the settings name, or every host when they name none). `None` otherwise.
    pub host_cpu: Option<HostProjection>,
    /// The host's memory as the placer's memory charge held it (the mean charge: its jobs' rows,
    /// and its other leases with what its reading showed beyond its jobs as the residual), when
    /// the host has a memory capacity and a fresh reading. `None` otherwise.
    pub host_memory: Option<HostProjection>,
}

impl Prediction {
    /// The prediction's job CPU booking at `slot` of its age: its curve's, else its flat number.
    #[must_use]
    pub fn cpu_at(&self, slot: usize) -> u64 {
        match &self.cpu.basis {
            CpuBasis::Curve(curve) => curve.get(slot),
            CpuBasis::Named | CpuBasis::NoProfile | CpuBasis::Gated(_) => self.cpu.flat_millis,
        }
    }

    /// The prediction's job memory at `slot` of its age, in MiB: its curve's, else its flat
    /// booking.
    #[must_use]
    pub fn memory_at(&self, slot: usize) -> u64 {
        match &self.memory.basis {
            MemoryBasis::Curve(curve) => curve.get(slot),
            MemoryBasis::Named
            | MemoryBasis::NoProfile
            | MemoryBasis::Unscored
            | MemoryBasis::HeldOut => self.memory.flat_mib,
        }
    }

    /// The prediction's bytes (the module docs).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = vec![FORMAT];
        field(&mut out, tag::AT_MS, &varint(self.at_ms));
        let mode = match self.mode {
            CurveMode::Shadow => 1,
            CurveMode::On => 2,
        };
        field(&mut out, tag::MODE, &[mode]);
        field(&mut out, tag::CPU_FLAT, &varint(self.cpu.flat_millis));
        let (basis, curve) = match &self.cpu.basis {
            CpuBasis::Curve(curve) => (vec![1], Some(curve)),
            CpuBasis::Named => (vec![2], None),
            CpuBasis::NoProfile => (vec![3], None),
            CpuBasis::Gated(checks) => (vec![4, checks.bits()], None),
        };
        field(&mut out, tag::CPU_BASIS, &basis);
        if let Some(curve) = curve {
            field(&mut out, tag::CPU_CURVE, &slots(curve));
        }
        let flags = u8::from(self.cpu.booked_by_curve);
        field(&mut out, tag::CPU_FLAGS, &[flags]);
        if let Some(curve) = &self.cpu.kind_curve {
            field(&mut out, tag::CPU_KIND_CURVE, &slots(curve));
        }
        field(&mut out, tag::MEMORY_FLAT, &varint(self.memory.flat_mib));
        let (basis, curve) = match &self.memory.basis {
            MemoryBasis::Curve(curve) => (1, Some(curve)),
            MemoryBasis::Named => (2, None),
            MemoryBasis::NoProfile => (3, None),
            MemoryBasis::Unscored => (4, None),
            MemoryBasis::HeldOut => (5, None),
        };
        field(&mut out, tag::MEMORY_BASIS, &[basis]);
        if let Some(curve) = curve {
            field(&mut out, tag::MEMORY_CURVE, &slots(curve));
        }
        for (tag, host) in [
            (tag::HOST_CPU, &self.host_cpu),
            (tag::HOST_MEMORY, &self.host_memory),
        ] {
            if let Some(host) = host {
                let mut value = slots(&host.charged);
                value.extend(varint(host.residual));
                value.extend(varint(host.limit));
                field(&mut out, tag, &value);
            }
        }
        out
    }

    /// The prediction `bytes` hold, as [`Prediction::encode`] wrote them; `None` for bytes it
    /// cannot read: a later format byte, a field cut short, a value it does not know, or a
    /// field it needs missing. Tags it does not know are skipped, and a kind curve it cannot
    /// read reads as none, the rest of the prediction as written.
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let (&format, mut rest) = bytes.split_first()?;
        if format != FORMAT {
            return None;
        }
        let mut fields: [Option<&[u8]>; FIELDS] = [None; FIELDS];
        while !rest.is_empty() {
            let (&tag, after) = rest.split_first()?;
            let (len, after) = read_varint(after)?;
            let len = usize::try_from(len).ok()?;
            let value = after.get(..len)?;
            rest = after.get(len..)?;
            if let Some(slot) = fields.get_mut(usize::from(tag)) {
                *slot = Some(value);
            }
        }
        let get = |tag: u8| fields.get(usize::from(tag)).copied().flatten();
        let number = |tag: u8| get(tag).and_then(whole_varint);
        let mode = match get(tag::MODE)? {
            [1] => CurveMode::Shadow,
            [2] => CurveMode::On,
            _ => return None,
        };
        let cpu_basis = match get(tag::CPU_BASIS)? {
            [1] => CpuBasis::Curve(read_slots(get(tag::CPU_CURVE)?)?.0),
            [2] => CpuBasis::Named,
            [3] => CpuBasis::NoProfile,
            [4, bits] => CpuBasis::Gated(CurveChecks::of_bits(*bits)),
            _ => return None,
        };
        let flags = match get(tag::CPU_FLAGS)? {
            [flags] => *flags,
            _ => return None,
        };
        let memory_basis = match get(tag::MEMORY_BASIS)? {
            [1] => MemoryBasis::Curve(read_slots(get(tag::MEMORY_CURVE)?)?.0),
            [2] => MemoryBasis::Named,
            [3] => MemoryBasis::NoProfile,
            [4] => MemoryBasis::Unscored,
            [5] => MemoryBasis::HeldOut,
            _ => return None,
        };
        let host = |tag: u8| -> Option<Option<HostProjection>> {
            let Some(value) = get(tag) else {
                return Some(None);
            };
            let (charged, rest) = read_slots(value)?;
            let (residual, rest) = read_varint(rest)?;
            let limit = whole_varint(rest)?;
            Some(Some(HostProjection {
                charged,
                residual,
                limit,
            }))
        };
        Some(Self {
            at_ms: number(tag::AT_MS)?,
            mode,
            cpu: CpuPrediction {
                flat_millis: number(tag::CPU_FLAT)?,
                basis: cpu_basis,
                booked_by_curve: flags & 1 != 0,
                kind_curve: get(tag::CPU_KIND_CURVE).and_then(whole_slots),
            },
            memory: MemoryPrediction {
                flat_mib: number(tag::MEMORY_FLAT)?,
                basis: memory_basis,
            },
            host_cpu: host(tag::HOST_CPU)?,
            host_memory: host(tag::HOST_MEMORY)?,
        })
    }
}

/// `value` as a LEB128 varint.
fn varint(mut value: u64) -> Vec<u8> {
    let mut out = Vec::new();
    loop {
        let low = u8::try_from(value & 0x7f).unwrap_or(0);
        value >>= 7;
        if value == 0 {
            out.push(low);
            return out;
        }
        out.push(low | 0x80);
    }
}

/// The LEB128 varint at the start of `bytes`, and the bytes after it; `None` when it is cut
/// short or does not fit 64 bits.
fn read_varint(bytes: &[u8]) -> Option<(u64, &[u8])> {
    let mut value = 0u64;
    for (at, byte) in bytes.iter().enumerate() {
        let shift = u32::try_from(at * 7).ok()?;
        let part = u64::from(byte & 0x7f);
        if shift > 63 || (shift == 63 && part > 1) {
            return None;
        }
        value |= part << shift;
        if byte & 0x80 == 0 {
            return Some((value, bytes.get(at + 1..)?));
        }
    }
    None
}

/// The varint that is the whole of `bytes`.
fn whole_varint(bytes: &[u8]) -> Option<u64> {
    let (value, rest) = read_varint(bytes)?;
    rest.is_empty().then_some(value)
}

/// `slots` as varints, each the zigzag of its difference from the slot before (the first's
/// from 0), taken modulo 2^64 so that every value reads back exactly: a curve that moves little
/// takes a byte a slot.
fn slots(slots: &Slots) -> Vec<u8> {
    let mut out = Vec::new();
    let mut before = 0u64;
    for value in slots.as_slice() {
        let delta = value.wrapping_sub(before);
        // The difference as a two's complement number, zigzagged: 0, -1, 1, -2 to 0, 1, 2, 3.
        let negative = delta >> 63;
        let zigzag = (delta << 1) ^ 0u64.wrapping_sub(negative);
        out.extend(varint(zigzag));
        before = *value;
    }
    out
}

/// The [`PREDICTION_SLOTS`] slots at the start of `bytes`, as [`slots`] wrote them, and the
/// bytes after them.
fn read_slots(mut bytes: &[u8]) -> Option<(Slots, &[u8])> {
    let mut values = Vec::with_capacity(PREDICTION_SLOTS);
    let mut before = 0u64;
    for _ in 0..PREDICTION_SLOTS {
        let (zigzag, rest) = read_varint(bytes)?;
        bytes = rest;
        let delta = (zigzag >> 1) ^ 0u64.wrapping_sub(zigzag & 1);
        before = before.wrapping_add(delta);
        values.push(before);
    }
    Some((Slots::new(values)?, bytes))
}

/// The slots that are the whole of `bytes`.
fn whole_slots(bytes: &[u8]) -> Option<Slots> {
    let (slots, rest) = read_slots(bytes)?;
    rest.is_empty().then_some(slots)
}

/// Appends the field `tag` holding `value` to `out`.
fn field(out: &mut Vec<u8>, tag: u8, value: &[u8]) {
    out.push(tag);
    out.extend(varint(u64::try_from(value.len()).unwrap_or(u64::MAX)));
    out.extend_from_slice(value);
}
