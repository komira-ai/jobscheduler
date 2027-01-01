# =============================================================================
# platform.mojo: what the providers of a platform could ever run, in the platform's
# terms.
#
# The port of `caps_of` of crates/js-lease-server/src/platform.rs and of the
# capabilities the default platform answers (the union over its providers). The
# platform's admission decision (`can_ever_serve`) is not here: it reads the
# registry's hosts and the catalogs through the admission step.
# =============================================================================

from js_elastic import ProviderCaps
from js_platform import MemberSet, PlatformCaps
from js_types import Arch, Os


def caps_of(caps: ProviderCaps) -> PlatformCaps:
    """A provider's capabilities in the platform's terms: an operating system or
    architecture that is not one of the vocabulary's is left out, the
    accelerators are carried as their text, and the whole-host flag is the
    provider's."""
    var os = MemberSet[Os]()
    for name in caps.os():
        try:
            _ = os.insert(Os.parse(name))
        except:
            pass
    var arch = MemberSet[Arch]()
    for name in caps.arch():
        try:
            _ = arch.insert(Arch.parse(name))
        except:
            pass
    var accelerators = MemberSet[String]()
    for model in caps.accelerators():
        _ = accelerators.insert(model.as_str())
    return PlatformCaps(os^, arch^, accelerators^, caps.whole_host)


def union_caps(providers: List[ProviderCaps]) -> PlatformCaps:
    """The capabilities of a platform of `providers`: the union of theirs, a whole
    host when any offers one, and nothing for no provider."""
    var all = PlatformCaps()
    for provider in providers:
        all = all^.union(caps_of(provider))
    return all^
