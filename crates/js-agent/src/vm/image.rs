//! The guest image a Linux host's VM store holds: `<store>/base/manifest.json` is the image's
//! manifest (the `js-vm-image` rule), and the image's reference is `<name>@sha256:<hex>` with
//! `name` the manifest's `name` field and the digest the SHA-256 of the manifest file's bytes.

use std::path::{Path, PathBuf};

use js_types::VmImage;
use serde::Deserialize;
use sha2::{Digest as _, Sha256};

/// The part of the manifest the reference needs; the rest of it is the image builder's.
#[derive(Deserialize)]
struct Named {
    name: String,
}

/// The reference of the one image the store at `store` holds.
///
/// # Errors
///
/// The manifest cannot be read, is not JSON with a `name`, or its name and digest do not make
/// a [`VmImage`]; the text says which, and holds no byte of the manifest.
pub fn store_image(store: &Path) -> Result<VmImage, String> {
    let path = manifest_of(store);
    let bytes = std::fs::read(&path).map_err(|why| format!("{}: {why}", path.display()))?;
    image_of(&path, &bytes)
}

/// `<store>/base/manifest.json`.
pub(crate) fn manifest_of(store: &Path) -> PathBuf {
    store.join("base").join("manifest.json")
}

/// The reference of the image whose manifest, read from `path`, is `bytes`.
///
/// # Errors
///
/// The bytes are not JSON with a `name`, or the name and digest do not make a [`VmImage`];
/// the text names `path` and holds no byte of the manifest.
pub(crate) fn image_of(path: &Path, bytes: &[u8]) -> Result<VmImage, String> {
    let named: Named = serde_json::from_slice(bytes)
        .map_err(|why| format!("{}: not an image manifest: {why}", path.display()))?;
    let hex = hex::encode(Sha256::digest(bytes));
    VmImage::of(&named.name, &hex).map_err(|why| format!("{}: {why}", path.display()))
}
