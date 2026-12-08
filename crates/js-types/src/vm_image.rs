//! The guest image of a VM job: `<name>@sha256:<64 hex>` (`docs/design/vm-leases-linux.md`,
//! sections 1.1 and 2.7), the one grammar the job service checks a job's `vm.image` with and the
//! agent reports its store's images in (`vm.image` of the hello).
//!
//! The digest is the SHA-256 of the image's manifest; the name is a label, and two references
//! with the same digest name the same image whatever their names (js-caps matches `vm.image` by
//! digest alone). The name is held to the image target's grammar, `[a-z0-9][a-z0-9._-]*`, and to
//! at most [`MAX_VM_IMAGE_NAME_LEN`] bytes, so that a whole reference fits the hello's 128-byte
//! capability value. It never holds a comma, a space or an `@`.

use std::fmt;

/// The longest name of a guest image, in bytes: 56, so that `<name>@sha256:<64 hex>` is at most
/// 128 bytes, the most a hello capability value holds.
pub const MAX_VM_IMAGE_NAME_LEN: usize = 56;

/// The most guest paths a VM job may name to be copied out of its VM after it stops.
pub const MAX_VM_OUTPUTS: usize = 64;

/// What comes between the name and the hex digits.
const DIGEST_PREFIX: &str = "@sha256:";
/// Hex digits in the digest.
const DIGEST_HEX_LEN: usize = 64;

/// Why text is not a guest image reference.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum VmImageError {
    /// There is no `@sha256:` and so no digest.
    #[error("a guest image needs a digest: <name>@sha256:<64 lower-case hex digits>")]
    NoDigest,
    /// The digest is not 64 lower-case hex digits.
    #[error("the digest of a guest image must be 64 lower-case hex digits")]
    BadDigest,
    /// The name is empty, too long, or not `[a-z0-9][a-z0-9._-]*`.
    #[error(
        "the name of a guest image must be 1 to 56 bytes of a-z, 0-9, dot, underscore and dash, starting with a letter or digit"
    )]
    BadName,
}

/// A guest image named by its digest: `<name>@sha256:<64 hex>`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct VmImage {
    text: String,
    at: usize,
}

impl VmImage {
    /// The reference `text`.
    ///
    /// # Errors
    ///
    /// [`VmImageError`] naming what is missing or malformed; never a byte of the text.
    pub fn parse(text: &str) -> Result<Self, VmImageError> {
        let at = text.find(DIGEST_PREFIX).ok_or(VmImageError::NoDigest)?;
        let hex = &text[at + DIGEST_PREFIX.len()..];
        let hex_ok = [
            hex.len() == DIGEST_HEX_LEN,
            hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
        ];
        if !hex_ok.into_iter().all(|ok| ok) {
            return Err(VmImageError::BadDigest);
        }
        let name = &text[..at];
        if !is_name(name) {
            return Err(VmImageError::BadName);
        }
        Ok(Self {
            text: text.to_owned(),
            at,
        })
    }

    /// The image `name` with the digest `hex` (64 lower-case hex digits, without `sha256:`).
    ///
    /// # Errors
    ///
    /// As [`Self::parse`] of `<name>@sha256:<hex>`.
    pub fn of(name: &str, hex: &str) -> Result<Self, VmImageError> {
        Self::parse(&format!("{name}{DIGEST_PREFIX}{hex}"))
    }

    /// The name, before the `@`.
    pub fn name(&self) -> &str {
        &self.text[..self.at]
    }

    /// The digest, as `sha256:<hex>`: what two references are compared on.
    pub fn digest(&self) -> &str {
        &self.text[self.at + 1..]
    }

    /// The whole reference, `<name>@sha256:<hex>`.
    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// Whether `self` and `other` name the same image: the same digest, whatever the names.
    pub fn same_image(&self, other: &VmImage) -> bool {
        self.digest() == other.digest()
    }
}

impl fmt::Display for VmImage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.text)
    }
}

/// Whether `name` is an image name: 1 to [`MAX_VM_IMAGE_NAME_LEN`] bytes of
/// `[a-z0-9][a-z0-9._-]*`.
fn is_name(name: &str) -> bool {
    let first = name
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() | b.is_ascii_digit());
    let rest = name
        .bytes()
        .all(|b| b.is_ascii_lowercase() | b.is_ascii_digit() | matches!(b, b'.' | b'_' | b'-'));
    first & rest & (name.len() <= MAX_VM_IMAGE_NAME_LEN)
}

#[cfg(test)]
mod tests {
    use super::*;

    const HEX: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    /// Asserts that a reference of a name and 64 lower-case hex digits parses and gives its
    /// parts back, that the longest name makes a reference of exactly 128 bytes, and that two
    /// references with one digest name the same image whatever their names. Catches a parser
    /// that keeps the `@` in the digest, or one that compares names.
    #[test]
    fn a_reference_gives_its_name_and_digest() {
        let image = VmImage::parse(&format!("blackbox@sha256:{HEX}")).expect("parses");
        assert_eq!(image.name(), "blackbox");
        assert_eq!(image.digest(), format!("sha256:{HEX}"));
        assert_eq!(image.as_str(), format!("blackbox@sha256:{HEX}"));
        assert_eq!(image.to_string(), image.as_str());
        let longest = "a".repeat(MAX_VM_IMAGE_NAME_LEN);
        let long = VmImage::of(&longest, HEX).expect("the longest name");
        assert_eq!(long.as_str().len(), 128);
        let other = VmImage::of("other-name_1.2", HEX).expect("parses");
        assert!(image.same_image(&other));
        let differs = VmImage::of("blackbox", &HEX.replace('0', "f")).expect("parses");
        assert!(!image.same_image(&differs));
    }

    /// Asserts each refusal: no digest, a digest that is short, long, upper-case or not
    /// sha256, and a name that is empty, too long by one byte, starts with a dash or holds an
    /// upper-case letter, a comma, a space, a colon or an `@`. Catches a grammar that lets a
    /// comma (the hello's list separator) or a tag into a reference.
    #[test]
    fn a_malformed_reference_is_refused_naming_the_part() {
        let cases: [(String, VmImageError); 14] = [
            ("blackbox".into(), VmImageError::NoDigest),
            (format!("blackbox@sha512:{HEX}"), VmImageError::NoDigest),
            (
                format!("blackbox@sha256:{}", &HEX[1..]),
                VmImageError::BadDigest,
            ),
            (format!("blackbox@sha256:{HEX}0"), VmImageError::BadDigest),
            (
                format!("blackbox@sha256:{}", HEX.to_uppercase()),
                VmImageError::BadDigest,
            ),
            (format!("@sha256:{HEX}"), VmImageError::BadName),
            (
                format!("{}@sha256:{HEX}", "a".repeat(MAX_VM_IMAGE_NAME_LEN + 1)),
                VmImageError::BadName,
            ),
            (format!("-box@sha256:{HEX}"), VmImageError::BadName),
            (format!("Box@sha256:{HEX}"), VmImageError::BadName),
            (format!("a,b@sha256:{HEX}"), VmImageError::BadName),
            (format!("a b@sha256:{HEX}"), VmImageError::BadName),
            (format!("box:1@sha256:{HEX}"), VmImageError::BadName),
            (format!("a@b@sha256:{HEX}"), VmImageError::BadName),
            (
                format!("box@sha256:{HEX}@sha256:{HEX}"),
                VmImageError::BadDigest,
            ),
        ];
        for (text, error) in cases {
            assert_eq!(VmImage::parse(&text), Err(error), "{text}");
        }
    }
}
