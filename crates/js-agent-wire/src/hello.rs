//! Opening a session: [`Hello`], its answer [`HelloReply`] (a [`Welcome`] or a [`Refused`]),
//! and the parts they share with the heartbeat ([`Phase`]).

use std::collections::BTreeMap;
use std::fmt;

use js_elastic::SignedIdentity;
use js_types::{
    ACCEL_KEYS, Accelerator, COMPRESSOR_KEY, HostId, Model, ProviderId, Resources, SWAP_BYTES_KEY,
    Shape, TypeError, ZSWAP_KEY, accelerator_of,
};
use serde::{Deserialize, Serialize};

use crate::check::{self, At};
use crate::error::{Rule, ValidationError};
use crate::heartbeat::HeldRun;
use crate::limits;
use crate::network::{EGRESS_CAPABILITY, EGRESS_PORTS_CAPABILITY, NetworkCeiling};
use crate::protocol::{self, ProtocolRange};
use crate::refusal;

/// What a host announces about itself (design 5.3). A host takes new work only in
/// [`Phase::Serving`].
///
/// An unknown phase text decodes as [`Phase::Quarantined`] (fail closed): skipping a
/// phase that is not understood could place work on a node that is not serving. This is
/// the one place a value is mapped rather than skipped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(from = "String", into = "String")]
pub enum Phase {
    /// Normal: takes new work.
    Serving,
    /// Switching sessions for a whole-machine lease.
    Preparing,
    /// Switching sessions back after a whole-machine lease.
    Restoring,
    /// Under memory pressure.
    MemoryPressure,
    /// Announced by the agent on SIGTERM: running work finishes, nothing new starts.
    Draining,
    /// Held out of service. Also what a phase this version does not know reads as.
    Quarantined,
    /// A host job ran or a post-job check found something (design 5.12).
    Tainted,
}

impl From<String> for Phase {
    fn from(text: String) -> Self {
        match text.as_str() {
            "serving" => Self::Serving,
            "preparing" => Self::Preparing,
            "restoring" => Self::Restoring,
            "memory-pressure" => Self::MemoryPressure,
            "draining" => Self::Draining,
            "tainted" => Self::Tainted,
            _ => Self::Quarantined,
        }
    }
}

impl From<Phase> for String {
    fn from(phase: Phase) -> Self {
        let text = match phase {
            Phase::Serving => "serving",
            Phase::Preparing => "preparing",
            Phase::Restoring => "restoring",
            Phase::MemoryPressure => "memory-pressure",
            Phase::Draining => "draining",
            Phase::Quarantined => "quarantined",
            Phase::Tainted => "tainted",
        };
        text.to_string()
    }
}

/// The capacity vector of a host on the wire: what [`js_types::Resources`] holds, as
/// plain fields, and the lease-count cap.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireShape {
    /// Thousandths of a CPU core; at most [`limits::MAX_CPU_MILLIS`].
    pub cpu_millis: u64,
    /// Bytes of memory; at most [`limits::MAX_MEMORY_BYTES`].
    pub memory_bytes: u64,
    /// Whole GPU devices; at most [`limits::MAX_GPUS`].
    pub gpus: u64,
    /// Bytes of scratch disk; at most [`limits::MAX_DISK_BYTES`]. Absent reads as zero, so
    /// a hello from a host that predates the field is a host with no disk to book, and a
    /// shape with no disk is written without the field.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub disk_bytes: u64,
    /// The class of the GPUs; required exactly when `gpus` is above zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpu_class: Option<String>,
    /// The most leases the host takes at once, when the host caps them; from 1 to
    /// [`limits::MAX_LEASE_CAP`]. Absent means the host states no cap.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_leases: Option<u64>,
    /// The accelerator the host reports, resolved by the agent: present exactly when the
    /// host states a `gpu_class`. A hello from a host that predates the field has none, and
    /// [`Hello::accelerator`] derives the same facts from `gpu_class`, `gpus` and the
    /// devices.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accelerator: Option<WireAccelerator>,
}

