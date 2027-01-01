# js_mac_provision

The macOS provisioning of the pf anchor of jobscheduler, in Mojo: the port of the Rust crate `js-mac-provision`
(`docs/design/mojo-jobscheduler.md`, step J35).

- `policy`: `UidRange`, `Endpoint`, `AnchorName` and `PolicyError`: the values the rules are made from, each checked
  when it is made.
- `render`: the text of the anchor's rules for a pool of uids and its endpoints.
- `pfctl`: the `Pfctl` trait (a program run with arguments, no shell, both streams captured) and `SystemPfctl`, its
  real runner.
- `provision`: `Provisioner.install`, `check` and `remove`, and `enforced`.
- `counters`: the per-rule packet counters of an anchor.
- `agent_flags`: the pf policy the agent's flags file gives.
- `apply`: the body of the pf daemon: load the anchor unless it is in force.
- `launchd`, `daemon`: the property lists of the package's two LaunchDaemons.
- `testing`: `FakePfctl` and `FixedFacts`, the fakes of the tests.

Not ported: `probe` and `pf_probe` (a root-only test tool) and `tests/pf_as_root.rs` (needs root and pf on a Mac).

## Example

The rules of a pool of one uid and one endpoint:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_mac_provision import AnchorName, Endpoint, UidRange, render

var anchor = AnchorName.new("a")
var uids = UidRange.new(701, 1)
var endpoints = List[Endpoint]()
endpoints.append(Endpoint.parse("192.0.2.10:443"))
var rules = render(uids, endpoints, anchor)
assert_true(rules.find("pass out quick inet proto tcp from any to 192.0.2.10 port 443 user 701 keep state").or_else(-1) >= 0)
```
