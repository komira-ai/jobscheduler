//! The ids of jobs, allocations and server instances, the names of the clients that submit
//! jobs, and where minted ids come from.
//!
//! A job id ([`JobId`], defined in `js-types` so that the pure cores name the same type) is
//! the client's (1 to 100 bytes of letters, digits, `.`, `_` and `-`) or 128 bits the store
//! mints, written as 32 lowercase hex digits, which is itself a valid job id. An
//! allocation id is 128 bits minted at every placement. Minted bits come from an [`IdSource`]
//! the store is given: [`RandomIds`] in a service, a scripted source in tests. Nothing here
//! keeps a counter, so no id depends on how often a process has started.

use std::fmt;
use std::num::NonZeroU32;
#[cfg(any(test, feature = "test-support"))]
use std::sync::{Mutex, PoisonError};

pub use js_types::{JobId, JobIdError, MAX_JOB_ID_LEN};

/// The longest client name, in bytes.
pub const MAX_CLIENT_NAME_LEN: usize = 40;

/// The name of the client whose token is the server's own (`--token-file`).
pub const DEFAULT_CLIENT_NAME: &str = "default";

/// The name of a client of the job service, as the server's configuration names it: 1 to 40
/// bytes of ASCII letters, digits, `.`, `_` and `-`. A job's record keeps the name of the
/// client that submitted it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ClientName(String);

/// Text that is not a client name. It does not repeat the text, which could be a secret
/// written in the wrong place.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("a client name must be 1 to 40 bytes of letters, digits, '.', '_' and '-'")]
pub struct ClientNameError;

impl ClientName {
    /// The client name `text`.
    ///
    /// # Errors
    /// [`ClientNameError`] when `text` is empty, longer than [`MAX_CLIENT_NAME_LEN`] bytes, or
    /// holds a byte outside the alphabet of a job id.
    pub fn parse(text: &str) -> Result<ClientName, ClientNameError> {
        let in_range = (1..=MAX_CLIENT_NAME_LEN).contains(&text.len());
        let in_alphabet = text.bytes().all(is_id_byte);
        if [in_range, in_alphabet].into_iter().all(|ok| ok) {
            Ok(ClientName(text.to_owned()))
        } else {
            Err(ClientNameError)
        }
    }

    /// The client named [`DEFAULT_CLIENT_NAME`].
    #[must_use]
    pub fn default_client() -> ClientName {
        ClientName(DEFAULT_CLIENT_NAME.to_owned())
    }

    /// The name as text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for ClientName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// The name of one server instance among those that share a store, as a claim it holds
/// records it: the same text the dispatch queue records as a message's `claimed_by`. Two
/// instances over one store are given two names.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct InstanceId(String);

impl InstanceId {
    /// The instance named `name`.
    #[must_use]
    pub fn new(name: impl Into<String>) -> InstanceId {
        InstanceId(name.into())
    }

    /// The name as text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for InstanceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Whether `byte` is in the job id alphabet.
fn is_id_byte(byte: u8) -> bool {
    matches!(byte, b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'_' | b'-')
}

/// `bits` as 32 lowercase hex digits.
fn hex(bits: [u8; 16]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(32);
    for byte in bits {
        out.push(char::from(DIGITS[usize::from(byte >> 4)]));
        out.push(char::from(DIGITS[usize::from(byte & 0x0f)]));
    }
    out
}

/// The id of one allocation: 128 bits minted when the job is placed. A job placed again
/// after a requeue gets a new one, so the job id with the allocation id names one placement
/// and a late report about an earlier one cannot be taken for the current one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct AllocationId([u8; 16]);

impl AllocationId {
    /// The allocation id of `bits`.
    #[must_use]
    pub const fn from_bits(bits: [u8; 16]) -> AllocationId {
        AllocationId(bits)
    }

