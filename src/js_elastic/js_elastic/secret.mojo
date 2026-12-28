# =============================================================================
# secret.mojo: text that must never reach a log, an error message or a status
# page.
#
# The port of `js_elastic::secret` (crates/js-elastic/src/secret.rs). `Secret`
# and `BootPayload` are not Copyable, and their text form (`write_to`, the port
# of Rust's `Debug`) never shows their text. The text comes out only through
# `expose`, at the one place that has to send it.
# =============================================================================


struct Secret(Movable, Writable):
    """A secret. It is never in a log, a text form or a status page: it cannot
    be copied, and its text form is `***`. The text comes out only through
    `Secret.expose`, at the one place that has to send it."""

    var _v: String

    def __init__(out self, var text: String):
        """A secret holding `text`."""
        self._v = text^

    def expose(self) -> String:
        """The text. Call it only where the secret is delivered."""
        return self._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `***`."""
        writer.write("***")


struct BootPayload(Movable, Writable):
    """What a machine is given to boot with, rendered by the service and
    opaque to the provider, which delivers it as it is in whatever field its
    cloud has. It holds secrets (a network key), so it is a `Secret`. Its text
    form is `BootPayload(***)`."""

    var _v: Secret

    def __init__(out self, var text: String):
        """A payload of `text`."""
        self._v = Secret(text^)

    def byte_length(self) -> Int:
        """The payload's size in bytes."""
        return self._v.expose().byte_length()

    def is_empty(self) -> Bool:
        """Whether the payload is empty."""
        return self.byte_length() == 0

    def expose(self) -> String:
        """The payload, to be delivered to the machine as it is."""
        return self._v.expose()

    def write_to(self, mut writer: Some[Writer]):
        """Writes `BootPayload(***)`."""
        writer.write("BootPayload(", self._v, ")")
