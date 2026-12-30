# =============================================================================
# alert_sink.mojo: the webhook sink the configuration file names for the scaler's
# alerts.
#
# The port of crates/js-lease-server/src/alerts.rs. The token is read through the
# server's owner-only reader and parsed as an API key is (one key of printable
# ASCII), then sent as a bearer header. `AlertKeys` is local to this package:
# `js_config` does not hold the alert keys of the file yet.
# =============================================================================

from js_alert import DELIVERY_LIMIT_NS, WebhookSink
from js_config.refusal import StartupError
from js_config.secret import SecretFiles
from js_provider_lambdalabs import ApiKey

# How often an alert that keeps holding is sent again unless
# `server.alert_repeat_after` says otherwise.
comptime DEFAULT_ALERT_REPEAT_NS: UInt64 = 3_600_000_000_000

comptime _TOKEN_PLACE = "server.alert_webhook_token_file"
comptime _URL_PLACE = "server.alert_webhook_url"
comptime _SOURCE = "lease-server"


struct AlertKeys(Copyable, Movable):
    """The keys of the configuration file that name the webhook."""

    # `server.alert_webhook_url`.
    var webhook_url: String
    # `server.alert_webhook_token_file`, when the file names one.
    var token_file: Optional[String]

    def __init__(out self, *, var webhook_url: String, var token_file: Optional[String]):
        self.webhook_url = webhook_url^
        self.token_file = token_file^


def alert_sink[
    F: SecretFiles
](keys: Optional[AlertKeys], files: F) raises StartupError -> Optional[WebhookSink]:
    """The webhook sink `server.alert_webhook_url` names, with the bearer token
    read from its owner-only file; none when the file names no URL. Nothing is
    sent here.

    Raises `StartupError` at `server.alert_webhook_token_file` when the token
    cannot be read or is not a key, and at `server.alert_webhook_url` when the
    sink may not dial the URL."""
    if not keys:
        return Optional[WebhookSink]()
    ref named = keys.value()
    var authorization = Optional[String]()
    if named.token_file:
        var path = named.token_file.value()
        var bytes = List[UInt8]()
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
            WebhookSink(named.webhook_url, authorization, _SOURCE, DELIVERY_LIMIT_NS)
        )
    except why:
        raise StartupError.at(_URL_PLACE, String(why))
