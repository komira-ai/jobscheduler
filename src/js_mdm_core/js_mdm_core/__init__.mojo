"""`js_mdm_core`: the settings, units, profiles and pins of the MDM kit of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md,
step J33).

The port of the Rust crate `js-mdm-core` (crates/js-mdm-core). Pure: no clock, no sleep, no socket, no file, no hashed
collection, no pointer in a public signature; every function is settings text in, bytes out. A refusal that Rust returns in
an `Err` is a typed error, raised.
"""

from .acme import Acme, DnsProvider
from .ade import AdeProfile
from .commands import dep_cert_request_path, scep_ca_init_args
from .config import (
    AdeSettings,
    ConfigError,
    DEFAULT_UNIT_PREFIX,
    DepCert,
    MdmConfig,
    ScepCa,
    default_skip_items,
    keys,
)
from .https import HttpsUrl, HttpsUrlError
from .ipv4 import Cidr, Ipv4, SocketAddr, lan_address
from .path import AbsPath, PathError
from .pins import BUILT_IN, Member, Packing, Pin, Pins, PinsError, Tool
from .profile import Challenge, PayloadUuids, Topic, enrollment, payload_uuids, uuid_v5
from .profile_error import ProfileError
from .render import (
    CADDYFILE_NAME,
    Comments,
    Rendered,
    Unit,
    UnitNames,
    compare_with_installed,
    manifest,
    render,
    render_tls,
    strip_comments,
)
from .settings import Settings, SettingsError
from .template import TemplateError, Values, render_template, template_names, template_text
from ._text import debug_quote, is_control, is_space, lines_of, parse_u16, parse_u32
