//! The config document of the sample bundle, held to a golden file the Mojo program
//! (`src/js_bundle_cli`) reads in its tests too. The config holds each layer's diff id (the
//! digest of its tar stream) and never the digest of its compressed blob, so the two
//! programs, whose zstd encoders differ, write the same bytes.

mod common;

use common::{blob_path, config, layer_digest, manifest, packed, work};

/// The directory of the goldens.
const GOLDENS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/goldens");

/// Proves the config blob `pack` writes for the sample tree is the bytes of
/// `goldens/config.json`, and that it names no compressed blob: no digest of a layer or of
/// the manifest appears in it. Catches a change to the config's field order, its numbers, the
/// tar layout behind a diff id, or the tool name it records, and a config that pins a
/// compressed digest.
#[test]
fn the_config_of_the_sample_bundle_is_the_golden_and_pins_no_compressed_digest() {
    let work = work("config-golden");
    let (layout, digest) = packed(&work, "out", "a");
    let config_digest = manifest(&layout)["config"]["digest"]
        .as_str()
        .expect("config digest")
        .to_owned();
    let bytes = std::fs::read(blob_path(&layout, &config_digest)).expect("config blob");
    let text = String::from_utf8(bytes).expect("utf-8 config");
    let path = std::path::Path::new(GOLDENS).join("config.json");
    let golden = std::fs::read_to_string(&path).unwrap_or_default();
    let shown = serde_json::to_string(&text).unwrap_or_default();
    assert_eq!(text, golden, "{}: {shown}", path.display());
    assert!(!text.contains(&layer_digest(&layout, 0)));
    assert!(!text.contains(&digest));
    assert_eq!(config(&layout)["built"]["tool"], "js-bundle 0.1.0");
}
