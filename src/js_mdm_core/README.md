# js_mdm_core

The settings, units, profiles and pins of the MDM kit of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, step
J33): the port of the Rust crate `js-mdm-core`. It is pure and every function is bytes in, bytes out: no clock, no
sleep, no socket, no file, no pointer in a public signature, no hashed collection. It has no dependency on another
package of this repository.

- `Settings`, `SettingsError`: the closed `KEY=VALUE` file.
- `MdmConfig`, `AdeSettings`, `ScepCa`, `DepCert`, `Cidr`, `Ipv4`, `ConfigError`, `keys`: the checked settings; `Acme`,
  `DnsProvider`, `SocketAddr`: the ACME settings the TLS verb reads.
- `AbsPath`, `HttpsUrl` and their errors: the two small value types the settings use.
- `render`, `render_tls`, `Rendered`, `Unit`, `UnitNames`, `strip_comments`, `manifest`, `Comments`,
  `compare_with_installed`: the six install units and the Caddyfile, the four TLS units, and the hash list of them that
  `sha256sum` prints.
- `render_template`, `Values`, `TemplateError`, `template_names`, `template_text`, `BUILT_IN`: the `@KEY@` substitution and
  the text of the templates and of `pins.txt` that the package carries.
- `enrollment`, `Topic`, `Challenge`, `payload_uuids`, `uuid_v5`, `AdeProfile`, `ProfileError`: the `.mobileconfig` and
  the ADE profile JSON.
- `Pins`, `Pin`, `Tool`, `Packing`, `PinsError`: the pinned upstream tools.
- `scep_ca_init_args`, `dep_cert_request_path`: the arguments of the tools.

