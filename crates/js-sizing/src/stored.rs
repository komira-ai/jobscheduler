//! The stored form of a [`Key`], of what one class's profiles learned ([`StoredClass`]) and of what
//! its memory checks measured ([`StoredMemoryChecks`]): what a server keeps in its state store
//! beside each [`Summary`](crate::Summary)'s own stored form
//! (`codec`), so that the next server books every class from its first pass as the last one did
//! (`docs/design/sizing.md`, "Where the history lives").
//!
//! Each is a version byte and then its fields in order: an integer as an unsigned LEB128 varint,
//! a flag as one byte, 0 or 1, a text as its length and its UTF-8 bytes, a list as its length and
//! its items. The same value always encodes to the same bytes, and a record decodes only when it
//! is exactly the bytes its value encodes to: another version, a record cut short or followed by
//! more bytes, an integer not in its shortest form or past its type, a flag other than 0 or 1, and
//! a list longer than the value keeps (more than [`MAX_RUNS`](crate::MAX_RUNS) runs,
//! [`START_SLOTS`](crate::START_SLOTS) slots, [`CHECK_RUNS`](crate::CHECK_RUNS) checks or
//! [`MAX_POINTS`](crate::MAX_POINTS) points) all decode to `None`.
//!
//! A class's series of its kept runs ([`StoredRunCurves`]) is such a record: for CPU and then for
//! memory, the period in seconds and a list of at most [`MAX_RUNS`](crate::MAX_RUNS) runs, each
//! its end time, granularity in seconds, length in milliseconds and a list of its points.

use crate::Key;
use crate::curve::SeriesWindow;
use crate::memory_checks::HeldOutWindow;
use crate::memory_curve::HeldOut;
use crate::profile::{CPU_UNIT, MEMORY_UNIT, Profile};
use crate::run_curves::RunCurves;
use crate::tail_spans::TailSpans;

/// The version byte of a stored [`Key`].
const KEY_VERSION: u8 = 1;

/// The version byte of a stored [`StoredClass`].
const CLASS_VERSION: u8 = 1;

/// The version byte of a stored [`StoredMemoryChecks`].
const MEMORY_CHECKS_VERSION: u8 = 1;

/// The version byte of a stored [`StoredTailSpans`].
const TAIL_SPANS_VERSION: u8 = 1;

/// The version byte of a stored [`StoredRunCurves`].
const RUN_CURVES_VERSION: u8 = 1;

/// The longest text a stored key holds: an instance's or a platform's name.
const MAX_TEXT: usize = 4096;

/// What one class's profiles learned, as a server keeps it: its CPU profile (in
/// [`CPU_UNIT`]), whether each of its last runs carried a usable CPU series, its memory profile
/// (in [`MEMORY_UNIT`]), whether each of its last scored runs held more memory than it was
/// charged, and when its latest run ended, in milliseconds since the epoch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredClass {
    /// The CPU profile; decoded in [`CPU_UNIT`].
    pub cpu: Profile,
    /// Check 4's window: whether each of the last runs carried a usable CPU series.
    pub series: SeriesWindow,
    /// The memory profile; decoded in [`MEMORY_UNIT`].
    pub memory: Profile,
    /// Check 3's window: whether each of the last scored runs held more than its charge.
    pub held_out: HeldOut,
    /// When the class's latest run ended, in milliseconds since the epoch.
    pub last_ended_ms: u64,
}

impl StoredClass {
    /// The stored form: a version byte and the fields in order (the module docs).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Writer::new(CLASS_VERSION);
        self.cpu.write(&mut out);
        self.series.write(&mut out);
        self.memory.write(&mut out);
        self.held_out.write(&mut out);
        out.varint(self.last_ended_ms);
        out.bytes
    }

    /// The class `bytes` hold, its CPU profile in [`CPU_UNIT`] and its memory profile in
    /// [`MEMORY_UNIT`]; `None` for anything that is not exactly such a record (the module docs).
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        decoded(bytes, Self::read, Self::encode)
    }

    /// The fields after the version byte.
    fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            cpu: Profile::read(CPU_UNIT, input)?,
            series: SeriesWindow::read(input)?,
            memory: Profile::read(MEMORY_UNIT, input)?,
            held_out: HeldOut::read(input)?,
            last_ended_ms: input.varint()?,
        })
    }
}

