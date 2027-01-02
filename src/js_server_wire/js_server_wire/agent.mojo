# =============================================================================
# agent.mojo: what a host says to the program's agent listener, and what it
# reads of the answers.
#
# The messages are those of the Rust server's tests
# (crates/js-lease-server/tests/server/agents_support.rs `job_hello`, `beat`,
# jobs_support.rs `commands`): a hello of a host of `setup.POOL` that speaks
# the per-job messages, the heartbeat of the session its welcome opened, and
# the job starts a heartbeat's reply carries.
# =============================================================================

from std.pathlib import Path

from json import parse_json_value
from js_server.testing import HostCa, shapes


struct Certs(Movable):
    """A test CA of host certificates and a leaf of each shape
    (`js_server.testing`), written as PEM into a directory: `host_ca.pem`, and
    `<shape>_cert.pem` with `<shape>_key.pem`. `farm_1` names the host
    `farm-1` in the right shape; the others are of the wrong shape."""

    var dir: String
    """The directory, with a slash after it."""

    def __init__(out self, dir: String) raises:
        """Issues the CA and every leaf into `dir`."""
        self.dir = dir.copy()
        var ca = HostCa.new()
        Path(dir + "host_ca.pem").write_text(ca.ca.cert_pem())
        for shape in shapes():
            var leaf = ca.issue(shape)
            Path(dir + shape + "_cert.pem").write_text(leaf.cert_pem())
            Path(dir + shape + "_key.pem").write_text(leaf.key_pem())

    def ca(self) -> String:
        """The CA's certificate file."""
        return self.dir + "host_ca.pem"

    def of(self, shape: String) -> Optional[Tuple[String, String]]:
        """The certificate and key files of `shape`."""
        return Optional[Tuple[String, String]]((self.dir + shape + "_cert.pem", self.dir + shape + "_key.pem"))


def hello_json(host: String) -> String:
    """The hello of `host`: the pool's shape, no GPU, `x86_64`, the per-job
    messages, serving."""
    return (
        '{"host_id":"'
        + host
        + '","pool":"burst","agent_version":"0.1.0","shape":{"cpu_millis":8000,'
        + '"memory_bytes":17179869184,"gpus":0},"capabilities":{"per-job":"true",'
        + '"arch":"x86_64"},"labels":{"rack":"r1"},"phase":"serving","agent_process":"process-of-'
        + host
        + '"}'
    )


@fieldwise_init
struct HostSession(Copyable, Movable):
    """The session a welcome opened."""

    var host: String
    """The host."""
    var epoch: Int64
    """The epoch the welcome gave."""
    var secret: String
    """The session secret the welcome gave."""

    @staticmethod
    def of(host: String, welcome: String) raises -> HostSession:
        """The session of the welcome `welcome` to `host`."""
        var doc = parse_json_value(welcome)
        return HostSession(host.copy(), doc.get("epoch").as_int64(), doc.get("session").as_string())

    def beat(self) -> String:
        """A serving heartbeat of this session, listing no job."""
        return (
            '{"host_id":"'
            + self.host
            + '","epoch":'
            + String(self.epoch)
            + ',"session":"'
            + self.secret
            + '","phase":"serving"}'
        )


def starts(reply: String) raises -> List[String]:
    """The job ids of the `job_start` commands of the heartbeat reply
    `reply`, in order."""
    var doc = parse_json_value(reply)
    var out = List[String]()
    if not doc.has("commands"):
        return out^
    var commands = doc.get("commands")
    for i in range(commands.array_len()):
        var command = commands.element_at(i)
        if command.has("type") and command.get("type").as_string() == "job_start":
            out.append(command.get("job_id").as_string())
    return out^
