# =============================================================================
# paths.mojo: the few things the hook asks of a path that Rust's `Path` gives
# by component: the parent, whether one path lies inside another, whether two
# are the same.
#
# Ports what the Rust hook takes from `std::path::Path` (`parent`,
# `starts_with`, `==`, `is_absolute`). A path is compared by its components:
# empty components and `.` are not components, as in Rust, so `/a//b/` and
# `/a/b` are one path. Nothing here touches the file system.
# =============================================================================


def components(path: String) -> List[String]:
    """The components of `path`: what is between its slashes, without the
    empty ones and without `.`."""
    var out = List[String]()
    for part in path.split("/"):
        if part.byte_length() == 0 or part == ".":
            continue
        out.append(String(part))
    return out^


def is_absolute(path: String) -> Bool:
    """Whether `path` starts at the root."""
    return path.startswith("/")


def same_path(a: String, b: String) -> Bool:
    """Whether `a` and `b` are the same path, component by component."""
    var x = components(a)
    var y = components(b)
    if len(x) != len(y) or is_absolute(a) != is_absolute(b):
        return False
    for i in range(len(x)):
        if x[i] != y[i]:
            return False
    return True


def starts_with(path: String, base: String) -> Bool:
    """Whether `path` is `base` or lies inside it, by components (`/ab` does not
    start with `/a`)."""
    var x = components(path)
    var y = components(base)
    if is_absolute(path) != is_absolute(base) or len(y) > len(x):
        return False
    for i in range(len(y)):
        if x[i] != y[i]:
            return False
    return True


def parent(path: String) -> Optional[String]:
    """The directory `path` is directly in, as a path of its components, or
    nothing for the root and for a path of no component."""
    var x = components(path)
    if len(x) == 0:
        return None
    var out = String()
    for i in range(len(x) - 1):
        out += "/" + x[i]
    if len(x) == 1 and not is_absolute(path):
        return Optional[String](String(""))
    if out.byte_length() == 0:
        return Optional[String](String("/"))
    if not is_absolute(path):
        var relative = String(out[byte=1:])
        return Optional[String](relative^)
    return Optional[String](out^)


def same_optional(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether `a` and `b` are both none, or both some and the same path."""
    if a and b:
        return same_path(a.value(), b.value())
    return not a and not b
