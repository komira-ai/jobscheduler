# =============================================================================
# _plist_out.mojo: the writer of the enrollment profile's XML property list.
#
# The Rust crate writes the profile with the `plist` crate; komira's `write_plist_xml` refuses integers, which the profile
# holds, so the package writes the one shape it needs: a document of dictionaries, arrays, strings, integers and
# booleans, one TAB per level, the keys in the order they were written, the five XML characters escaped as the Rust
# writer escapes them (`&amp; &lt; &gt; &quot; &apos;`), the document ending `</plist>` and a newline.
#
# A string that holds a control character is refused (an XML 1.0 document cannot carry it), as a `ProfileError.write`.
# Not part of the public API.
# =============================================================================

from ._text import _hex_of, is_control
from .profile_error import ProfileError


def _escape(text: String) raises ProfileError -> String:
    """`text` for the inside of an XML element, or the refusal of a control character."""
    var out = String()
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if is_control(cp):
            raise ProfileError.write("a string holds a control character (U+" + _hex_of(cp) + ")")
        if cp == 38:
            out += "&amp;"
        elif cp == 60:
            out += "&lt;"
        elif cp == 62:
            out += "&gt;"
        elif cp == 34:
            out += "&quot;"
        elif cp == 39:
            out += "&apos;"
        else:
            out += String(c)
    return out^


struct PlistOut(Movable):
    """A property list being written."""

    var text: String
    """What has been written."""
    var _depth: Int

    def __init__(out self):
        self.text = String(
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            '<plist version="1.0">\n'
        )
        self._depth = 0

    def _line(mut self, text: String):
        for _ in range(self._depth):
            self.text += "\t"
        self.text += text
        self.text += "\n"

    def open_dict(mut self):
        """Start a dictionary."""
        self._line("<dict>")
        self._depth += 1

    def close_dict(mut self):
        """End the dictionary."""
        self._depth -= 1
        self._line("</dict>")

    def open_array(mut self):
        """Start an array."""
        self._line("<array>")
        self._depth += 1

    def close_array(mut self):
        """End the array."""
        self._depth -= 1
        self._line("</array>")

    def key(mut self, name: String) raises ProfileError:
        """Write the key `name` of a dictionary."""
        self._line("<key>" + _escape(name) + "</key>")

    def string(mut self, value: String) raises ProfileError:
        """Write a string."""
        self._line("<string>" + _escape(value) + "</string>")

    def integer(mut self, value: Int):
        """Write an integer."""
        self._line("<integer>" + String(value) + "</integer>")

    def boolean(mut self, value: Bool):
        """Write a boolean."""
        if value:
            self._line("<true/>")
        else:
            self._line("<false/>")

    def finish(mut self) -> String:
        """The document, closed."""
        self.text += "</plist>\n"
        return self.text
