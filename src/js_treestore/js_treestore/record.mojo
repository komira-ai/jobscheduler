# =============================================================================
# record.mojo: the record beside a sealed tree: what it is and which extractor
# made it.
#
# The port of crates/js-treestore/src/record.rs. `trees/<hex>.sealed` is a
# JSON object with the members `diff_id`, `blob`, `extractor_version` and
# `bytes`, in that order, written compact as `serde_json::to_vec` writes it.
# It is read strictly as `deny_unknown_fields` reads it: every member present
# once, no other member, each of its type.
#
# Differences from the Rust code: the types are `String` for the text members,
# `UInt32` and `UInt64` for the numbers. A file that is not there, does not
# parse or names another tree reads as `None`, as in Rust. A record that holds a
# byte above 0x7f also reads as `None`: the store writes only ASCII, and the
# text of komira's JSON reader is a `String`, which must be valid UTF-8.
# =============================================================================

from json import JsonValue, parse_json_value, refuse_duplicate_keys


@fieldwise_init
struct Record(Copyable, Equatable, Movable):
    """`trees/<hex>.sealed`."""

    var diff_id: String
    """The tree's diff id, `sha256:<hex>`."""
    var blob: String
    """The digest of the blob the tree came from."""
    var extractor_version: UInt32
    """The extractor version that made the tree."""
    var bytes: UInt64
    """The bytes the tree takes."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.diff_id == other.diff_id
            and self.blob == other.blob
            and self.extractor_version == other.extractor_version
            and self.bytes == other.bytes
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_bytes(self) -> List[UInt8]:
        """The record as the Rust store writes it: compact JSON, members in
        field order."""
        var text = String("{\"diff_id\":")
        text += JsonValue.from_string(self.diff_id).serialize()
        text += ",\"blob\":" + JsonValue.from_string(self.blob).serialize()
        text += ",\"extractor_version\":" + String(self.extractor_version)
        text += ",\"bytes\":" + String(self.bytes) + "}"
        var out = List[UInt8]()
        out.extend(Span(text.as_bytes()))
        return out^

    @staticmethod
    def parse(bytes: List[UInt8]) -> Optional[Record]:
        """The record the bytes hold, or `None` when they are not exactly a
        record: not JSON, not an object, a member missing, repeated or
        unknown, or a member of another type or out of range."""
        for b in bytes:
            if b >= UInt8(0x80):
                return None
        try:
            var text = String(unsafe_from_utf8=Span(bytes))
            var doc = parse_json_value(text)
            refuse_duplicate_keys(doc)
            if not doc.is_object() or doc.num_members() != 4:
                return None
            for name in ["diff_id", "blob", "extractor_version", "bytes"]:
                if not doc.has(String(name)):
                    return None
            var diff_id = doc.get("diff_id")
            var blob = doc.get("blob")
            var version = doc.get("extractor_version")
            var size = doc.get("bytes")
            if not (diff_id.is_string() and blob.is_string()):
                return None
            if not (version.is_integral_number() and size.is_integral_number()):
                return None
            var v = version.as_uint64()
            if v > UInt64(UInt32.MAX):
                return None
            return Record(
                diff_id.as_string(), blob.as_string(), UInt32(v), size.as_uint64()
            )
        except:
            return None

    @staticmethod
    def read(path: String, diff_id: String) -> Optional[Record]:
        """The record at `path`, when it is there, parses and names
        `diff_id`."""
        try:
            with open(path, "r") as file:
                var bytes = file.read_bytes()
                var record = Record.parse(bytes)
                if record and record.value().diff_id == diff_id:
                    return record^
                return None
        except:
            return None
