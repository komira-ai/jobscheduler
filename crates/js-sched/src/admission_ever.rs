//! Admission of a request to a pool: whether anything could ever serve it (design 5.6,
//! step 2), decided before the request is queued.
//!
//! This is not the `admission` module of this crate. That one admits an action to a
//! worker by measured and predicted load, now, at placement; this one asks only whether
//! some path could serve the request at all, once it is free or launched, and is asked
//! once, before anything is recorded. Its answer is [`Admission::Refuse`] only when no
//! path exists, and that refusal is the plain constant `no-capable-host`. A host whose
//! advertised network ceiling is below the request's level, or lacks one of its host ports,
//! is not capable ([`crate::ceiling`]); nor, for a request that runs in a VM, is a host that
//! does not report a VM slot and its guest image ([`HostView::offers_vm_image`]). Nor is a host
//! whose report placement would not match to the request: admission renders the host's report
//! and the request's platform requirements with placement's own conversions ([`crate::map`]),
//! so every capability placement asks a host for (a job's `fuse-device`, `unix-sockets`,
//! `local-mounts` or `xcode` build among them) is asked here too, and a request no host could
//! ever be placed on is refused rather than queued.
//!
//! [`can_ever_serve`] takes everything as values: the pool's hosts ([`HostView`]) and its
//! machine providers ([`ProviderView`]), each with its catalog as the caller read it
//! ([`CatalogView`]) and the pool's limits on it ([`PoolLimits`]). It reads no clock and
//! calls no provider; the caller reads the catalogs before it asks.

use js_caps::{FLAG_SET, LAYERED_ROOTFS, VM_MOUNTS, mount_provider_key};
use js_elastic::{Offer, ProviderCaps};
use js_types::{
    Capabilities, DISK_GIB_KEY, EXEC_KEY, HostId, OS_VERSION_KEY, Requirements, Resources, Shape,
    VmImage,
};

use crate::ceiling::{ceiling_of, within_ceiling};
use crate::map;

/// One GiB, the unit of the `disk-gib` capability.
const GIB: u64 = 1 << 30;

/// The capability a host's agent counts its VM slots under: one per VM it runs at once.
const VM_SLOTS: &str = "vm.slots";

/// The capability a host's agent names the guest image its VM store holds under, as
/// `<name>@sha256:<64 hex>`.
const VM_IMAGE: &str = "vm.image";

/// Whether a request is admitted, and by which path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Admission {
    /// Something could serve it: queue it.
    Accept(Path),
    /// Nothing could ever serve it: refuse it at once with `no-capable-host`, and record
    /// nothing.
    Refuse,
}

/// The path that admitted a request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Path {
    /// A capable host of the pool: one that could hold the request once it is free.
    CapableHost,
    /// A machine provider that may offer a machine for it: an offer of its catalog fits
    /// the request and the pool's limits, or its catalog could not be read.
    MayOffer,
}

/// What the pool's host table says of a host's presence and work.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostState {
    /// Heard from, and holding no lease.
    Serving,
    /// Heard from, and holding at least one lease.
    Busy,
    /// Silent past its grace: unknown, not absent.
    Lost,
    /// Cordoned: it takes no new work until the cordon ends, which it does by intent.
    Cordoned,
}

/// A host of the pool, as the caller reads it from its host table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostView {
    /// The host.
    pub id: HostId,
    /// Its presence and work. Every state is capable: a busy, lost or cordoned host could
    /// serve the request once it is free, heard again or uncordoned. A taint is not a
    /// state here: a tainted host is capable too, as a taint ends (the agent clears it
    /// after clean re-checks, or an operator clears it), so the view carries none.
    pub state: HostState,
    /// Whether it is draining: leaving the pool, so never capable.
    pub draining: bool,
    /// What the pool books of it.
    pub total: Resources,
    /// The capabilities it reports.
    pub facts: Capabilities,
}

impl HostView {
    /// Whether the host could boot a VM of `image`: its facts report at least one VM slot
    /// (`vm.slots`, a whole number) and, under `vm.image`, a reference ([`VmImage`]) of the same
    /// digest, whatever its name ([`VmImage::same_image`]). The scheduler places a VM lease by
    /// the same two facts: a host with no slot serves no VM lease, and one whose `vm.image` is
    /// not one reference (a list, a name with no digest) is not placed on at all.
    #[must_use]
    pub fn offers_vm_image(&self, image: &VmImage) -> bool {
        let slots = self
            .facts
            .get(VM_SLOTS)
            .and_then(|slots| slots.parse::<u64>().ok());
        let held = self
            .facts
            .get(VM_IMAGE)
            .and_then(|held| VmImage::parse(held).ok());
        slots.is_some_and(|slots| slots >= 1) & held.is_some_and(|held| held.same_image(image))
    }
}