The output is held to the files of the Rust crate: the tests read `crates/js-mdm-core/tests/golden/example` and the files of
the earlier installer in `crates/js-mdm-core/tests/kbf_f89ed5c`, and compare byte for byte. The one Rust test that needs a
real host (`installed_host.rs`, `#[ignore]`d) is `compare_with_installed` here: give it the settings file of the host and
the hash list `grep -v '^[[:space:]]*#' FILE | sha256sum` printed for each installed file (with the file's name), and it
returns the lines of the render that differ.

The examples below are built and run as tests with the package.

## Settings become a checked configuration

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_mdm_core import MdmConfig

var text = (
    "MDM_DNS_NAME=mdm.example.com\nMDM_BIND=10.0.0.10\nMDM_LAN_CIDR=10.0.0.0/24\nMDM_USER=js-mdm\n"
    "MDM_STATE=/var/lib/js-mdm\nMDM_ETC=/etc/js-mdm\nMDM_BIN=/opt/js-mdm/bin\nMDM_NANOHUB_PORT=9004\n"
    "MDM_SCEP_PORT=9005\nMDM_DEP_PORT=9001\nMDM_MEMORY_MAX=1G\nMDM_CPU_QUOTA=100%\nMDM_TASKS_MAX=256\n"
    "MDM_DEP_NAME=example\nMDM_ORG=Example\nMDM_PROFILE_ID=com.example.mdm\n"
)
var c = MdmConfig.parse(text)
assert_equal(c.slice, "js-mdm.slice")
assert_equal(String(c.lan), "10.0.0.0/24")
assert_equal(c.profile_display_name, "Example MDM")
```

## A setting that breaks a rule is refused, naming its key

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_mdm_core import MdmConfig

var text = (
    "MDM_DNS_NAME=mdm.example.com\nMDM_BIND=10.2.0.1\nMDM_LAN_CIDR=10.0.0.0/24\nMDM_USER=js-mdm\n"
    "MDM_STATE=/var/lib/js-mdm\nMDM_ETC=/etc/js-mdm\nMDM_BIN=/opt/js-mdm/bin\nMDM_NANOHUB_PORT=9004\n"
    "MDM_SCEP_PORT=9005\nMDM_DEP_PORT=9001\nMDM_MEMORY_MAX=1G\nMDM_CPU_QUOTA=100%\nMDM_TASKS_MAX=256\n"
    "MDM_DEP_NAME=example\nMDM_ORG=Example\nMDM_PROFILE_ID=com.example.mdm\n"
)
var said = String()
try:
    _ = MdmConfig.parse(text)
except e:
    said = String(e)
assert_equal(
    said,
    "MDM_BIND=10.2.0.1: not inside MDM_LAN_CIDR (a container bridge's or another network's address?)",
)
```

## The units are rendered and listed by the hash of their text

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_mdm_core import Acme, Comments, MdmConfig, manifest, render, render_tls

var text = (
    "MDM_DNS_NAME=mdm.example.com\nMDM_BIND=10.0.0.10\nMDM_LAN_CIDR=10.0.0.0/24\nMDM_USER=js-mdm\n"
    "MDM_STATE=/var/lib/js-mdm\nMDM_ETC=/etc/js-mdm\nMDM_BIN=/opt/js-mdm/bin\nMDM_NANOHUB_PORT=9004\n"
    "MDM_SCEP_PORT=9005\nMDM_DEP_PORT=9001\nMDM_MEMORY_MAX=1G\nMDM_CPU_QUOTA=100%\nMDM_TASKS_MAX=256\n"
    "MDM_DEP_NAME=example\nMDM_ORG=Example\nMDM_PROFILE_ID=com.example.mdm\n"
    "MDM_ACME_EMAIL=admin@example.com\nMDM_ACME_SERVER=https://acme-v02.api.letsencrypt.org/directory\n"
    "MDM_ACME_DNS_PROVIDER=cloudflare\nMDM_ACME_RESOLVERS=\"192.0.2.53:53 198.51.100.53:53\"\n"
    "MDM_ACME_PROPAGATION_WAIT=300s\n"
)
var c = MdmConfig.parse(text)
var files = render(c).files()
var tls = render_tls(c, Acme.parse(text))
for i in range(len(tls)):
    files.append(tls[i].copy())
assert_equal(len(files), 11)
assert_equal(files[0].name, "js-mdm.slice")
var lines = manifest(files, Comments.Strip).split("\n")
assert_equal(len(lines), 12)
assert_true(String(lines[6]).endswith("  Caddyfile"))
```

## The enrollment profile is a property list

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_mdm_core import Challenge, MdmConfig, Topic, enrollment

var text = (
    "MDM_DNS_NAME=mdm.example.com\nMDM_BIND=10.0.0.10\nMDM_LAN_CIDR=10.0.0.0/24\nMDM_USER=js-mdm\n"
    "MDM_STATE=/var/lib/js-mdm\nMDM_ETC=/etc/js-mdm\nMDM_BIN=/opt/js-mdm/bin\nMDM_NANOHUB_PORT=9004\n"
    "MDM_SCEP_PORT=9005\nMDM_DEP_PORT=9001\nMDM_MEMORY_MAX=1G\nMDM_CPU_QUOTA=100%\nMDM_TASKS_MAX=256\n"
    "MDM_DEP_NAME=example\nMDM_ORG=Example\nMDM_PROFILE_ID=com.example.mdm\n"
)
var topic = Topic.parse("com.apple.mgmt.External.0a1b2c3d-4e5f-6a7b-8c9d-0e1f2a3b4c5d")
var profile = enrollment(MdmConfig.parse(text), topic, Challenge.parse("a-b_C9"))
assert_true(profile.startswith('<?xml version="1.0" encoding="UTF-8"?>\n'))
assert_true(profile.endswith("</plist>\n"))
```

## The pinned tools

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_mdm_core import Pins, Tool

var pins = Pins.built_in()
assert_equal(len(pins.all()), 6)
assert_equal(pins.get(Tool.Caddy).url.host(), "github.com")
assert_true(pins.get(Tool.Caddy).archive().startswith("caddy_"))
```
