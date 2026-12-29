# =============================================================================
# error.mojo: what a command can fail with: the text of each variant of the Rust `Error`
# (crates/js-bundle-cli/src/error.rs), which is what the person at the terminal reads after `js-bundle: `.
#
# The Rust enum wraps the errors of the layers below (`#[error(transparent)]`, or with a prefix); here each is made
# into its text when it is wrapped, so the variants that carry a source (`Tree`, `Config`, `Layer`) and the
# transparent ones (`plain`) are all a text. `{x:?}` of Rust is `debug_quoted`.
# =============================================================================

from js_types import debug_quoted


struct BundleError(Copyable, Movable, Writable):
    """Why a command failed. `String(error)` is what `js-bundle` prints after `js-bundle: `."""

    var text: String
    """The failure's text, without the program's name."""

    def __init__(out self, text: String):
        """An error that reads as `text`."""
        self.text = text.copy()

    @staticmethod
    def plain(text: String) -> Self:
        """A failure of a layer below, shown as it is (Rust's `#[error(transparent)]`)."""
        return Self(text)

    @staticmethod
    def duplicate(flag: String, key: String) -> Self:
        """A flag that takes `NAME=VALUE` names one name twice."""
        return Self(flag + " names " + debug_quoted(key) + " twice")

    @staticmethod
    def missing(flag: String, tree: String) -> Self:
        """A tree has no value for a flag every tree needs."""
        return Self("tree " + debug_quoted(tree) + " has no " + flag)

    @staticmethod
    def no_such_env(name: String) -> Self:
        """`--lock-env` names a variable no `--env` sets."""
        return Self("--lock-env " + debug_quoted(name) + " names no variable that --env sets")

    @staticmethod
    def tree(tree: String, rule: String) -> Self:
        """A directory is not a tree the format admits; `rule` is the first rule it breaks."""
        return Self("tree " + debug_quoted(tree) + ": " + rule)

    @staticmethod
    def config(rule: String) -> Self:
        """The config breaks a rule of the format."""
        return Self("config: " + rule)

    @staticmethod
    def annotation(key: String) -> Self:
        """An annotation whose key is not a reverse-domain key, whose value is empty, or that breaks a cap."""
        return Self(
            "annotation "
            + debug_quoted(key)
            + " needs a reverse-domain key of at most 256 bytes (dot-separated labels of lowercase letters, digits,"
            " '-' and '_') and a non-empty value of at most 4096 bytes, without control or bidirectional characters"
            " (or other invisible ones), and at most 64 annotations"
        )

    @staticmethod
    def no_such_tree(flag: String, key: String) -> Self:
        """A flag names a tree that no `--tree` flag does."""
        return Self(flag + " names " + debug_quoted(key) + ", which is no --tree")

    @staticmethod
    def target(to: String) -> Self:
        """`push --to` is not `REGISTRY/REPOSITORY:TAG`."""
        return Self("--to " + debug_quoted(to) + " is not REGISTRY/REPOSITORY:TAG")

    @staticmethod
    def password(path: String) -> Self:
        """`push --password-file` does not hold text."""
        return Self(path + ": the password file is not UTF-8 text")

    @staticmethod
    def not_regular(path: String) -> Self:
        """Something that must be a regular file is another kind of file."""
        return Self(path + " is not a regular file")

    @staticmethod
    def at_path(path: String, why: String) -> Self:
        """A file or directory could not be read or made; `why` is what the system said."""
        return Self(path + ": " + why)

    @staticmethod
    def json(why: String) -> Self:
        """A JSON document could not be read."""
        return Self("JSON: " + why)

    @staticmethod
    def ambiguous(count: Int) -> Self:
        """The layout lists other than one manifest and no digest was given."""
        return Self("the layout lists " + String(count) + " manifests; name one with --digest")

    @staticmethod
    def layer_count(manifest: Int, config: Int) -> Self:
        """The manifest and the config disagree on how many layers there are."""
        return Self(
            "the manifest has " + String(manifest) + " layers and the config describes " + String(config)
        )

    @staticmethod
    def layer_type() -> Self:
        """A layer of a type no bundle layer has (a guard: the manifest check refuses these first)."""
        return Self("a layer is of a media type no bundle layer has")

    @staticmethod
    def layer(index: Int, tree: String, rule: String) -> Self:
        """A layer is not the tree its config entry says; `rule` is the first rule it breaks."""
        return Self("layer " + String(index) + " (tree " + debug_quoted(tree) + "): " + rule)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text."""
        writer.write(self.text)