/// A machine provider's catalog, as the caller could read it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CatalogView {
    /// The catalog was read: these are its offers, unavailable ones included. An empty
    /// list is a catalog that offers nothing.
    Offers(Vec<Offer>),
    /// The catalog was never fetched, or its fetch failed. It may offer anything inside
    /// the provider's capabilities, and is never read as an empty list.
    Unread,
}

/// The pool's limits on what one machine provider may launch for it (its
/// `provider_limits` table).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PoolLimits {
    /// The instance types (offer ids) it may launch; `None`: any.
    pub allowed_instance_types: Option<Vec<String>>,
    /// The highest price per hour, in cents; `None`: any. An offer with no price is
    /// outside a price limit: the scaler drops unpriced offers when it picks one, so such
    /// an offer would never be launched under the limit.
    pub max_price_cents_per_hour: Option<u64>,
}

impl PoolLimits {
    /// Whether `offer` is inside the limits.
    fn allow(&self, offer: &Offer) -> bool {
        let typed = self
            .allowed_instance_types
            .as_ref()
            .is_none_or(|types| types.contains(&offer.id));
        let priced = self
            .max_price_cents_per_hour
            .is_none_or(|max| offer.price_cents_per_hour.is_some_and(|price| price <= max));
        typed & priced
    }
}

/// A machine provider of the pool, as the caller reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderView {
    /// Whether it is the `static` kind: hosts that register themselves. It launches
    /// nothing and has no catalog, so it never admits a request; its hosts are among the
    /// [`HostView`]s.
    pub kind_is_static: bool,
    /// Whether it may launch for the pool. No key sets this yet; a caller gives `true`.
    pub enabled: bool,
    /// How many machines it may hold for the pool. A provider with no share launches
    /// nothing for it.
    pub share: u32,
    /// What it says it could ever offer. Every offer of its catalog is inside it, so a
    /// request outside it is not served by this provider even when its catalog is
    /// [`CatalogView::Unread`].
    pub capabilities: ProviderCaps,
    /// Its catalog.
    pub catalog: CatalogView,
    /// The pool's limits on it.
    pub limits: PoolLimits,
}

impl ProviderView {
    /// Whether it may offer a machine for `req`: it launches, is enabled and has a share,
    /// `req` is inside its capabilities, it forwards host ports when `req` declares any
    /// ([`ProviderCaps::host_ports`]; a platform without it is passed over), and its
    /// catalog is unread or has an offer that fits `req` ([`Offer::fit`], which does not ask
    /// whether the offer is available now) and the limits. A provider has no network level
    /// to compare, so `req`'s level is not checked against it.
    fn may_offer(&self, req: &Requirements) -> bool {
        let launches = !self.kind_is_static & self.enabled & (self.share > 0);
        let offered = match &self.catalog {
            CatalogView::Unread => true,
            CatalogView::Offers(offers) => offers
                .iter()
                .any(|offer| offer.fit(req).is_ok() & self.limits.allow(offer)),
        };
        let ports = req.host_ports.is_empty() | self.capabilities.host_ports;
        launches & inside(&self.capabilities, req) & ports & offered
    }
}

/// Whether anything of the pool could ever serve `req`, in the design's order: a capable
/// host in `hosts` admits it ([`Path::CapableHost`]); otherwise a provider of `providers`
/// that may offer a machine for it ([`Path::MayOffer`]); otherwise it is refused.
///
/// A host is capable when it is not draining, offers `req`'s guest image when `req` runs in a VM
/// ([`HostView::offers_vm_image`]), what the pool books of it holds
/// `req`'s resources, and its facts satisfy `req`'s `os`, `arch`, `isa_level`,
/// `os_version`, `disk-gib`, `exec`, `layered-rootfs`, `vm-mounts` and each `mount-provider.<name>` (as [`Shape::satisfies`] compares
/// them), placement would match its report to every capability of `req`'s
/// [`Requirements::capabilities`] ([`placed_on`]), and the network ceiling its facts advertise ([`ceiling_of`]) covers `req`'s network
/// level and host ports ([`within_ceiling`]; a host that advertises none has the level `none`
/// and no port). Whether it is busy, lost, cordoned or tainted does not matter: each ends
/// (placement alone skips a tainted host until its taint is cleared). A provider may offer
/// only if it forwards host ports when `req` declares any; its level is not checked, and it is
/// not asked for `layered-rootfs`, `vm-mounts`, a `mount-provider.<name>` key, a guest image (a
/// machine it launches reports its own image once it says hello) or any other capability of
/// [`Requirements::capabilities`] beyond its `os`, `arch` and accelerator, as its capabilities
/// ([`ProviderCaps`]) say nothing of them. A pool with no provider
/// that launches admits only through a capable host.
pub fn can_ever_serve(
    req: &Requirements,
    hosts: &[HostView],
    providers: &[ProviderView],
) -> Admission {
    let required = required(req);
    let needs = map::needs_of(&req.capabilities, &req.resources).ok();
    let capable = hosts.iter().any(|host| {
        let shape = Shape::new(host.total.clone(), host.facts.clone());
        let ceiling = ceiling_of(&host.facts);
        let within = within_ceiling(&ceiling, req.network, &req.host_ports).is_ok();
        let booted = req
            .vm_image
            .as_ref()
            .is_none_or(|image| host.offers_vm_image(image));
        let matched = placed_on(needs.as_ref(), &shape);
        !host.draining & booted & shape.satisfies(&req.resources, &required) & within & matched
    });
    let offered = providers.iter().any(|provider| provider.may_offer(req));
    match (capable, offered) {
        (true, _) => Admission::Accept(Path::CapableHost),
        (false, true) => Admission::Accept(Path::MayOffer),
        (false, false) => Admission::Refuse,
    }
}

