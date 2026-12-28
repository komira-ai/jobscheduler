# =============================================================================
# error.mojo: what can go wrong reading, pulling or publishing an artifact.
#
# The port of crates/js-oci/src/error.rs and of the `LayoutFault` of layout.rs,
# for the variants the `js-bundle` program reaches. An `OciError` has the
# `kind` of the Rust variant and the text of its `Display`, word for word; the
# few fields a caller reads (`status`, `limit`, `declared`, `got`, `path`, ...)
# are kept beside the text. Text a registry supplied is clipped to 128 bytes
# and escaped where it is shown unquoted; a URL carries no userinfo, query or
# fragment. Nothing that is printed holds a credential.
# =============================================================================

from js_types import debug_quoted

from .text import clip, shown, url_shown


struct OciErrorKind:
    """Which variant of the Rust crate's `Error` an `OciError` stands for.
    `NONE` is what a test helper reports for a call that did not raise; it is
    never raised."""

    comptime NONE: Int = -1
    """No failure."""
    comptime REFERENCE: Int = 0
    """A name that is not a well formed registry reference."""
    comptime DIGEST: Int = 1
    """A digest that is not `sha256:` and 64 lowercase hex digits."""
    comptime NOT_ALLOWED: Int = 2
    """A registry or namespace that is not on the allow-list."""
    comptime INSECURE: Int = 3
    """A URL that is not https."""
    comptime PLAIN_HTTP: Int = 4
    """An endpoint a plain-http entry may not use."""
    comptime PORT: Int = 5
    """An endpoint on a port that is neither 443 nor the registry's."""
    comptime ADDRESS: Int = 6
    """A connection to an address the allow-list does not permit."""
    comptime REALM: Int = 7
    """A token realm that is not the registry's host or an allowed one."""
    comptime TRANSPORT: Int = 8
    """Connecting, the request or a body failed."""
    comptime STATUS: Int = 9
    """A request answered with a status that is not success."""
    comptime AUTH: Int = 10
    """The registry's authentication challenge could not be answered."""
    comptime CREDENTIALS: Int = 11
    """A user name or password that cannot be sent as basic auth."""
    comptime TOO_LARGE: Int = 12
    """Something larger than its limit."""
    comptime MANIFEST_DIGEST: Int = 13
    """A manifest whose bytes do not hash to its pin."""
    comptime INDEX: Int = 14
    """A pin that names an image index."""
    comptime ARTIFACT_TYPE: Int = 15
    """A manifest of another artifact type than the kind's."""
    comptime UNSUPPORTED: Int = 16
    """A manifest or config feature this client does not take."""
    comptime MALFORMED: Int = 17
    """A manifest, config or token that is not what its type says."""
    comptime BLOB_DIGEST: Int = 18
    """A blob whose bytes do not hash to its digest."""
    comptime BLOB_SIZE: Int = 19
    """A blob whose length is not the manifest's."""
    comptime PLATFORM: Int = 20
    """An artifact for another platform."""
    comptime LAYOUT: Int = 21
    """An image-layout directory this client does not read."""
    comptime SINK: Int = 22
    """The sink a blob was written to failed."""
    comptime TAG: Int = 23
    """A tag the distribution spec does not allow."""
    comptime TAG_HELD: Int = 24
    """A tag that names another manifest."""
    comptime UPLOAD: Int = 25
    """A registry's answer to an upload that a publish cannot go on from."""


struct LayoutFault:
    """Which fault an `OciError` of kind `LAYOUT` is (the Rust `LayoutFault`)."""

    comptime VERSION: Int = 0
    """`oci-layout` declares a version other than 1.0.0."""
    comptime MALFORMED: Int = 1
    """`oci-layout` or `index.json` is not what a layout holds."""
    comptime UNREADABLE: Int = 2
    """A path could not be read."""
    comptime SYMLINK: Int = 3
    """A symbolic link was met below the root."""
    comptime NOT_REGULAR: Int = 4
    """A path is not the kind of file a layout holds there."""
    comptime NOT_LISTED: Int = 5
    """The manifest is not listed in `index.json`."""


struct OciError(Copyable, Movable, Writable):
    """A failure of reading, pulling or publishing an artifact: the `kind` of
    the Rust `Error` variant, the fields that kind has, and its text."""

    var kind: Int
    """An `OciErrorKind`."""
    var fault: Int
    """A `LayoutFault` when `kind` is `LAYOUT`, else -1."""
    var path: String
    """`LAYOUT`: the path (relative to the root, `.` for the root) of an
    unreadable path, a link or a wrong kind of file; the file (`oci-layout` or
    `index.json`) of a malformed one; the digest of an unlisted manifest; the
    shown version of an unknown one."""
    var not_found: Bool
    """`LAYOUT` and `UNREADABLE`: the path was not there (ENOENT)."""
    var status: Int
    """`STATUS`: the HTTP status, else 0."""
    var limit: UInt64
    """`TOO_LARGE`: the limit."""
    var declared: UInt64
    """`BLOB_SIZE`: the length the manifest states."""
    var got: UInt64
    """`BLOB_SIZE`: the length received (so far, if it passed the declared one)."""
    var have_artifact_type: Optional[String]
    """`ARTIFACT_TYPE`: the type the manifest states (clipped); none if it states none."""
    var _text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.fault = -1
        self.path = String()
        self.not_found = False
        self.status = 0
        self.limit = 0
        self.declared = 0
        self.got = 0
        self.have_artifact_type = None
        self._text = text.copy()

    def message(self) -> String:
        """The text of the failure, as the Rust `Display` writes it."""
        return self._text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


