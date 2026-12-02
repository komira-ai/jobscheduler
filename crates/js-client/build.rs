//! With the `jobs` feature, writes the job client's methods (`client.rs`), with the command
//! table and the page the same generator renders, into `OUT_DIR`, from the job service's
//! descriptor set that js-proto builds (crates/js-job-surface). `src/jobs/mod.rs` includes
//! `client.rs` from there, so the methods are rendered by every build and are not in the
//! source tree. Without the feature it writes nothing.

use std::error::Error;

fn main() -> Result<(), Box<dyn Error>> {
    println!("cargo:rerun-if-changed=build.rs");
    #[cfg(feature = "jobs")]
    {
        use std::path::Path;
        let manifest =
            std::env::var_os("CARGO_MANIFEST_DIR").ok_or("cargo sets CARGO_MANIFEST_DIR")?;
        let out = std::env::var_os("OUT_DIR").ok_or("cargo sets OUT_DIR")?;
        let root = Path::new(&manifest).join("../..");
        js_job_surface::write(js_proto::FILE_DESCRIPTOR_SET, Path::new(&out), &root)?;
    }
    Ok(())
}