/// The accelerator of a host on the wire: the canonical family, the spelling the host read
/// it as and the least memory any device reported. The server derives the same vendor,
/// family, spelling and count from the shape, and the least memory from the listed
/// devices, and refuses a hello that says otherwise.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireAccelerator {
    /// Who makes it, such as `nvidia`.
    pub vendor: String,
    /// The canonical family, such as `nvidia-a100`.
    pub model: String,
    /// The full spelling the host read (`nvidia-a100-sxm4-80gb`), when it is not the
    /// family name itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variant_spelling: Option<String>,
    /// How many devices; equals `shape.gpus`.
    pub count: u32,
    /// The least memory of any device, in bytes, when the host measured it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub memory_per_device_bytes: Option<u64>,
}

impl WireAccelerator {
    fn check(&self, at: At) -> Result<(), ValidationError> {
        check::ident(at.field("shape.accelerator.vendor"), &self.vendor)?;
        check::ident(at.field("shape.accelerator.model"), &self.model)?;
        if let Some(spelling) = &self.variant_spelling {
            check::ident(at.field("shape.accelerator.variant_spelling"), spelling)?;
        }
        let count = at.field("shape.accelerator.count");
        check::range(count, u64::from(self.count), 0, limits::MAX_GPUS)?;
        if let Some(bytes) = self.memory_per_device_bytes {
            let memory = at.field("shape.accelerator.memory_per_device_bytes");
            check::range(memory, bytes, 0, limits::MAX_MEMORY_BYTES)?;
        }
        Ok(())
    }

    /// Whether this agrees with `derived`, what the server derives from the hello's own
    /// `gpu_class` (`class`) and `gpus`. The count must equal `gpus`; a variant spelling must
    /// be the class, and without one the model must be the class itself (the agent read the
    /// class as a family, or as a name its table does not know). With a variant spelling the
    /// model must be this server's family for the class when this server's alias table
    /// knows it, and the vendor must be the table's whenever it does. The stated memory
    /// must be the `least` memory of the listed devices, and absent when none is listed.
    /// A class this server's table does not know is not held to it: an agent of a newer
    /// release may know it, so a hello is never refused for the table either side was
    /// built with.
    fn agrees_with(&self, derived: &Accelerator, class: &Model, least: Option<u64>) -> bool {
        let known = class.canonical().known;
        let model_agrees = match &self.variant_spelling {
            None => self.model == class.as_str(),
            Some(spelling) => {
                spelling == class.as_str() && (!known || self.model == derived.model.as_str())
            }
        };
        [
            model_agrees,
            !known || self.vendor == derived.vendor.as_str(),
            self.count == derived.count,
            self.memory_per_device_bytes == least,
        ]
        .into_iter()
        .all(|same| same)
    }
}

fn is_zero(value: &u64) -> bool {
    *value == 0
}

impl WireShape {
    /// The wire form of a resource vector, with no lease-count cap.
    pub fn from_resources(resources: &Resources) -> Self {
        Self {
            cpu_millis: resources.cpu_millis(),
            memory_bytes: resources.memory_bytes(),
            gpus: resources.gpus(),
            disk_bytes: resources.disk_bytes(),
            gpu_class: resources.gpu_class().map(str::to_string),
            max_leases: None,
            accelerator: None,
        }
    }

    /// The accelerator the shape and its devices state: the `gpu_class` read as a model,
    /// `gpus` devices of it, and the least memory of `devices` as the measured memory
    /// (the variant's nominal memory when the alias table knows the class). `None` when
    /// there is no class, or the class is not a model name.
    pub fn derived_accelerator(&self, devices: &[GpuDevice]) -> Option<Accelerator> {
        let model = Model::parse(self.gpu_class.as_deref()?).ok()?;
        let count = u32::try_from(self.gpus).unwrap_or(u32::MAX);
        let measured = devices.iter().map(|device| device.memory_bytes).min();
        Some(accelerator_of(&model, count, measured))
    }

    /// The resource vector, refusing a GPU class that does not match the GPU count.
    pub fn to_resources(&self) -> Result<Resources, TypeError> {
        Resources::new(
            self.cpu_millis,
            self.memory_bytes,
            self.gpus,
            self.gpu_class.clone(),
        )
        .map(|resources| resources.with_disk_bytes(self.disk_bytes))
    }

