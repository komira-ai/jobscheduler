# =============================================================================
# _listen_rules.mojo: the three rules about one listen address that the flags
# and the configuration file share (`crates/js-lease-server/src/config/
# listen.rs` and `status_policy` of `config.rs`).
#
# Private to the package: `listeners.mojo` re-exposes them with docs, and
# `server_table.mojo` uses them while it reads `[server]`. They live apart so
# that `server_table.mojo` (which `listeners.mojo` imports for `ServerKeys`)
# does not import `listeners.mojo` back.
# =============================================================================

from js_config.address import SocketAddr, is_private_address


def not_loopback_reason(addr: SocketAddr) -> Optional[String]:
    """Why the readiness route may not be served on `addr`, or none when it
    may: it takes no token, so only a loopback address serves it."""
    if addr.is_loopback():
        return Optional[String]()
    return Optional[String](
        String(
            addr,
            " is not a loopback address: the readiness route takes no token,"
            " so it is served on a loopback address only",
        )
    )


def not_private_reason(addr: SocketAddr) -> Optional[String]:
    """Why the metrics may not be served on `addr`, or none when they may:
    they take no token, so only a private address serves them."""
    if is_private_address(addr):
        return Optional[String]()
    return Optional[String](
        String(
            addr,
            " is not a private address: the metrics take no token, so they"
            " are served on a private address only",
        )
    )


def clear_text_reason(addr: SocketAddr, tls: Bool, pair: String) -> Optional[String]:
    """Why `addr` may not be served without TLS, or none when it may: it is a
    loopback address, or `tls` says the server has a certificate and key.
    `pair` names the two settings that give them."""
    if tls or addr.is_loopback():
        return Optional[String]()
    return Optional[String](
        String(
            addr,
            " is not a loopback address, so ",
            pair,
            " are required: a bearer token never crosses a network in clear",
        )
    )
