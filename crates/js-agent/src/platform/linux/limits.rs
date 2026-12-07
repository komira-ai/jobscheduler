//! Two checks of the Linux build's limits flags that read no host of their own:
//! `--supervisor-memory-min` against the host's memory ([`supervisor_memory_min`]) and the
//! `--egress*` flags ([`egress_of`]). Part of [`super`], which uses them.

use super::Flags;

/// `--supervisor-memory-min` checked against the host's memory in bytes, which `memory` reads
/// (`MemTotal` of `/proc/meminfo` on a machine): the bytes to keep for the agent, 0 when the
/// flag is not given. The memory is read only for a value above 0.
///
/// # Errors
///
/// The value is above the host's memory, or the host's memory cannot be read; the text names
/// the flag.
pub(super) fn supervisor_memory_min(
    given: Option<u64>,
    memory: &dyn Fn() -> Result<u64, String>,
) -> Result<u64, String> {
    let Some(bytes) = given.filter(|bytes| *bytes > 0) else {
        return Ok(0);
    };
    let total = memory().map_err(|why| {
        format!("--supervisor-memory-min: the host's memory cannot be read: {why}")
    })?;
    match bytes <= total {
        true => Ok(bytes),
        false => Err(format!(
            "--supervisor-memory-min: {bytes} is above the host's {total} bytes of memory \
             (MemTotal of /proc/meminfo)"
        )),
    }
}

/// The `--egress*` flags, checked, for an agent whose runtime is `crun` when `crun`. Only
/// `crun` enforces a ceiling, so a ceiling above none on the engine is refused rather than
/// run with no network at all.
pub(super) fn egress_of(os: &Flags, crun: bool) -> Result<crate::egress::Config, String> {
    use crate::egress::{Config, Flags, Mode};
    let config = Config::from_flags(&Flags {
        mode: os.egress.as_deref(),
        allow: &os.egress_allow,
        target_allow: &os.egress_target_allow,
        dns: &os.egress_dns,
        forward_ports: &os.egress_forward_port,
        pool: os.egress_pool.as_deref(),
        ip: os.egress_ip.as_deref(),
        nft: os.egress_nft.as_deref(),
        nsenter: os.egress_nsenter.as_deref(),
    })
    .map_err(|why| why.to_string())?;
    if config.mode() != Mode::None && !crun {
        return Err(format!(
            "--egress {}: needs the crun runtime, the only runtime that enforces it; a job run \
             through the container engine has network none",
            config.mode()
        ));
    }
    Ok(config)
}