    /// The [`WireAccelerator`] an agent sends for this shape and its devices: the facts
    /// of [`WireShape::derived_accelerator`] in wire form, with the least memory any of
    /// `devices` reported as the measured memory (`None` when none is listed). `None`
    /// when there is no accelerator to derive.
    pub fn wire_accelerator(&self, devices: &[GpuDevice]) -> Option<WireAccelerator> {
        let derived = self.derived_accelerator(devices)?;
        Some(WireAccelerator {
            vendor: derived.vendor.to_string(),
            model: derived.model.to_string(),
            variant_spelling: derived.variant.as_ref().map(Model::to_string),
            count: derived.count,
            memory_per_device_bytes: devices.iter().map(|device| device.memory_bytes).min(),
        })
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        let cpu = at.field("shape.cpu_millis");
        check::range(cpu, self.cpu_millis, 0, limits::MAX_CPU_MILLIS)?;
        let memory = at.field("shape.memory_bytes");
        check::range(memory, self.memory_bytes, 0, limits::MAX_MEMORY_BYTES)?;
        let disk = at.field("shape.disk_bytes");
        check::range(disk, self.disk_bytes, 0, limits::MAX_DISK_BYTES)?;
        let gpus = at.field("shape.gpus");
        check::range(gpus, self.gpus, 0, limits::MAX_GPUS)?;
        let class = at.field("shape.gpu_class");
        check::opt_ident(class, self.gpu_class.as_ref())?;
        if (self.gpus > 0) != self.gpu_class.is_some() {
            return Err(class.fail(Rule::Inconsistent));
        }
        if let Some(cap) = self.max_leases {
            check::range(at.field("shape.max_leases"), cap, 1, limits::MAX_LEASE_CAP)?;
        }
        if let Some(accelerator) = &self.accelerator {
            accelerator.check(at)?;
        }
        Ok(())
    }
}

/// One GPU device a host reports.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GpuDevice {
    /// The device index a job is told to use.
    pub index: u32,
    /// The device's UUID.
    pub uuid: String,
    /// The device's model name.
    pub model: String,
    /// The device's memory in bytes.
    pub memory_bytes: u64,
}

impl GpuDevice {
    fn check(&self, at: At) -> Result<(), ValidationError> {
        let index = at.field("gpu_devices.index");
        check::range(index, u64::from(self.index), 0, limits::MAX_GPUS - 1)?;
        let uuid = at.field("gpu_devices.uuid");
        check::text(uuid, &self.uuid, limits::MAX_GPU_TEXT_LEN)?;
        let model = at.field("gpu_devices.model");
        check::text(model, &self.model, limits::MAX_GPU_TEXT_LEN)?;
        let memory = at.field("gpu_devices.memory_bytes");
        check::range(memory, self.memory_bytes, 0, limits::MAX_MEMORY_BYTES)
    }
}

/// Where a launched instance says it runs: the provider's id and the instance id the
/// provider gave it. The server matches the two against the instance it launched. The
/// cloud's proof of the machine, when the agent reads one, is [`Hello::identity`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstanceIdentity {
    /// The provider's id, as in `js-types` provider ids.
    pub provider: String,
    /// The provider's id for the instance, such as an instance id.
    pub instance_id: String,
}

