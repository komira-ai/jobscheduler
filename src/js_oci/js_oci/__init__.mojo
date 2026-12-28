"""`js_oci`: the slice of the registry client of jobscheduler that `js-bundle` uses, in Mojo (docs/design/mojo-jobscheduler.md, step J33).

The port of the items of the Rust crate `js-oci` (crates/js-oci) that the Rust crate `js-bundle-cli` uses; step J18 ports
the rest into this same package. The package is specified by its tests (tests/) and by README.md.
"""

from . import media
from .credentials import Credentials
from .digest import Digest, Tag
from .error import LayoutFault, OciError, OciErrorKind
from .ip import AddressClass, IpAddress, classify
from .layout import Layout
from .location import Authority, HTTP_PORT, HTTPS_PORT, Location, component_ok, path_ok
from .manifest import Descriptor, Kind, Limits, Manifest, check_platform, parse_manifest
from .policy import Allow, Policy
from .publish import Published, Repository
from .source import BlobSink, BundleSource, ListSink, fetch_config
from .text import clip, escape, shown, url_shown
from .transport import RegistryTransport, transport_failure
from oci import query_escape
