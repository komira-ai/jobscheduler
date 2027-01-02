# =============================================================================
# refuse.mojo: what this program does not serve, refused by name.
#
# A server started with the job service (`--job-listen`, or
# `server.job_listen`) is the whole server: the store, the job tables, the
# agent routes, the job port, the passes, the callbacks (`jobs.mojo`). One
# started without it serves the readiness route, the metrics route and `GET
# /healthz` (`serve.mojo`). A flag, or a key of the configuration file, that
# asks for a part the program does not serve is refused at the start with
# `js-lease-server: <flag>: <what> is not served by this release yet; the Rust
# release of js-lease-server serves it` and status 2 (docs/design/
# mojo-jobscheduler.md, section 5.2), so a server whose configuration asks for
# it stays on the Rust release:
#
#   | asks for                                  | named                 | refused as                                  |
#   |-------------------------------------------|-----------------------|---------------------------------------------|
#   | the verb `job-store`                      | `job-store`           | the job-store cutover                       |
#   | an IPv6 listen address                    | the flag or key       | an IPv6 listen address                      |
#   | the agents' own listener                  | `server.agent_listen` | the agents' own listener                    |
#   | TLS with no client CA for agents          | `--tls-cert`          | TLS without agent client certificates       |
#   | TLS, with no job service                  | `--tls-cert`          | TLS without the job service                 |
#   | a client CA, with no job service          | `--agent-client-ca`   | agent client certificates without the job service |
#   | a store, with no job service              | `--store`             | a store without the job service             |
#
# `--usage-db`, `--usage-off` and the other usage settings are accepted and have no effect: the program keeps no
# usage, and the configuration cannot tell a default from a flag. The refusals that js_config already makes (`--pool-config`, the removed
# curve wait bound, elastic pools, the alert webhook) come first, in `configure`.
# =============================================================================

from js_config.address import SocketAddr
from js_config.config import ServerConfig
from js_config.refusal import StartupError, not_served

comptime VERB = "job-store"
"""The verb of the job-store cutover."""


def refuse_verb(args: List[String]) raises StartupError:
    """Refuses the verb `job-store` when it is the first word of `args` (the
    words after the program's name)."""
    if len(args) > 0 and args[0] == VERB:
        raise not_served(String(VERB), String("the job-store cutover"))


def _ipv4_only(place: String, addr: SocketAddr) raises StartupError:
    if not addr.is_ipv4():
        raise not_served(place, String("an IPv6 listen address"))


def refuse_unserved(config: ServerConfig) raises StartupError:
    """Refuses a configuration that asks for a part this program does not
    serve, naming the flag or key, in the order of the module header's table
    (the addresses first)."""
    _ipv4_only(config.listen_flag, config.listen)
    if config.agent_listen:
        _ipv4_only(String("server.agent_listen"), config.agent_listen.value())
    if config.job_listen:
        _ipv4_only(String("--job-listen"), config.job_listen.value())
    if config.metrics_listen:
        _ipv4_only(String("--metrics-listen"), config.metrics_listen.value())
    if config.ready_listen:
        _ipv4_only(String("--ready-listen"), config.ready_listen.value())
    if config.agent_listen:
        raise not_served(String("server.agent_listen"), String("the agents' own listener"))
    if config.tls and not config.agent_client_ca:
        raise not_served(String("--tls-cert"), String("TLS without agent client certificates"))
    if config.job_listen:
        return
    if config.tls:
        raise not_served(String("--tls-cert"), String("TLS without the job service"))
    if config.agent_client_ca:
        raise not_served(String("--agent-client-ca"), String("agent client certificates without the job service"))
    if config.store:
        raise not_served(String("--store"), String("a store without the job service"))