/// The first message of a session, agent to server (design 5.2). Proof of admission (the
/// host certificate) is not a field: it is what the transport's TLS handshake verified.
/// The cloud's signed identity of the machine, which is public data, is
/// [`Hello::identity`].
///
/// The field name `accepts_host_credential` is retired: an older agent still sends it and
/// a receiver ignores it, and the name must not be reused for another meaning.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hello {
    /// The majors the agent speaks (see [`crate::protocol`]). Absent means major 1.
    #[serde(default = "protocol::first_major_range")]
    pub protocol: ProtocolRange,
    /// The host's id.
    pub host_id: String,
    /// The pool the host asks to join.
    pub pool: String,
    /// The agent's version text.
    pub agent_version: String,
    /// The provider identity of a launched instance; absent for a machine that has none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instance: Option<InstanceIdentity>,
    /// What the host offers.
    pub shape: WireShape,
    /// Typed facts the host reports, such as `os`.
    #[serde(default)]
    pub capabilities: BTreeMap<String, String>,
    /// The GPU devices behind `shape.gpus`; when listed, as many as `shape.gpus`.
    #[serde(default)]
    pub gpu_devices: Vec<GpuDevice>,
    /// Labels the operator set on the host; none may use the reserved prefix.
    #[serde(default)]
    pub labels: BTreeMap<String, String>,
    /// The host's phase.
    pub phase: Phase,
    /// The runs the agent already holds. It stays on the wire because every previous
    /// release sends and reads it; an agent of this release always sends it empty.
    #[serde(default)]
    pub held: Vec<HeldRun>,
    /// The cloud's signed identity of the machine, as its metadata service served it to
    /// the agent: on EC2 the instance identity document and its signature, on Compute
    /// Engine the identity token as the `document` and an empty `signature`. Absent when
    /// the agent reads none (the default, and every agent that predates the field). On the
    /// wire it is `{"document": .., "signature": ..}`, both strings.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        with = "signed_identity"
    )]
    pub identity: Option<SignedIdentity>,
    /// The agent process that sends the hello: an id the agent draws when it starts, unless it
    /// takes over the one the process before it on the host left as it stopped, within that
    /// session's grace (a left id it cannot use is not taken, and it draws); it sends the id in
    /// every hello of that process. An id of [`limits::MAX_ID_LEN`] bytes of `[A-Za-z0-9._-]`,
    /// leading alphanumeric. A server that holds the host live in a session whose hello named the
    /// same process takes the hello at once instead of refusing it `host-live`: the process says
    /// hello again only because it lost its session, or because the process that held it stopped
    /// and left it the id, so no other process holds the host. Absent from an agent that predates
    /// the field, and a server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_process: Option<String>,
    /// The host's swap size, in bytes, as the agent last read it (when it started, or before a
    /// heartbeat since: [`crate::Heartbeat::swap_bytes`]): `SwapTotal` of
    /// `/proc/meminfo`, 0 for a host with no swap. At most [`limits::MAX_MEMORY_BYTES`]. Swap
    /// is never room: nothing books it. Absent from an agent that predates the field, from one
    /// that could not read the figure, and from a Mac's agent, which does not read it; a server
    /// from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swap_bytes: Option<u64>,
    /// Whether zswap is on, as the agent last read it (when it started, or before a heartbeat
    /// since: [`crate::Heartbeat::zswap`]): zswap's `enabled` parameter
    /// (`/sys/module/zswap/parameters/enabled`) reads `Y` (true) or `N` (false). Absent from an
    /// agent that predates the field, from one that could not read it, and from a Mac's agent; a
    /// server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zswap: Option<bool>,
    /// Whether macOS's memory compressor and its swap are active, as the agent read them when it
    /// started: `vm.compressor.config.compressor_active` and `vm.compressor.config.swap_active`
    /// both read 1 (true); both read and either is 0 (false). Absent from a Linux agent, from an
    /// agent that predates the field, and from one that could not read them; a server from before
    /// the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compressor: Option<bool>,
    /// When the agent program that sends the hello started, in whole seconds since the Unix
    /// epoch: the wall clock as the program read it once at its start. A handover in place runs
    /// the new program in the same process, and that program reads its own start, so the time
    /// follows the program and its `agent_version`, not the process id. Not checked: the server
    /// keeps and shows it as given. Absent from an agent that predates the field and from one
    /// whose clock reads before the epoch; a server from before the field ignores it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_start_secs: Option<u64>,
}

/// The wire form of [`Hello::identity`]: the object `{"document", "signature"}`. The type is
/// `js-elastic`'s, which has no serde form of its own; the names are fixed here, with the
/// wire, so a rename there cannot move them.
mod signed_identity {
    use js_elastic::SignedIdentity;
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    #[derive(Serialize)]
    struct Sent<'a> {
        document: &'a str,
        signature: &'a str,
    }

    #[derive(Deserialize)]
    struct Read {
        document: String,
        signature: String,
    }

    pub(super) fn serialize<S: Serializer>(
        value: &Option<SignedIdentity>,
        out: S,
    ) -> Result<S::Ok, S::Error> {
        value
            .as_ref()
            .map(|identity| Sent {
                document: &identity.document,
                signature: &identity.signature,
            })
            .serialize(out)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(
        input: D,
    ) -> Result<Option<SignedIdentity>, D::Error> {
        let read = Option::<Read>::deserialize(input)?;
        Ok(read.map(|read| SignedIdentity {
            document: read.document,
            signature: read.signature,
        }))
    }
}

