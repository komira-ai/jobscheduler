//! The layer of the fixture tree as this packer makes it, kept as two files that the Mojo package
//! `src/js_bundle` reads in its own tests (its `test_data`): `fixtures/layer.tar`, the tar stream, and
//! `fixtures/layer.tar.zst`, the layer blob. The tar stream is the format: the Mojo packer must make
//! the same bytes. The blob is one zstd frame of this packer's encoder, which another encoder writes
//! differently; what both packers share is that each blob unpacks to the fixture tree, so the Mojo
//! tests unpack this blob and their own and compare the trees, and pin no compressed digest.

mod layer;

use std::os::fd::AsFd as _;

use js_bundle::media::LayerEncoding;
use js_bundle::{pack_layer, pack_tar, unpack_layer};
use layer::{Scratch, diff_id_of, fixture, limits, snapshot};

/// The tar stream this packer makes of the fixture tree.
const LAYER_TAR: &[u8] = include_bytes!("fixtures/layer.tar");
/// The layer blob this packer makes of the fixture tree.
const LAYER_ZST: &[u8] = include_bytes!("fixtures/layer.tar.zst");

fn fixture_tree() -> Scratch {
    let scratch = Scratch::new();
    fixture(&scratch.root(), false);
    scratch
}

/// The committed tar stream is the one the packer makes of the fixture tree, byte for byte.
#[test]
fn the_packer_makes_the_shared_tar_stream() {
    let packed = pack_tar(&fixture_tree().root()).unwrap();
    assert!(
        packed.bytes == LAYER_TAR,
        "the tar stream moved; its {} bytes are {}",
        packed.bytes.len(),
        hex::encode(&packed.bytes)
    );
}

/// The committed blob is the one the packer makes of the fixture tree, byte for byte, and
/// its diff id is the digest of the committed tar stream.
#[test]
fn the_packer_makes_the_shared_layer_blob() {
    let packed = pack_layer(&fixture_tree().root()).unwrap();
    assert!(
        packed.blob == LAYER_ZST,
        "the layer blob moved; its {} bytes are {}",
        packed.blob.len(),
        hex::encode(&packed.blob)
    );
    assert_eq!(packed.diff_id, diff_id_of(LAYER_TAR));
}

/// The committed blob unpacks to the fixture tree, under the diff id of the committed tar.
#[test]
fn the_shared_layer_blob_unpacks_to_the_fixture_tree() {
    let scratch = Scratch::new();
    let root = scratch.root_fd();
    let unpacked = unpack_layer(
        LAYER_ZST,
        LayerEncoding::TarZstd,
        root.as_fd(),
        &diff_id_of(LAYER_TAR),
        &limits(),
    )
    .unwrap();
    assert_eq!(unpacked.stream_bytes, LAYER_TAR.len() as u64);
    assert_eq!(snapshot(&scratch.root()), snapshot(&fixture_tree().root()));
    scratch.assert_contained();
}
