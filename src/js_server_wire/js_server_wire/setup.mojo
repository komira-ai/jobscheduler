# =============================================================================
# setup.mojo: what a test hands the program: its scratch directory, the files
# its flags name, and the command line.
#
# The files are those of the Rust server's own tests
# (crates/js-lease-server/tests/server/support.rs and agents_support.rs): the
# client token (owner-only, as `--token-file` requires), the agent pool of two
# hosts of 8 cores and 16 GiB on `x86_64` (`JOB_POOL`), the store file naming
# a database (owner-only, as `--store` requires), and, for an agent listener,
# the certificate the program serves, its key (owner-only) and the CA whose
# host certificates it admits. Every path is under the test's private
# directory (`TEST_TMPDIR`); the ports are the kernel's (`127.0.0.1:0`).
# =============================================================================

from std.os import mkdir
from std.os.path import realpath
from std.pathlib import Path

from js_store.server_store import owner_only
from runtime_paths import test_tmpdir

comptime PROGRAM = "js-lease-server/js-lease-server"
"""The program, as the BUCK file stages it into the test's directory."""

comptime CLOCKED = "js-lease-server-clocked/js-lease-server-clocked"
"""The test build whose clock the test moves (js_server_wire_clock)."""

comptime TOKEN = "abcdefghijklmnopqrstuvwxyz-0123456789"
"""The client token: the client named `default`."""

comptime CLIENT = "default"
"""The name the program gives the client of `--token-file`."""

comptime POOL = 'name = "burst"\nclass = "burst-host"\nmax_machines = 2\n\n[shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n\n[capabilities]\narch = "x86_64"\n'
"""The agent pool: up to two hosts of 8 cores and 16 GiB, on `x86_64`."""

comptime TLS = "src/http_core/tests/fixtures/tls/"
"""Where the BUCK file stages komira's TLS fixtures: the `localhost`
certificate the program serves, its key, and the root a client trusts."""


def staged(relative: String) raises -> String:
    """The absolute path of `relative` in the test's directory, where the
    BUCK file stages its data."""
    return realpath(".") + "/" + relative


def scratch(name: String) raises -> String:
    """A new, empty directory `name` in the test's private directory, with a
    slash after it."""
    var dir = test_tmpdir() + "/" + name
    mkdir(dir)
    return dir + "/"


def write_private(path: String, text: String) raises -> String:
    """Writes `text` to `path`, owner-only (0600); answers `path`."""
    owner_only(path)
    Path(path).write_text(text)
    return path


def write_plain(path: String, text: String) raises -> String:
    """Writes `text` to `path`; answers `path`."""
    Path(path).write_text(text)
    return path


def job_args(dir: String, tick: String) -> List[String]:
    """The command line of a server with the job service on, in `dir`: the
    state file there, a fresh boot, the token and the pool files there (which
    `files` writes), the tick `tick`, no drain hold, and both listeners on
    loopback ports of the kernel's."""
    var args = List[String]()
    for pair in [
        ("--listen", "127.0.0.1:0"),
        ("--job-listen", "127.0.0.1:0"),
        ("--state-file", dir + "state"),
        ("--boot", "initialise"),
        ("--token-file", dir + "token"),
        ("--agent-pool-config", dir + "agent-pool.toml"),
        ("--tick", tick),
        ("--drain-hold", "0ms"),
    ]:
        args.append(String(pair[0]))
        args.append(String(pair[1]))
    return args^


def files(dir: String) raises:
    """Writes the token and the pool files `job_args` names into `dir`."""
    _ = write_private(dir + "token", String(TOKEN) + "\n")
    _ = write_plain(dir + "agent-pool.toml", String(POOL))


def store_args(dir: String, url: String) raises -> List[String]:
    """`--store` naming the database of the connection URL `url`, through an
    owner-only file in `dir`."""
    var args = List[String]()
    args.append(String("--store"))
    args.append(write_private(dir + "store", url + "\n"))
    return args^


def tls_args(dir: String, client_ca: String) raises -> List[String]:
    """The program's TLS: komira's `localhost` certificate and its key (copied
    owner-only into `dir`), admitting the hosts whose certificates chain to
    the CA file `client_ca`."""
    var cert = write_plain(dir + "server-cert.pem", Path(staged(String(TLS) + "leaf_cert.pem")).read_text())
    var key = write_private(dir + "server-key.pem", Path(staged(String(TLS) + "leaf_key.pem")).read_text())
    var args = List[String]()
    for pair in [("--tls-cert", cert), ("--tls-key", key), ("--agent-client-ca", client_ca)]:
        args.append(String(pair[0]))
        args.append(String(pair[1]))
    return args^


def joined(var first: List[String], more: List[String]) -> List[String]:
    """`first`, then `more`."""
    for word in more:
        first.append(word.copy())
    return first^