/// Whether `key` is a capability [`Hello::to_shape`] derives from a field of the hello.
fn swap_fact(key: &str) -> bool {
    key == SWAP_BYTES_KEY || key == ZSWAP_KEY || key == COMPRESSOR_KEY
}

impl Hello {
    /// The shape the host offers: its resource vector and its capabilities. The
    /// `accelerator.*` capabilities the host sent are dropped and replaced by the facts of
    /// [`Hello::accelerator`], so a host cannot report an accelerator its class, count and
    /// devices do not state. The `swap-bytes`, `zswap` and `compressor` capabilities the host
    /// sent are dropped the same way and replaced by [`Hello::swap_bytes`] (its value in bytes,
    /// when sent), [`Hello::zswap`] (`true`, only when sent as true) and [`Hello::compressor`]
    /// (`true` or `false`, whichever was sent: a Mac that reported its compressor off is told
    /// from one that reported nothing), so a host cannot claim swap facts its fields do not
    /// state.
    pub fn to_shape(&self) -> Result<Shape, TypeError> {
        let resources = self.shape.to_resources()?;
        let mut capabilities = self.capabilities.clone();
        capabilities
            .retain(|key, _| !ACCEL_KEYS.contains(&key.as_str()) && !swap_fact(key.as_str()));
        let facts = self
            .accelerator()
            .map_or_else(Vec::new, |found| found.to_capabilities());
        capabilities.extend(
            facts
                .into_iter()
                .map(|(key, value)| (key.to_owned(), value)),
        );
        if let Some(swap) = self.swap_bytes {
            capabilities.insert(SWAP_BYTES_KEY.to_owned(), swap.to_string());
        }
        if self.zswap == Some(true) {
            capabilities.insert(ZSWAP_KEY.to_owned(), "true".to_owned());
        }
        if let Some(active) = self.compressor {
            capabilities.insert(COMPRESSOR_KEY.to_owned(), active.to_string());
        }
        Ok(Shape::new(resources, capabilities))
    }

    /// The accelerator of the host: what `shape.gpu_class`, `shape.gpus` and the least
    /// device memory of `gpu_devices` state, through the alias table. A hello from an
    /// agent that predates `shape.accelerator` has the same answer as one that sends it.
    /// `None` when the host has no GPU class.
    pub fn accelerator(&self) -> Option<Accelerator> {
        self.shape.derived_accelerator(&self.gpu_devices)
    }

    fn check_accelerator(&self, at: At) -> Result<(), ValidationError> {
        let Some(stated) = &self.shape.accelerator else {
            return Ok(());
        };
        let class = self.shape.gpu_class.as_deref().map(Model::parse);
        let least = self
            .gpu_devices
            .iter()
            .map(|device| device.memory_bytes)
            .min();
        match (self.accelerator(), class) {
            (Some(derived), Some(Ok(class))) if stated.agrees_with(&derived, &class, least) => {
                Ok(())
            }
            _ => Err(at.field("shape.accelerator").fail(Rule::Inconsistent)),
        }
    }

    /// The protocol major to answer with: the newest both sides speak. A range that is
    /// empty, or shares no major with this crate's, is refused; the second reports
    /// [`refusal::UNSUPPORTED_PROTOCOL`] so the agent can tell it from a malformed hello.
    pub fn negotiate(&self) -> Result<u32, ValidationError> {
        self.protocol.check("protocol", refusal::INVALID_HELLO)?;
        self.protocol
            .negotiate(&ProtocolRange::THIS)
            .ok_or_else(|| {
                ValidationError::new(
                    "protocol",
                    Rule::UnsupportedProtocol,
                    refusal::UNSUPPORTED_PROTOCOL,
                )
            })
    }

