# =============================================================================
# credential.mojo: the credential the client signs with: the provider-standard
# variables, or the role of the machine the scheduler runs on, which the
# instance metadata service (IMDSv2) hands out for a few hours at a time.
#
# The port of `http/credential.rs` of the Rust crate js-provider-ec2. No text of
# this module (the keys, the credentials, an error) holds a secret access key or
# a session token. The role credential is fetched over the transport the client
# is given, so a test answers for the metadata service without a socket; it is
# kept until it has five minutes or less to live. What differs from Rust: the
# variables are read through an `EnvLookup`, and the process environment is read
# in one place, `StaticKeys.from_env`.
# =============================================================================

from aws_core import AwsCredential, AwsHttpTransport, CredentialHttpRequest, Header, ProcessEnv, host_header
from json import parse_json_value

from .timefmt import parse_rfc3339

# The address of the instance metadata service: the link-local address the cloud
# documents for it.
comptime IMDS_HOST: StaticString = "169.254.169.254"

# The path that issues a session token for the metadata service.
comptime _TOKEN_PATH: StaticString = "/latest/api/token"

# The path that lists the role of the machine.
comptime _ROLE_PATH: StaticString = "/latest/meta-data/iam/security-credentials/"

# The header that asks for the lifetime of a session token, in seconds.
comptime _TOKEN_TTL_HEADER: StaticString = "x-aws-ec2-metadata-token-ttl-seconds"

# The header that carries a session token.
comptime _TOKEN_HEADER: StaticString = "x-aws-ec2-metadata-token"

# The lifetime asked for a session token: six hours, the longest the service
# grants.
comptime _TOKEN_TTL: StaticString = "21600"

# A role credential is fetched again once it has this long to live or less.
comptime REFRESH_BEFORE_SECONDS: Int = 300

# The variable that holds the access key id.
comptime _KEY_ID_VARIABLE: StaticString = "AWS_ACCESS_KEY_ID"
# The variable that holds the secret access key.
comptime _SECRET_VARIABLE: StaticString = "AWS_SECRET_ACCESS_KEY"
# The variable that holds the session token of a temporary key.
comptime _TOKEN_VARIABLE: StaticString = "AWS_SESSION_TOKEN"


trait EnvLookup:
    """Where the provider-standard variables are read from."""

    def get(mut self, name: String) -> Optional[String]:
        """The value of the variable `name`, none when it is not set."""
        ...


struct _ProcessLookup(EnvLookup, Movable):
    """The process environment."""

    def __init__(out self):
        pass

    def get(mut self, name: String) -> Optional[String]:
        # libc's one `getenv` declaration (through `ProcessEnv`), not the standard
        # library's: a program that also links another package that reads the
        # environment through libc (the Compute Engine provider) would declare
        # the symbol twice. Only the three variables of this module are read.
        var env = ProcessEnv()
        var value = String()
        if name == _KEY_ID_VARIABLE:
            value = env.get(_KEY_ID_VARIABLE)
        elif name == _SECRET_VARIABLE:
            value = env.get(_SECRET_VARIABLE)
        elif name == _TOKEN_VARIABLE:
            value = env.get(_TOKEN_VARIABLE)
        if value.byte_length() == 0:
            return Optional[String]()
        return Optional[String](value)


