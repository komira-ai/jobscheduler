//! Writes the job command table and its dispatcher (`cli.rs`), with the client's methods and
//! the page the same generator renders, into `OUT_DIR`, from the job service's descriptor set
//! that js-proto builds (crates/js-job-surface). `src/jobs/mod.rs` includes `cli.rs` from
//! there, so the table is rendered by every build and is not in the source tree.

use std::error::Error;
use std::path::Path;

fn main() -> Result<(), Box<dyn Error>> {
    println!("cargo:rerun-if-changed=build.rs");
    let manifest = std::env::var_os("CARGO_MANIFEST_DIR").ok_or("cargo sets CARGO_MANIFEST_DIR")?;
    let out = std::env::var_os("OUT_DIR").ok_or("cargo sets OUT_DIR")?;
    let root = Path::new(&manifest).join("../..");
    js_job_surface::write(js_proto::FILE_DESCRIPTOR_SET, Path::new(&out), &root)?;
    Ok(())
}