    /// Checks the hello against every bound of [`crate::limits`]: the protocol range, the
    /// ids, the shape, GPU facts, labels and capabilities (the network ceiling among them, as
    /// [`NetworkCeiling::from_capabilities`] reads it), the held runs (no run id twice), the
    /// swap size and the size of the signed identity (its signature is the provider's to check). The
    /// server calls it on every hello before it looks at the pool or the
    /// credential; `validate` reads no state.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.negotiate()?;
        let at = At::new("hello", refusal::INVALID_HELLO);
        check_host_id(at.field("host_id"), &self.host_id)?;
        check::ident(at.field("pool"), &self.pool)?;
        check::text(
            at.field("agent_version"),
            &self.agent_version,
            limits::MAX_VERSION_LEN,
        )?;
        if let Some(instance) = &self.instance {
            instance.check(at)?;
        }
        self.shape.check(at)?;
        self.check_capabilities(at.field("capabilities"))?;
        NetworkCeiling::from_capabilities(&self.capabilities)?;
        self.check_gpu_devices(at.field("gpu_devices"))?;
        self.check_accelerator(at)?;
        check::labels(at.field("labels"), &self.labels)?;
        crate::heartbeat::check_held(at.field("held"), &self.held)?;
        if let Some(process) = &self.agent_process {
            check::ident(at.field("agent_process"), process)?;
        }
        if let Some(swap) = self.swap_bytes {
            check::range(at.field("swap_bytes"), swap, 0, limits::MAX_MEMORY_BYTES)?;
        }
        match &self.identity {
            Some(identity) => check_identity(at, identity),
            None => Ok(()),
        }
    }

    fn check_capabilities(&self, at: At) -> Result<(), ValidationError> {
        check::count(at, self.capabilities.len(), limits::MAX_CAPABILITIES)?;
        for (key, value) in &self.capabilities {
            check::token(at, key, limits::MAX_CAPABILITY_KEY_LEN, check::ident_byte)?;
            // The network ceiling's values are named by their key, as the parser names them.
            let named = match key.as_str() {
                EGRESS_CAPABILITY => at.field("capabilities.egress"),
                EGRESS_PORTS_CAPABILITY => at.field("capabilities.egress-ports"),
                _ => at,
            };
            check::text(named, value, limits::capability_value_max(key))?;
        }
        Ok(())
    }

    fn check_gpu_devices(&self, at: At) -> Result<(), ValidationError> {
        check::count(at, self.gpu_devices.len(), limits::MAX_GPUS as usize)?;
        let listed = !self.gpu_devices.is_empty();
        let unequal = self.gpu_devices.len() as u64 != self.shape.gpus;
        if [listed, unequal].into_iter().all(|both| both) {
            return Err(at.fail(Rule::Inconsistent));
        }
        check::distinct(at, self.gpu_devices.iter().map(|device| device.index))?;
        for device in &self.gpu_devices {
            device.check(at)?;
        }
        Ok(())
    }
}

impl InstanceIdentity {
    /// Checks the identity by the rules a hello applies to its `instance`: the provider
    /// is a provider id and the instance id is an id of the id alphabet. A server that
    /// names an instance (to check a hello's claim against it) uses this, so that it never binds
    /// to an identity no hello could carry.
    ///
    /// # Errors
    ///
    /// The field and the rule that failed.
    pub fn validate(&self) -> Result<(), ValidationError> {
        self.check(At::new("hello", refusal::INVALID_HELLO))
    }

    fn check(&self, at: At) -> Result<(), ValidationError> {
        let provider = at.field("instance.provider");
        check::ident(provider, &self.provider)?;
        ProviderId::new(&self.provider).map_err(|_| provider.fail(Rule::BadChars))?;
        check::ident(at.field("instance.instance_id"), &self.instance_id)
    }
}

/// A signed identity: a document of 1 to [`limits::MAX_IDENTITY_DOCUMENT_LEN`] bytes and a
/// signature of at most [`limits::MAX_IDENTITY_SIGNATURE_LEN`] (empty for a token that
/// carries its own). Their bytes are the cloud's, as served (an EC2 document is JSON over
/// several lines), so only their size is checked here; the provider checks the signature.
fn check_identity(at: At, identity: &SignedIdentity) -> Result<(), ValidationError> {
    let document = at.field("identity.document");
    if identity.document.is_empty() {
        return Err(document.fail(Rule::Empty));
    }
    let signature = at.field("identity.signature");
    let sizes = [
        (
            document,
            identity.document.len(),
            limits::MAX_IDENTITY_DOCUMENT_LEN,
        ),
        (
            signature,
            identity.signature.len(),
            limits::MAX_IDENTITY_SIGNATURE_LEN,
        ),
    ];
    match sizes.into_iter().find(|(_, len, max)| len > max) {
        Some((field, _, _)) => Err(field.fail(Rule::TooLong)),
        None => Ok(()),
    }
}