struct StaticKeys(Copyable, Movable, Writable):
    """A long-lived key: an access key id and its secret, and a session token
    when the key is temporary. Written as `StaticKeys(access_key_id: <id>)` and
    nothing else."""

    var _access_key_id: String
    var _secret_access_key: String
    var _session_token: Optional[String]

    def __init__(out self, var access_key_id: String, var secret_access_key: String, var session_token: Optional[String]):
        self._access_key_id = access_key_id^
        self._secret_access_key = secret_access_key^
        self._session_token = session_token^

    @staticmethod
    def new(access_key_id: String, secret_access_key: String, session_token: Optional[String]) -> Self:
        """The key `access_key_id` with its `secret_access_key`, and a
        `session_token` when the key is temporary."""
        return Self(access_key_id, secret_access_key, session_token.copy())

    @staticmethod
    def from_lookup[L: EnvLookup](mut lookup: L) -> Optional[StaticKeys]:
        """The key the variables `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`
        and, when the key is temporary, `AWS_SESSION_TOKEN` hold according to
        `lookup`. A variable that is empty counts as absent, and none is the
        answer when the key id or the secret is. `AWS_REGION` is not read: the
        region of the configuration is the one used."""
        var id = _present(lookup, String(_KEY_ID_VARIABLE))
        var secret = _present(lookup, String(_SECRET_VARIABLE))
        var token = _present(lookup, String(_TOKEN_VARIABLE))
        if not id or not secret:
            return Optional[StaticKeys]()
        return Optional[StaticKeys](Self(id.take(), secret.take(), token^))

    @staticmethod
    def from_env() -> Optional[StaticKeys]:
        """The key the process environment holds, as `from_lookup` reads it. It
        is the one place this package reads the environment: the variables are
        the provider-standard credential, which is secret material and not
        configuration."""
        var lookup = _ProcessLookup()
        return Self.from_lookup(lookup)

    def credential(self) -> AwsCredential:
        """The key as the signer takes it."""
        var token = String()
        if self._session_token:
            token = self._session_token.value()
        return AwsCredential(self._access_key_id, self._secret_access_key, token)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the access key id and nothing else."""
        writer.write("StaticKeys(access_key_id: ", self._access_key_id, ")")


def _present[L: EnvLookup](mut lookup: L, name: String) -> Optional[String]:
    """The value of `name` when it is set and not empty."""
    var value = lookup.get(name)
    if value and value.value().byte_length() > 0:
        return value
    return Optional[String]()


struct Credentials(Copyable, Movable, Writable):
    """Where the credential comes from: a key given up front, or the role of
    the machine, read from the instance metadata service and kept until five
    minutes before it expires. Written as `Keys(StaticKeys(access_key_id:
    <id>))` or `InstanceRole`."""

    var _keys: Optional[StaticKeys]

    def __init__(out self, var keys: Optional[StaticKeys]):
        self._keys = keys^

    @staticmethod
    def Keys(var keys: StaticKeys) -> Self:
        """A key given up front."""
        return Self(Optional[StaticKeys](keys^))

    @staticmethod
    def InstanceRole() -> Self:
        """The role of the machine."""
        return Self(Optional[StaticKeys]())

    @staticmethod
    def standard() -> Self:
        """The provider-standard credential: the key the environment holds
        (`StaticKeys.from_env`), else the role of the machine."""
        return Self(StaticKeys.from_env())

    def is_keys(self) -> Bool:
        """Whether the credential is a key given up front."""
        return Bool(self._keys)

    def is_instance_role(self) -> Bool:
        """Whether the credential is the role of the machine."""
        return not Bool(self._keys)

    def keys(self) -> Optional[StaticKeys]:
        """The key, when the credential is one."""
        return self._keys.copy()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind of credential, and the key id of a key."""
        if self._keys:
            writer.write("Keys(", self._keys.value(), ")")
        else:
            writer.write("InstanceRole")


struct RoleCredential(Copyable, Movable):
    """A role credential and the second it expires at."""

    var credential: AwsCredential
    var expires: Int

    def __init__(out self, var credential: AwsCredential, expires: Int):
        self.credential = credential^
        self.expires = expires

    def is_kept(self, now: Int) -> Bool:
        """Whether it has more than five minutes to live at `now`."""
        return self.expires > now + REFRESH_BEFORE_SECONDS


def _imds[
    X: AwsHttpTransport
](mut transport: X, method: String, path: String, name: String, value: String) -> Optional[String]:
    """One exchange with the metadata service: the body of a 200 answer as
    text, none for any failure."""
    var request = CredentialHttpRequest(method, "http", String(IMDS_HOST), 80, path)
    request.headers.append(Header("Host", host_header(String(IMDS_HOST), 80, "http")))
    request.headers.append(Header(name, value))
    try:
        var answer = transport.send(request)
        if answer.status != 200:
            return Optional[String]()
        return Optional[String](String(from_utf8=Span(answer.body)))
    except:
        return Optional[String]()


def _role_credential(document: String) -> Optional[RoleCredential]:
    """The credential the metadata service's JSON document holds:
    `AccessKeyId`, `SecretAccessKey`, `Token` and `Expiration` (RFC 3339)."""
    try:
        var value = parse_json_value(document)
        var expires = parse_rfc3339(value.get("Expiration").as_string())
        if not expires:
            return Optional[RoleCredential]()
        return Optional[RoleCredential](
            RoleCredential(
                AwsCredential(
                    value.get("AccessKeyId").as_string(),
                    value.get("SecretAccessKey").as_string(),
                    value.get("Token").as_string(),
                ),
                expires.value(),
            )
        )
    except:
        return Optional[RoleCredential]()


def fetch_role[X: AwsHttpTransport](mut transport: X) -> Optional[RoleCredential]:
    """The role credential of the machine: a session token, the role's name,
    then its credential. None when any step does not answer."""
    var token = _imds(transport, "PUT", String(_TOKEN_PATH), String(_TOKEN_TTL_HEADER), String(_TOKEN_TTL))
    if not token:
        return Optional[RoleCredential]()
    var roles = _imds(transport, "GET", String(_ROLE_PATH), String(_TOKEN_HEADER), token.value())
    if not roles:
        return Optional[RoleCredential]()
    var first = String(roles.value().split("\n")[0].strip())
    if roles.value().byte_length() == 0:
        return Optional[RoleCredential]()
    var document = _imds(transport, "GET", String(_ROLE_PATH) + first, String(_TOKEN_HEADER), token.value())
    if not document:
        return Optional[RoleCredential]()
    return _role_credential(document.value())