/// What one class's memory checks measured, as a server keeps it beside the class's
/// [`StoredClass`]: whether each of its last runs recorded a whole memory series (check 5), and how
/// each did against the memory curve its class had before it (checks 3 and 4). A record of its
/// own, so a server of a build before it, which reads no such record, keeps the class's profiles.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StoredMemoryChecks {
    /// Check 5's window: whether each of the last runs recorded a whole memory series.
    pub series: SeriesWindow,
    /// Checks 3 and 4's window: how each of the last runs did against the curve before it.
    pub scored: HeldOutWindow,
}

impl StoredMemoryChecks {
    /// The stored form: a version byte and the two windows in order (the module docs).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Writer::new(MEMORY_CHECKS_VERSION);
        self.series.write(&mut out);
        self.scored.write(&mut out);
        out.bytes
    }

    /// The windows `bytes` hold; `None` for anything that is not exactly such a record (the
    /// module docs).
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        decoded(bytes, Self::read, Self::encode)
    }

    /// The fields after the version byte.
    fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            series: SeriesWindow::read(input)?,
            scored: HeldOutWindow::read(input)?,
        })
    }
}

/// What one class's kept memory runs held span by span after 128 s ([`TailSpans`]), as a server
/// keeps it beside the class's [`StoredClass`]. A record of its own, so a server of a build before
/// it, which reads no such record, keeps the class's profiles, and a class with no such record
/// (one a server of such a build wrote) charges each of its runs its peak after 128 s in every
/// span it reached.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StoredTailSpans {
    /// Each kept memory run's end time and spans, the oldest first.
    pub spans: TailSpans,
}

impl StoredTailSpans {
    /// The stored form: a version byte, then each run's end time and the list of its spans, the
    /// oldest run first (the module docs).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Writer::new(TAIL_SPANS_VERSION);
        self.spans.write(&mut out);
        out.bytes
    }

    /// The spans `bytes` hold; `None` for anything that is not exactly such a record (the module
    /// docs), of more than [`crate::MAX_RUNS`] runs or a run of more than [`crate::TAIL_SPANS`]
    /// spans.
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        decoded(bytes, Self::read, Self::encode)
    }

    /// The fields after the version byte.
    fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            spans: TailSpans::read(input)?,
        })
    }
}

/// The series of what one class's kept runs used, per resource ([`RunCurves`]), as a server keeps it
/// beside the class's [`StoredClass`]: what a class's curve is read from. A record of its own and
/// its own version (1), so a server of a build before it, which reads no such record, keeps the
/// class's profiles and the spans it reads, and a class with no such record (one a server of such a
/// build wrote) has its curve converted from its profiles ([`RunCurves::completed`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StoredRunCurves {
    /// The CPU runs' series, in sixteenths of a core.
    pub cpu: RunCurves,
    /// The memory runs' series, in MiB.
    pub memory: RunCurves,
}

impl StoredRunCurves {
    /// The stored form: a version byte, then for CPU and for memory the period in seconds the runs
    /// are read at and each kept run's end time, granularity, length in milliseconds and points,
    /// the oldest run first (the module docs).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Writer::new(RUN_CURVES_VERSION);
        self.cpu.write(&mut out);
        self.memory.write(&mut out);
        out.bytes
    }

    /// The series `bytes` hold; `None` for anything that is not exactly such a record (the module
    /// docs), of more than [`crate::MAX_RUNS`] runs a resource, a run of no point or of more than
    /// [`crate::MAX_POINTS`], a granularity that is not a power of two (or past
    /// [`crate::MAX_GRANULARITY_SECS`]), a length outside its last point's span, or a period the
    /// runs do not give.
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        decoded(bytes, Self::read, Self::encode)
    }

    /// The fields after the version byte.
    fn read(input: &mut Reader<'_>) -> Option<Self> {
        Some(Self {
            cpu: RunCurves::read(input)?,
            memory: RunCurves::read(input)?,
        })
    }
}

impl Key {
    /// The stored form: a version byte, the instance and the platform as texts, whether the basis
    /// is the Mac footprint, the shape, whether there is a configuration and its hash (0 when
    /// there is none).
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Writer::new(KEY_VERSION);
        self.write(&mut out);
        out.bytes
    }

    /// The key `bytes` hold; `None` for anything that is not exactly such a record (the module
    /// docs).
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        decoded(bytes, Self::read, Self::encode)
    }
}