/// A host id: the id alphabet and cap of [`check::ident`], and the stricter rules of
/// `js-types` host ids (lower case, at most 63 bytes).
pub(crate) fn check_host_id(at: At, value: &str) -> Result<(), ValidationError> {
    check::ident(at, value)?;
    HostId::new(value).map_err(|_| at.fail(Rule::BadChars))?;
    Ok(())
}

/// The server's answer to an accepted [`Hello`].
///
/// The field name `host_credential` is retired: an older server may still send it and a
/// receiver ignores it, and the name must not be reused for another meaning.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Welcome {
    /// The protocol major both sides speak from here on. Absent means major 1.
    #[serde(default = "protocol::first_major")]
    pub protocol: u32,
    /// The session. Every heartbeat names it; a heartbeat for another epoch is stale.
    pub epoch: u64,
    /// How often the agent heartbeats, in milliseconds: at least
    /// [`limits::MIN_HEARTBEAT_INTERVAL_MS`], at most [`limits::MAX_HEARTBEAT_INTERVAL_MS`].
    pub heartbeat_interval_ms: u64,
    /// How long the server waits in silence before it treats the host as lost, in
    /// milliseconds. It exceeds two heartbeat intervals ([`crate::grace_covers_heartbeats`])
    /// and is at most [`limits::MAX_GRACE_MS`].
    pub grace_ms: u64,
    /// The pool the host was admitted to.
    pub pool: String,
    /// The session secret: an opaque token of at most [`limits::MAX_SESSION_LEN`] bytes
    /// of `[A-Za-z0-9._-]`. The server issues a fresh one at every admitted hello, and
    /// every heartbeat of the session must carry it ([`crate::Heartbeat::session`]);
    /// a later hello replaces it, with the new epoch, so the old one stops working. It
    /// is a secret the agent keeps in memory and never logs. A welcome without one (a
    /// server of the first version) decodes as an empty text, which [`Welcome::validate`]
    /// refuses: such an agent cannot keep a session with a server that checks it.
    #[serde(default)]
    pub session: String,
    /// Whether this server hands the host's starts and stops out by the dispatch poll
    /// ([`crate::dispatch`]) and leaves them out of its heartbeats' replies: said only to an
    /// agent whose hello reported [`crate::DISPATCH_CAPABILITY`], by a server that serves the
    /// poll. The agent polls for the session this welcome begins only when it is `true`.
    /// Absent (a server from before the poll) means `false`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub dispatch_poll: bool,
    /// The silence limit of this session, in milliseconds: the server ends every job of the
    /// host as lost once it has applied no hello or heartbeat of the host for this long, and
    /// for no shorter silence. Said only to an agent whose hello reported
    /// [`crate::SILENCE_BOUND_CAPABILITY`], by a server that ends a silent host's jobs; such
    /// an agent stops every job it holds before the limit runs out (by its own count, from
    /// the last welcome or heartbeat the server answered `200`), so no job of the host still
    /// runs once the server has ended it. At least [`limits::MIN_SILENCE_LIMIT_MS`], at most
    /// [`limits::MAX_SILENCE_LIMIT_MS`]. Absent (a server from before the limit, or one that
    /// ends no job of this host for its silence) means the server ends none, and the agent
    /// stops no running job for a silence.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub silence_limit_ms: Option<u64>,
}

/// Every field but `session`, which prints as `".."`: the secret never reaches a log or a
/// panic message, also through a type that holds a welcome ([`HelloReply`]).
impl fmt::Debug for Welcome {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Welcome")
            .field("protocol", &self.protocol)
            .field("epoch", &self.epoch)
            .field("heartbeat_interval_ms", &self.heartbeat_interval_ms)
            .field("grace_ms", &self.grace_ms)
            .field("pool", &self.pool)
            .field("session", &"..")
            .field("dispatch_poll", &self.dispatch_poll)
            .field("silence_limit_ms", &self.silence_limit_ms)
            .finish()
    }
}

