# js_mdm

The `js-mdm` program of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the port of the Rust crate
`js-mdm`. It applies the units, Caddyfile and pins of `js_mdm_core` to a Linux host through `js_host_step`, in four
verbs: `fetch` (the pinned upstream archives, over HTTPS, as yourself), `install` (as root: the user, the directories,
the binaries, the secrets, the SCEP CA, the units and the services, or with `--uninstall` the units taken away), `tls`
(the certificate over ACME DNS-01 and its renewal) and `verify` (read-only health checks and the installed files
compared with the render). Every verb prints its plan and changes nothing until `--apply`. Exit 0 is done, 1 a step,
download or check failed, 2 refused.

- `cli_run_with(args, env, pins, out, err) -> Int` and `cli_run(args, env, out, err) -> Int`: the program over its
  arguments (without the program's name), an `Env` and two `Output` streams; the exit code.
- `Env[H, N, R]`: the host (`js_host_step.Host`), the network (`Download`), the random source (`RandomSource`) and the
  time in Unix seconds a verb acts through; `Net` and `SystemRandom` are the real network and entropy.
- `fetch_run`, `install_run`, `install_run_uninstall`, `tls_run`, `verify_run`: the verbs, over an `Env` and an
  `Output`; `Fetch`, `Install` and `Verify` say what they were asked for.
- `member`, `member_with_limit`: one member of a pinned zip or tar.gz, read in memory.
- `get_with`, `resolve_url`, `Net`: the download over HTTPS with its redirects, its size limit and its error words.
- `MdmError` and its `exit_code()`: the 27 reasons a verb refused (2) or failed (1), in the Rust crate's words.
- `Secret`, `secret_read`: the values of the root-only secret files, never shown.
- `StringOutput`, `FdOutput`, `put`: where the program writes.
- `js_mdm.fixtures`: the kit the tests and these examples use, a fake host with the archives of every pinned tool.

The examples below are built and run as tests with the package.

## A dry run prints the plan and changes nothing

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_host_step import Mode
from js_host_step.fake import FakeHost
from js_mdm import Fetch, StringOutput, fetch_run
from js_mdm.fixtures import fake_env, kit
from js_mdm_core import Tool

var k = kit()
var env = fake_env(FakeHost(1000), k.net())
var out = StringOutput()
var only = List[Tool]()
only.append(Tool.Caddy)
fetch_run(env, Fetch("/home/op/archives", only^), k.pins, Mode.DRY_RUN, out)
assert_true("DRY-RUN: download https://downloads.example.org/caddy/v1.0.0/caddy-v1.0.0.tar.gz" in out.text())
assert_equal(len(env.host.paths()), 0)
assert_equal(len(env.net.asked), 0)
```

## A refusal exits 2 and a failure exits 1

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_mdm import MdmError

var refused = MdmError.fetch_as_root()
assert_equal(refused.exit_code(), 2)
assert_equal(refused.text(), "run fetch as yourself, not root: downloads never run as root")
assert_equal(MdmError.command("ip -o -4 addr show", 1).exit_code(), 1)
```

## Help is the program's own text

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_host_step.fake import FakeHost
from js_mdm import StringOutput, cli_run
from js_mdm.fixtures import FakeNet, fake_env

var env = fake_env(FakeHost(1000), FakeNet.empty())
var out = StringOutput()
var err = StringOutput()
var words = List[String]()
words.append("--help")
assert_equal(cli_run(words, env, out, err), 0)
assert_true("Usage: js-mdm" in out.text())
assert_equal(err.text(), "")
```

## A redirect names its next URL against the one that answered

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_mdm import resolve_url

assert_equal(resolve_url("https://downloads.example.org/a/b", "/c"), "https://downloads.example.org/c")
assert_equal(resolve_url("https://downloads.example.org/a/b", "https://cdn.example.org/z"), "https://cdn.example.org/z")
```