/// Whether placement would match a host of `shape` to `needs`, a request's platform
/// requirements as placement reads them ([`map::needs_of`]): the host's report as placement
/// renders it ([`map::host`]) meets each of them ([`js_caps::Request::matches`]), by the rule of
/// its key (a flag by equality, an `xcode` build by membership, `isa_level` at least). No
/// `needs` (capabilities that are no platform requirements, which placement places nowhere)
/// match no host, nor does a shape that renders no report (one with no `arch`).
fn placed_on(needs: Option<&js_caps::Request>, shape: &Shape) -> bool {
    let node = map::host(shape).ok();
    needs
        .zip(node)
        .is_some_and(|(needs, (_, caps))| needs.matches(&caps))
}

/// The guest image of `req` when it runs in a VM and no host of `hosts` that is not draining
/// offers it ([`HostView::offers_vm_image`]): the image to name when [`can_ever_serve`] refuses
/// `req`, as no host of the pool could boot it whatever else the request asks. `None` for a
/// request that runs in no VM, and while a host that stays offers the image.
#[must_use]
pub fn unheld_vm_image<'r>(req: &'r Requirements, hosts: &[HostView]) -> Option<&'r VmImage> {
    let image = req.vm_image.as_ref()?;
    let held = hosts
        .iter()
        .any(|host| !host.draining & host.offers_vm_image(image));
    (!held).then_some(image)
}

/// Whether `req` is inside `caps`: its operating system and architecture, when it names
/// them, are in the sets, and so is the canonical family of the model it needs (its
/// `accelerator.model`, else its booked GPU class, resolved through the alias table), as
/// the provider's accelerators are canonical. A booked class that is not a model name is
/// in no provider's set; a need that names no model is inside.
fn inside(caps: &ProviderCaps, req: &Requirements) -> bool {
    let os = req.os.as_ref().is_none_or(|os| caps.os.contains(os));
    let arch = req
        .arch
        .as_ref()
        .is_none_or(|arch| caps.arch.contains(arch));
    let model = req
        .accelerator
        .as_ref()
        .and_then(|need| need.model.as_ref());
    let class = match model {
        Some(model) => caps.accelerators.contains(&model.canonical().model),
        None => req.resources.gpu_class().is_none(),
    };
    os & arch & class
}

/// The capabilities a host must report for `req`, as a lease request names them: `os`,
/// `arch`, `disk-gib` (rounded up to a whole GiB), `isa_level`, `os_version` and `exec`, each only when
/// `req` names it, `layered-rootfs=true` when `req` names layers, mounts or host ports
/// ([`Requirements::layered_rootfs`]), `vm-mounts=true` in its place for the mounts of a VM job
/// ([`Requirements::vm_mounts`]), and `mount-provider.<name>=true` for each provider
/// `req` names ([`Requirements::mount_providers`]).
fn required(req: &Requirements) -> Capabilities {
    let named = [
        ("os", req.os.clone()),
        ("arch", req.arch.clone()),
        (
            DISK_GIB_KEY,
            req.disk_bytes.map(|bytes| bytes.div_ceil(GIB).to_string()),
        ),
        ("isa_level", req.isa_level.map(|level| level.to_string())),
        (
            OS_VERSION_KEY,
            req.os_version.map(|version| version.to_string()),
        ),
        (EXEC_KEY, req.exec.map(|mode| mode.name().to_owned())),
        (
            LAYERED_ROOTFS,
            req.layered_rootfs.then(|| FLAG_SET.to_owned()),
        ),
        (VM_MOUNTS, req.vm_mounts.then(|| FLAG_SET.to_owned())),
    ];
    named
        .into_iter()
        .filter_map(|(key, value)| value.map(|value| (key.to_owned(), value)))
        .chain(
            req.mount_providers
                .iter()
                .map(|name| (mount_provider_key(name), FLAG_SET.to_owned())),
        )
        .collect()
}

#[cfg(test)]
#[path = "admission_ever_tests.rs"]
mod tests;
