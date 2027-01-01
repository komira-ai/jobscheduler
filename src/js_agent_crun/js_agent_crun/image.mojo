# =============================================================================
# image.mojo: the image of a run as the runtime needs it: the reference pinned
# by its digest, where the store keeps the unpacked root and the config, and
# the part of the config a job runs by.
#
# The port of `pinned` of `crates/js-agent/src/crun/spec.rs`, `ImageConfig` and
# `ConfigError` of `crates/js-agent/src/image/config.rs`, `config_dir`
# (`crun/mod.rs`) and `image_root` (`crates/js-contain/src/image.rs`).
#
# Differences from the Rust:
# - The store is read and never written: an image whose unpacked root is not in
#   it is refused (`the image is not in the store`), where the Rust asks its
#   image source to pull it; the source, the image pins, the budget and the
#   eviction of an image with no config are the image step's.
# - The config is read with komira's `json`: a document that is not a config
#   is refused with the words of that parser where the Rust has serde's, and
#   the `rootfs.diff_ids` list is required to be a list, as in the Rust, but
#   its length (the layer count) is not kept.
# - The working directory is checked (`..` is refused) and not kept: the
#   Rust does not apply it either (`working_directory` stays empty).
# =============================================================================

from std.os.path import isdir

from js_contain import EnvVar, valid_utf8
from json import JsonValue, parse_json_value

comptime IMAGES_DIR: StaticString = "oci-images"
"""The directory of the store the unpacked images are in."""
comptime CONFIGS_DIR: StaticString = "oci-configs"
"""The directory of the store the image configs are kept in."""
comptime CONFIG_LIMIT_BYTES: Int = 256 * 1024
"""The most bytes of a kept config that are read."""
comptime DEFAULT_PATH: StaticString = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
"""The `PATH` of a container whose image gives none."""
comptime _SHA256: StaticString = "sha256:"