impl Welcome {
    /// Checks the welcome the way the agent must before it acts on it: a server (or
    /// whoever answers in its place) is not trusted to send a zero interval that would
    /// make the agent spin, a grace shorter than the interval, a silence limit out of its
    /// range, or a protocol the agent does not speak.
    pub fn validate(&self) -> Result<(), ValidationError> {
        let at = At::new("welcome", refusal::INVALID_WELCOME);
        let speaks = ProtocolRange::THIS;
        let protocol = at.field("protocol");
        check::range(
            protocol,
            u64::from(self.protocol),
            u64::from(speaks.min),
            u64::from(speaks.max),
        )?;
        let interval = at.field("heartbeat_interval_ms");
        check::range(
            interval,
            self.heartbeat_interval_ms,
            limits::MIN_HEARTBEAT_INTERVAL_MS,
            limits::MAX_HEARTBEAT_INTERVAL_MS,
        )?;
        let grace = at.field("grace_ms");
        check::range(grace, self.grace_ms, 1, limits::MAX_GRACE_MS)?;
        if !crate::grace_covers_heartbeats(self.heartbeat_interval_ms, self.grace_ms) {
            return Err(grace.fail(Rule::Inconsistent));
        }
        check::ident(at.field("pool"), &self.pool)?;
        if let Some(limit) = self.silence_limit_ms {
            check::range(
                at.field("silence_limit_ms"),
                limit,
                limits::MIN_SILENCE_LIMIT_MS,
                limits::MAX_SILENCE_LIMIT_MS,
            )?;
        }
        check::session(at.field("session"), &self.session)
    }
}

/// A refusal of a hello: the constant code of [`crate::refusal`] and no host is created.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Refused {
    /// Why the hello was refused. A code this version does not know is still a refusal.
    pub code: String,
    /// For [`refusal::UNSUPPORTED_PROTOCOL`]: the majors the server speaks.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub supported: Option<ProtocolRange>,
    /// For [`refusal::HOST_CONTRACT`] and [`refusal::EXECUTION_MISMATCH`]: the capability
    /// at fault (`runtime`, `gpu-toolkit` or `exec`). A peer that predates the field
    /// ignores it and reads the code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub field: Option<String>,
    /// For [`refusal::SHAPE_NOT_ACCEPTED`]: which condition failed (one of
    /// [`refusal::SHAPE_BELOW_FLOOR`], [`refusal::SHAPE_QUOTA_DEFAULT`],
    /// [`refusal::SHAPE_QUOTA_WITHOUT_DISK`]). A peer that predates the field ignores it
    /// and reads the code.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

impl Refused {
    /// Checks the refusal: a short code and a sane range.
    pub fn validate(&self) -> Result<(), ValidationError> {
        let at = At::new("refused", refusal::INVALID_WELCOME);
        check::token(
            at.field("code"),
            &self.code,
            limits::MAX_CODE_LEN,
            check::ident_byte,
        )?;
        if let Some(field) = &self.field {
            let max = limits::MAX_CAPABILITY_KEY_LEN;
            check::token(at.field("field"), field, max, check::ident_byte)?;
        }
        if let Some(reason) = &self.reason {
            let max = limits::MAX_CODE_LEN;
            check::token(at.field("reason"), reason, max, check::ident_byte)?;
        }
        match &self.supported {
            Some(range) => range.check("supported", refusal::INVALID_WELCOME),
            None => Ok(()),
        }
    }
}

/// What a hello is answered with, as one value: a welcome, or a refusal. This is the
/// transport-neutral form. Over HTTP the lease server sends the welcome bare (status 200,
/// the fields of [`Welcome`]) and a refusal as the error body every route of the API
/// uses: a 4xx or 5xx status and `{"error": "<code>"}`, with `"supported"` (a
/// [`ProtocolRange`]) beside it for [`refusal::UNSUPPORTED_PROTOCOL`] and `"field"` (the
/// capability at fault) for [`refusal::HOST_CONTRACT`] and [`refusal::EXECUTION_MISMATCH`]. [`Refused::code`]
/// is that `error`. The agent reads that HTTP shape, not this tagged one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HelloReply {
    /// The host is admitted.
    Welcome(Welcome),
    /// The host is not admitted.
    Refused(Refused),
}

impl HelloReply {
    /// Checks whichever answer this is.
    pub fn validate(&self) -> Result<(), ValidationError> {
        match self {
            Self::Welcome(welcome) => welcome.validate(),
            Self::Refused(refused) => refused.validate(),
        }
    }
}
