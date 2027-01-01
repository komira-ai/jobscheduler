# =============================================================================
# reading.mojo: how the answers of the cloud are read: an XML answer into a
# tree whose names are local names, and the helpers that take a text or a
# number out of it by path, with the package's words for what is wrong.
#
# The port of `http/xml.rs` of the Rust crate js-provider-ec2 over komira's
# `xml` package. A path is names joined by `/`, each the first child of the one
# before; a list is a node whose `item` children are its elements.
# =============================================================================

from xml import XmlNode, parse_xml

from .error import ApiError


def unreadable(what: String) -> ApiError:
    """The error of an answer that is not what the documentation says, in the
    package's words."""
    return ApiError.Unreadable(what)


def utf8_of(bytes: List[UInt8]) -> Optional[String]:
    """`bytes` as text, none when they are not UTF-8."""
    try:
        return Optional[String](String(from_utf8=Span(bytes)))
    except:
        return Optional[String]()


def parse_document(bytes: List[UInt8]) raises ApiError -> XmlNode:
    """The root element of the document `bytes`. Raises `Unreadable` when the
    bytes are not UTF-8, not well-formed XML, hold a reference to an entity
    that is not defined, or hold no complete root element."""
    var text = utf8_of(bytes)
    if not text:
        raise unreadable("the answer is not UTF-8 text")
    try:
        return parse_xml(text.value())
    except:
        raise unreadable("the answer is not well-formed XML")


def _text_in(ref node: XmlNode, parts: List[String], depth: Int) -> Optional[String]:
    var i = node.child_index(parts[depth])
    if i < 0:
        return Optional[String]()
    if depth + 1 == len(parts):
        return Optional[String](node.children[i].trimmed_text())
    return _text_in(node.children[i], parts, depth + 1)


def text_at(ref node: XmlNode, path: String) -> Optional[String]:
    """The trimmed text of the element at `path`, when there is one."""
    var parts = List[String]()
    for part in path.split("/"):
        parts.append(String(part))
    return _text_in(node, parts, 0)


def _copy_in(ref node: XmlNode, parts: List[String], depth: Int) -> Optional[XmlNode]:
    var i = node.child_index(parts[depth])
    if i < 0:
        return Optional[XmlNode]()
    if depth + 1 == len(parts):
        return Optional[XmlNode](node.children[i].copy())
    return _copy_in(node.children[i], parts, depth + 1)


def at(ref node: XmlNode, path: String) -> Optional[XmlNode]:
    """A copy of the element at `path`, when there is one."""
    var parts = List[String]()
    for part in path.split("/"):
        parts.append(String(part))
    return _copy_in(node, parts, 0)


def items(ref node: XmlNode, list: String) -> List[XmlNode]:
    """Copies of the `item` elements of the list at `list`; none when the list
    is missing."""
    var out = List[XmlNode]()
    var found = at(node, list)
    if not found:
        return out^
    for i in found.value().children_named("item"):
        out.append(found.value().children[i].copy())
    return out^


def find_text(ref node: XmlNode, name: String) -> Optional[String]:
    """The trimmed text of the first element named `name` at any depth below
    `node`, in document order."""
    for i in range(len(node.children)):
        if node.children[i].local == name:
            return Optional[String](node.children[i].trimmed_text())
        var below = find_text(node.children[i], name)
        if below:
            return below
    return Optional[String]()


def required(ref node: XmlNode, path: String) raises ApiError -> String:
    """The text of the element at `path`. Raises `Unreadable` when the element
    is missing or empty."""
    var text = text_at(node, path)
    if not text or text.value().byte_length() == 0:
        raise unreadable(path + " is missing")
    return text.take()


def _number(text: String, max: UInt64) -> Optional[UInt64]:
    """The unsigned number `text` spells (digits, one leading `+` allowed) when
    it is at most `max`."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == 0x2B:
        at = 1
    if at >= len(bytes):
        return Optional[UInt64]()
    var n: UInt64 = 0
    while at < len(bytes):
        var b = bytes[at]
        if b < 0x30 or b > 0x39:
            return Optional[UInt64]()
        var digit = UInt64(b - 0x30)
        if n > (max - digit) // 10:
            return Optional[UInt64]()
        n = n * 10 + digit
        at += 1
    return Optional[UInt64](n)


def number(ref node: XmlNode, path: String, max: UInt64) raises ApiError -> UInt64:
    """The number the element at `path` holds, at most `max`. Raises
    `Unreadable` when the element is missing or not a number."""
    var found = _number(required(node, path), max)
    if not found:
        raise unreadable(path + " is not a number")
    return found.value()