/// The value `bytes` hold after their version byte, read by `read`, when `bytes` are exactly
/// what `encode` makes of it.
fn decoded<T>(
    bytes: &[u8],
    read: fn(&mut Reader<'_>) -> Option<T>,
    encode: fn(&T) -> Vec<u8>,
) -> Option<T> {
    let mut input = Reader {
        bytes: bytes.get(1..)?,
    };
    let value = read(&mut input)?;
    Some(value).filter(|value| encode(value) == bytes)
}

/// The bytes of a record being written.
pub(crate) struct Writer {
    bytes: Vec<u8>,
}

impl Writer {
    /// A record that begins with `version`.
    fn new(version: u8) -> Self {
        Self {
            bytes: vec![version],
        }
    }

    /// `value` as an unsigned LEB128 varint: seven bits a byte, the lowest first, each byte but
    /// the last with its top bit set.
    pub(crate) fn varint(&mut self, mut value: u64) {
        while value >= 0x80 {
            self.bytes.push((value & 0x7f) as u8 | 0x80);
            value >>= 7;
        }
        self.bytes.push(value as u8);
    }

    /// A list's length.
    pub(crate) fn len(&mut self, len: usize) {
        self.varint(u64::try_from(len).unwrap_or(u64::MAX));
    }

    /// `value` as one byte, 1 or 0.
    pub(crate) fn flag(&mut self, value: bool) {
        self.bytes.push(u8::from(value));
    }

    /// `text` as its length and its UTF-8 bytes.
    pub(crate) fn text(&mut self, text: &str) {
        self.len(text.len());
        self.bytes.extend_from_slice(text.as_bytes());
    }
}

/// The bytes of a record not read yet.
pub(crate) struct Reader<'a> {
    bytes: &'a [u8],
}

impl Reader<'_> {
    /// The next byte; `None` at the end.
    fn byte(&mut self) -> Option<u8> {
        let (&byte, rest) = self.bytes.split_first()?;
        self.bytes = rest;
        Some(byte)
    }

    /// The next unsigned LEB128 varint, of at most ten bytes; `None` at the end, or when ten
    /// bytes all carry on. Bits past 64 are dropped, so the value does not encode back to them.
    pub(crate) fn varint(&mut self) -> Option<u64> {
        let mut value = 0u64;
        for shift in (0..64).step_by(7) {
            let byte = self.byte()?;
            value |= u64::from(byte & 0x7f) << shift;
            if byte & 0x80 == 0 {
                return Some(value);
            }
        }
        None
    }

    /// The next varint as a `u32`; `None` past `u32::MAX`.
    pub(crate) fn u32(&mut self) -> Option<u32> {
        u32::try_from(self.varint()?).ok()
    }

    /// The next varint as a `u8`; `None` past `u8::MAX`.
    pub(crate) fn u8(&mut self) -> Option<u8> {
        u8::try_from(self.varint()?).ok()
    }

    /// The next list's length; `None` past `most`.
    pub(crate) fn len(&mut self, most: usize) -> Option<usize> {
        let len = usize::try_from(self.varint()?).ok()?;
        Some(len).filter(|len| *len <= most)
    }

    /// The next flag: any byte but 0 reads as set, and encodes back as 1 only.
    pub(crate) fn flag(&mut self) -> Option<bool> {
        Some(self.byte()? != 0)
    }

    /// The next text, of at most [`MAX_TEXT`] bytes of UTF-8.
    pub(crate) fn text(&mut self) -> Option<String> {
        let len = self.len(MAX_TEXT)?;
        let (text, rest) = self.bytes.split_at_checked(len)?;
        self.bytes = rest;
        String::from_utf8(text.to_vec()).ok()
    }

    /// The next list of up to `most` items, each read by `read`.
    pub(crate) fn list<T, C: FromIterator<T>>(
        &mut self,
        most: usize,
        read: fn(&mut Self) -> Option<T>,
    ) -> Option<C> {
        let len = self.len(most)?;
        (0..len).map(|_| read(self)).collect()
    }
}