def reference_error(name: String) -> OciError:
    """`Error::Reference`."""
    return OciError(
        OciErrorKind.REFERENCE,
        debug_quoted(name) + " is not a well formed registry reference",
    )


def digest_error(text: String) -> OciError:
    """`Error::Digest`."""
    return OciError(
        OciErrorKind.DIGEST,
        debug_quoted(clip(text)) + " is not sha256: and 64 lowercase hex digits",
    )


def not_allowed_error(registry: String, repository: String) -> OciError:
    """`Error::NotAllowed`."""
    return OciError(
        OciErrorKind.NOT_ALLOWED,
        registry + "/" + repository + " is not on the registry allow-list",
    )


def address_error(host: String, addr: String, class_name: String) -> OciError:
    """`Error::Address`; `host` is already escaped."""
    return OciError(
        OciErrorKind.ADDRESS,
        host + " resolves to " + addr + ", a " + class_name + " address",
    )


def realm_error(realm: String) -> OciError:
    """`Error::Realm` for the realm text `realm` (shown without its query)."""
    return OciError(
        OciErrorKind.REALM,
        "the token realm " + url_shown(realm) + " is not the registry's host or an allowed host",
    )


def status_error(url: String, status: Int) -> OciError:
    """`Error::Status` for the request to `url`."""
    var e = OciError(
        OciErrorKind.STATUS,
        url_shown(url) + ": the registry answered " + String(status),
    )
    e.status = status
    return e^


def auth_error(text: String) -> OciError:
    """`Error::Auth`."""
    return OciError(OciErrorKind.AUTH, "registry authentication: " + text)


def credentials_error(rule: String) -> OciError:
    """`Error::Credentials`."""
    return OciError(OciErrorKind.CREDENTIALS, "registry credentials: " + rule)


def too_large_error(what: String, limit: UInt64) -> OciError:
    """`Error::TooLarge`."""
    var e = OciError(
        OciErrorKind.TOO_LARGE,
        what + " is larger than " + String(limit) + " bytes",
    )
    e.limit = limit
    return e^


def manifest_digest_error(pinned: String, actual: String) -> OciError:
    """`Error::ManifestDigest`."""
    return OciError(
        OciErrorKind.MANIFEST_DIGEST,
        "the manifest hashes to " + actual + ", not the pinned " + pinned,
    )


def index_error(pinned: String) -> OciError:
    """`Error::Index`."""
    return OciError(
        OciErrorKind.INDEX,
        pinned + " names an image index; pin the manifest of one platform",
    )


def artifact_type_error(want: String, have: Optional[String]) -> OciError:
    """`Error::ArtifactType`; `have` is clipped here."""
    var shown_have = String("None")
    var clipped = Optional[String]()
    if have:
        var c = clip(have.value())
        shown_have = "Some(" + debug_quoted(c) + ")"
        clipped = c^
    var e = OciError(
        OciErrorKind.ARTIFACT_TYPE,
        "the manifest has artifact type " + shown_have + ", not " + want,
    )
    e.have_artifact_type = clipped^
    return e^


def unsupported_error(text: String) -> OciError:
    """`Error::Unsupported`."""
    return OciError(OciErrorKind.UNSUPPORTED, text)


def malformed_error(text: String) -> OciError:
    """`Error::Malformed`."""
    return OciError(OciErrorKind.MALFORMED, text)


def blob_digest_error(digest: String, actual: String) -> OciError:
    """`Error::BlobDigest`."""
    return OciError(
        OciErrorKind.BLOB_DIGEST,
        "the blob " + digest + " hashes to " + actual,
    )


def blob_size_error(digest: String, declared: UInt64, got: UInt64) -> OciError:
    """`Error::BlobSize`."""
    var e = OciError(
        OciErrorKind.BLOB_SIZE,
        "the blob " + digest + " is " + String(got) + " bytes, the manifest says " + String(declared),
    )
    e.declared = declared
    e.got = got
    return e^


def platform_error(want: String, have: String) -> OciError:
    """`Error::Platform`."""
    return OciError(
        OciErrorKind.PLATFORM,
        "the artifact is for " + have + ", not " + want,
    )


def sink_error(why: String) -> OciError:
    """`Error::Sink`."""
    return OciError(OciErrorKind.SINK, "writing the blob: " + why)


def tag_error(text: String) -> OciError:
    """`Error::Tag` for the tag text `text`."""
    return OciError(
        OciErrorKind.TAG,
        shown(text)
        + " is not a tag: ASCII letters, digits, `_`, `.` and `-`, not starting with `.` or `-`, at most 128 characters",
    )


def tag_held_error(tag: String, held: String, wanted: String) -> OciError:
    """`Error::TagHeld`."""
    return OciError(
        OciErrorKind.TAG_HELD,
        "the tag " + tag + " names " + held + ", not " + wanted
        + ": a tag is never moved to another manifest; publish under a new tag",
    )


def upload_error(url: String, why: String) -> OciError:
    """`Error::Upload` for the request to `url`."""
    return OciError(OciErrorKind.UPLOAD, url_shown(url) + ": " + why)


def layout_error(fault: Int, path: String, text: String) -> OciError:
    """`Error::Layout` of `fault`: `image layout: ` and the fault's text."""
    var e = OciError(OciErrorKind.LAYOUT, "image layout: " + text)
    e.fault = fault
    e.path = path.copy()
    return e^
