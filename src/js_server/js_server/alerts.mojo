# =============================================================================
# alerts.mojo: the webhook sink the configuration file names for the scaler's
# alerts (step J31 of docs/design/mojo-jobscheduler.md).
#
# The port of crates/js-lease-server/src/alerts.rs: the sink `server.
# alert_webhook_url` names, with the bearer token read from its owner-only
# file; none when the file names no URL. Nothing is sent here. The token file
# is read before the URL is checked, and a refusal names the key at fault and
# repeats neither the URL nor the token.
#
# Differences from Rust: the sink is the concrete `WebhookSink` (there is no
# `Arc<dyn AlertSink>`), and the default repeat is in nanoseconds.
# =============================================================================

from js_alert import DELIVERY_LIMIT_NS, WebhookSink
from js_config.refusal import BadValue, StartupError
from js_config.secret import SecretFiles
from js_config.server_table import AlertKeys
from js_provider_lambdalabs import ApiKey, KeyFileError

comptime DEFAULT_ALERT_REPEAT_NS: UInt64 = 3_600_000_000_000
"""How often an alert that keeps holding is sent again unless
`server.alert_repeat_after` says otherwise: one hour, in nanoseconds."""

comptime _TOKEN_PLACE = "server.alert_webhook_token_file"
comptime _URL_PLACE = "server.alert_webhook_url"


def alert_sink[
    F: SecretFiles
](keys: Optional[AlertKeys], files: F) raises StartupError -> Optional[WebhookSink]:
    """The webhook sink `server.alert_webhook_url` names, sending the bearer
    token read from its owner-only file when one is named; none when `keys` is
    none. Nothing is sent here.

    Raises `StartupError` at `server.alert_webhook_token_file` when the file is
    not read or does not hold one key, and at `server.alert_webhook_url` when
    the URL is not one the sink may dial; the token file is read first."""
    if not keys:
        return None
    var authorization = Optional[String]()
    if keys.value().token_file:
        var path = keys.value().token_file.value().copy()
        var bytes: List[UInt8]
        try:
            bytes = files.read_private(path)
        except why:
            raise StartupError.at(_TOKEN_PLACE, why.reason)
        try:
            authorization = Optional[String](ApiKey.parse(path, bytes).authorization())
        except why:
            raise StartupError.at(_TOKEN_PLACE, String(why))
    try:
        return Optional[WebhookSink](
            WebhookSink(
                keys.value().webhook_url,
                authorization,
                String("lease-server"),
                DELIVERY_LIMIT_NS,
            )
        )
    except why:
        raise StartupError.at(_URL_PLACE, String(why))