    /// The 128 bits.
    #[must_use]
    pub const fn bits(&self) -> [u8; 16] {
        self.0
    }
}

impl fmt::Display for AllocationId {
    /// 32 lowercase hex digits.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&hex(self.0))
    }
}

/// The system's random source failed to give bits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("the system random source failed (code {code})")]
pub struct MintError {
    /// The source's error code.
    pub code: NonZeroU32,
}

/// Where the store's minted ids come from.
pub trait IdSource: Send + Sync {
    /// 128 bits no earlier call of any source has returned, as far as the source can tell.
    ///
    /// # Errors
    /// [`MintError`] when the source cannot give them.
    fn mint(&self) -> Result<[u8; 16], MintError>;
}

/// 128 bits from the operating system's random source per id: two stores, two processes or
/// two boots of one service mint the same id with odds of about one in 2^64 after 2^32 ids.
#[derive(Debug, Clone, Copy, Default)]
pub struct RandomIds;

impl IdSource for RandomIds {
    fn mint(&self) -> Result<[u8; 16], MintError> {
        from_draw(draw())
    }
}

/// 16 bytes from the operating system.
fn draw() -> Result<[u8; 16], getrandom::Error> {
    let mut bits = [0u8; 16];
    getrandom::getrandom(&mut bits).map(|()| bits)
}

/// A draw as the source answers it.
fn from_draw(drawn: Result<[u8; 16], getrandom::Error>) -> Result<[u8; 16], MintError> {
    drawn.map_err(|error| MintError { code: error.code() })
}

/// A source that returns the ids it was given, in order, starting over after the last, so a
/// test decides which mint collides. Test support.
#[cfg(any(test, feature = "test-support"))]
#[derive(Debug)]
pub struct ScriptedIds {
    script: Vec<[u8; 16]>,
    next: Mutex<usize>,
}

#[cfg(any(test, feature = "test-support"))]
impl ScriptedIds {
    /// A source that returns `first`, then each of `rest`, then starts over.
    #[must_use]
    pub fn new(first: [u8; 16], rest: impl IntoIterator<Item = [u8; 16]>) -> ScriptedIds {
        ScriptedIds {
            script: std::iter::once(first).chain(rest).collect(),
            next: Mutex::new(0),
        }
    }
}

#[cfg(any(test, feature = "test-support"))]
impl IdSource for ScriptedIds {
    fn mint(&self) -> Result<[u8; 16], MintError> {
        let mut next = self.next.lock().unwrap_or_else(PoisonError::into_inner);
        let bits = self.script[*next % self.script.len()];
        *next += 1;
        Ok(bits)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALLOWED: &[u8] = b"abcxyzABCXYZ0189._-";

    // Catches a client name bound off by one at either end, an alphabet that admits a
    // separator, a space, `=` or a byte of a multi-byte character, and a refusal that repeats
    // the text (which may be a token written where the name belongs).
    #[test]
    fn client_name_grammar_is_enforced() {
        let longest: String = ALLOWED
            .iter()
            .cycle()
            .take(MAX_CLIENT_NAME_LEN)
            .map(|b| char::from(*b))
            .collect();
        for good in ["a", longest.as_str(), "ci.Build_1-a", "default"] {
            let name = ClientName::parse(good).expect("a client name");
            assert_eq!((name.as_str(), name.to_string()), (good, good.to_owned()));
        }
        let too_long = "a".repeat(MAX_CLIENT_NAME_LEN + 1);
        for bad in ["", too_long.as_str(), "a/b", "a b", "a=b", "caf\u{e9}"] {
            assert_eq!(ClientName::parse(bad), Err(ClientNameError), "{bad:?}");
        }
        assert_eq!(
            ClientName::parse(DEFAULT_CLIENT_NAME),
            Ok(ClientName::default_client())
        );
        assert_eq!(ClientName::default_client().as_str(), "default");
        assert_eq!(
            ClientNameError.to_string(),
            "a client name must be 1 to 40 bytes of letters, digits, '.', '_' and '-'"
        );
    }

    // Catches an allocation id written other than as 32 lowercase hex digits in byte order,
    // and minted job ids and allocation ids that spell the same bits differently.
    #[test]
    fn minted_ids_are_32_lowercase_hex_digits() {
        let bits = [
            0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54,
            0x32, 0x10,
        ];
        let id = JobId::minted(bits);
        assert_eq!(id.as_str(), "0123456789abcdeffedcba9876543210");
        assert_eq!(JobId::parse(id.as_str()), Ok(id));
        let allocation = AllocationId::from_bits(bits);
        assert_eq!(allocation.bits(), bits);
        assert_eq!(allocation.to_string(), "0123456789abcdeffedcba9876543210");
    }

    // Catches an instance name that is changed on the way in or out.
    #[test]
    fn an_instance_id_keeps_its_name() {
        let instance = InstanceId::new("server-a");
        assert_eq!(
            (instance.as_str(), instance.to_string()),
            ("server-a", "server-a".to_owned())
        );
        assert_eq!(instance, InstanceId::new(String::from("server-a")));
    }

    // Catches a source that hands out the same bits twice, or bits of the wrong length.
    #[test]
    fn random_ids_differ_from_draw_to_draw() {
        let first = RandomIds.mint().expect("the system random source works");
        let second = RandomIds.mint().expect("the system random source works");
        assert_ne!(first, second);
    }

    // Catches a failed draw turned into bits (all zeros, say) instead of an error.
    #[test]
    fn a_failed_draw_is_an_error_with_its_code() {
        let failed = from_draw(Err(getrandom::Error::UNEXPECTED));
        assert_eq!(
            failed,
            Err(MintError {
                code: getrandom::Error::UNEXPECTED.code()
            })
        );
        let said = failed.expect_err("a failed draw").to_string();
        assert!(
            said.starts_with("the system random source failed (code "),
            "{said}"
        );
    }

    // Catches a script that does not start over after its last id.
    #[test]
    fn a_script_repeats_from_its_start() {
        let script = ScriptedIds::new([1; 16], [[2; 16]]);
        let minted: Vec<[u8; 16]> = (0..3).map(|_| script.mint().expect("scripted")).collect();
        assert_eq!(minted, [[1; 16], [2; 16], [1; 16]]);
    }
}