struct ImageError(Copyable, Movable, Writable):
    """Why an image cannot be used."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct PinnedImage(Copyable, Movable):
    """An image named by its content."""

    var reference: String
    """`<repository>@sha256:<hex>`: the tag dropped."""
    var digest: String
    """`sha256:<hex>`."""

    def __init__(out self, var reference: String, var digest: String):
        self.reference = reference^
        self.digest = digest^

    def hex(self) -> String:
        """The digest without its `sha256:`."""
        return hex_of(self.digest)


def hex_of(digest: String) -> String:
    """`digest` without a leading `sha256:`."""
    if digest.startswith(_SHA256):
        return String(digest[byte = _SHA256.byte_length() :])
    return digest.copy()


def _is_lower_hex(byte: UInt8) -> Bool:
    return (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)


def _last_at(text: String, want: UInt8) -> Int:
    """The byte index of the last `want` in `text`; -1 for none."""
    var bytes = text.as_bytes()
    var i = len(bytes)
    while i > 0:
        i -= 1
        if bytes[i] == want:
            return i
    return -1


def pinned(image: String) raises ImageError -> PinnedImage:
    """The image `image` as a pinned one: its digest is the text after the
    last `@`, `sha256:` and 64 lower-case hexadecimal digits; its tag is
    dropped (a `:` followed by a `/` is a registry's port and stays).

    Raises:
        `ImageError`: `image <image> is not pinned by a sha256 digest`.
    """
    var refused = ImageError("image " + image + " is not pinned by a sha256 digest")
    var at = _last_at(image, 64)
    if at < 0:
        raise refused^
    var digest = String(image[byte = at + 1 :])
    if not digest.startswith(_SHA256) or digest.byte_length() != _SHA256.byte_length() + 64:
        raise refused^
    var bytes = digest.as_bytes()
    for i in range(_SHA256.byte_length(), len(bytes)):
        if not _is_lower_hex(bytes[i]):
            raise refused^
    var name = String(image[byte=0:at])
    var colon = _last_at(name, 58)
    if colon >= 0:
        var tag = String(name[byte = colon + 1 :])
        if _last_at(tag, 47) < 0:
            var head = String(name[byte=0:colon])
            name = head^
    return PinnedImage(name + "@" + digest, digest^)


def image_root(scratch: String, digest: String) -> String:
    """The unpacked root of the image `digest` in the store of `scratch`:
    `<scratch>/oci-images/<hex>/rootfs`."""
    return scratch + "/" + String(IMAGES_DIR) + "/" + hex_of(digest) + "/rootfs"


def config_dir(scratch: String) -> String:
    """The directory the image configs are kept in, beside the store:
    `<scratch>/oci-configs`."""
    return scratch + "/" + String(CONFIGS_DIR)


def config_path(dir: String, digest: String) -> String:
    """The file the config of the image `digest` is kept in: `<hex>.json` in
    `dir`."""
    return dir + "/" + hex_of(digest) + ".json"


def has_image(scratch: String, digest: String) -> Bool:
    """Whether the unpacked root of the image is in the store."""
    return isdir(image_root(scratch, digest))


struct ImageConfig(Copyable, Movable):
    """The part of an image's config a job runs by."""

    var entrypoint: List[String]
    """The image's entrypoint."""
    var cmd: List[String]
    """The image's default arguments."""
    var env: List[EnvVar]
    """The image's environment, with a `PATH` when it gave none."""

    def __init__(
        out self,
        var entrypoint: List[String],
        var cmd: List[String],
        var env: List[EnvVar],
    ):
        self.entrypoint = entrypoint^
        self.cmd = cmd^
        self.env = env^

    def argv(self, args: List[String]) raises ImageError -> List[String]:
        """The command a run gets: the entrypoint, then `args` (or the image's
        `cmd` when `args` is empty).

        Raises:
            `ImageError`: there is no command at all.
        """
        var out = self.entrypoint.copy()
        if len(args) == 0:
            out.extend(self.cmd.copy())
        else:
            out.extend(args.copy())
        if len(out) == 0:
            raise ImageError("the image has no ENTRYPOINT or CMD and the run gives no command")
        return out^


def _has_nul(text: String) -> Bool:
    for byte in text.as_bytes():
        if byte == 0:
            return True
    return False


def _strings(doc: JsonValue, name: String) raises ImageError -> List[String]:
    """The list of strings that is the member `name` of the object `doc`;
    empty when it is not there or is null."""
    var out = List[String]()
    if not doc.has(name):
        return out^
    var why = String()
    try:
        var value = doc.get(name)
        if value.is_null():
            return out^
        if not value.is_array():
            why = name + " is not a list"
        else:
            for i in range(value.array_len()):
                var one = value.element_at(i)
                if not one.is_string():
                    why = name + " holds a value that is not a string"
                    break
                out.append(one.as_string())
    except e:
        why = String(e)
    if why.byte_length() > 0:
        raise ImageError("the image config is not a config: " + why)
    return out^


def _working_dir_is_escaping(dir: String) -> Bool:
    """Whether the path `dir` has a `..` part."""
    var part = String()
    var escaping = False
    for byte in dir.as_bytes():
        if byte == 47:
            if part == "..":
                escaping = True
            part = String()
        else:
            part += chr(Int(byte))
    if part == "..":
        escaping = True
    return escaping


def parse_config(text: String) raises ImageError -> ImageConfig:
    """The config a kept document gives: the entrypoint, the default
    arguments and the environment.

    Raises:
        `ImageError`: the text is not a config (`rootfs.diff_ids` is missing or
        is not a list among the ways), an `Env` entry is not
        `NAME=value`, a value holds a NUL byte, or the working directory has a
        `..` part.
    """
    var doc = JsonValue.null()
    try:
        doc = parse_json_value(text)
    except e:
        raise ImageError("the image config is not a config: " + String(e))
    if not doc.is_object():
        raise ImageError("the image config is not a config: the document is not an object")
    var process = JsonValue.empty_object()
    var why = String()
    try:
        if doc.has("config"):
            var held = doc.get("config")
            if held.is_object():
                process = held^
            elif not held.is_null():
                why = "config is not an object"
        if why.byte_length() == 0:
            if not doc.has("rootfs") or not doc.get("rootfs").is_object():
                why = "rootfs is missing"
            elif not doc.get("rootfs").has("diff_ids"):
                why = "rootfs has no diff_ids"
            elif not doc.get("rootfs").get("diff_ids").is_array():
                why = "rootfs.diff_ids is not a list"
    except e:
        why = String(e)
    if why.byte_length() > 0:
        raise ImageError("the image config is not a config: " + why)
    var entrypoint = _strings(process, "Entrypoint")
    var cmd = _strings(process, "Cmd")
    var entries = _strings(process, "Env")
    var working = String()
    if process.has("WorkingDir"):
        try:
            var value = process.get("WorkingDir")
            if value.is_string():
                working = value.as_string()
            elif not value.is_null():
                why = "WorkingDir is not a string"
        except e:
            why = String(e)
    if why.byte_length() > 0:
        raise ImageError("the image config is not a config: " + why)
    var nul = _has_nul(working)
    for i in range(len(entrypoint)):
        nul = nul or _has_nul(entrypoint[i])
    for i in range(len(cmd)):
        nul = nul or _has_nul(cmd[i])
    for i in range(len(entries)):
        nul = nul or _has_nul(entries[i])
    if nul:
        raise ImageError("the image config has a NUL byte in its Env, Entrypoint, Cmd or WorkingDir")
    var env = List[EnvVar]()
    var has_path = False
    for i in range(len(entries)):
        var bytes = entries[i].as_bytes()
        var eq = -1
        for j in range(len(bytes)):
            if bytes[j] == 61:
                eq = j
                break
        if eq < 0:
            raise ImageError("the image config has an Env entry that is not NAME=value")
        var name = String(entries[i][byte=0:eq])
        if name == "PATH":
            has_path = True
        env.append(EnvVar(name^, String(entries[i][byte = eq + 1 :])))
    if not has_path:
        env.append(EnvVar("PATH", String(DEFAULT_PATH)))
    if _working_dir_is_escaping(working):
        raise ImageError("the image config has a WorkingDir with a '..' part: " + _quoted(working))
    return ImageConfig(entrypoint^, cmd^, env^)


def _quoted(text: String) -> String:
    """`text` in double quotes, as Rust's `{:?}` writes a plain path."""
    return '"' + text + '"'


def kept_config(dir: String, digest: String) raises ImageError -> ImageConfig:
    """The config kept for the image `digest` in `dir` (`config_path`).

    Raises:
        `ImageError`: the file cannot be read, is over `CONFIG_LIMIT_BYTES` or
        is not UTF-8 text (`the config kept for the image cannot be read:
        <path>: <why>`), or
        `parse_config`'s.
    """
    var path = config_path(dir, digest)
    var text = String()
    var why = String()
    try:
        with open(path, "r") as f:
            var bytes = f.read_bytes()
            if len(bytes) > CONFIG_LIMIT_BYTES:
                why = "too big"
            elif not valid_utf8(bytes):
                why = "stream did not contain valid UTF-8"
            else:
                text = String(unsafe_from_utf8=Span(bytes))
    except e:
        why = String(e)
    if why.byte_length() > 0:
        raise ImageError("the config kept for the image cannot be read: " + path + ": " + why)
    return parse_config(text)
