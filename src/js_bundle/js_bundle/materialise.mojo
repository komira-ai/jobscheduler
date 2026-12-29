# =============================================================================
# materialise.mojo: resolving a validated config for one run (design section
# 5.1): where each tree is, what the environment and arguments are, which
# reads the profile grants.
#
# The port of crates/js-bundle/src/materialise.rs. The result is a function of
# the config, the store root and the inputs in `Inputs` and of nothing else:
# no file is read, so every host with the same store root resolves the same
# strings.
#
# What differs from the Rust crate: a path is a `String` (Rust's `Path` that is
# not UTF-8 cannot arise), the `BTreeMap`s are lists of `NamedPath` or
# `EnvPair` kept in key order where order is observable (`job_env` is walked
# in name order, `trees` and `entrypoints` come out in name order), and the
# join of `tree_path` is Rust's `Path::join`: no second `/` after a root that
# ends in one, no leading `/` for an empty root.
# =============================================================================

from ._text import code_at, decode_width, is_forbidden_code
from .config import BundleConfig, EnvOp, ReadGrantKind
from .env import check_env_name
from .error import ConfigError, EnvNameError, ExpandError, MaterialiseError
from .limits import MAX_ENV_BYTES
from .names import DiffId, TreeName
from .pairs import EnvPair, NamedPath
from .template import Template, check_components

# The directories searched after a bundle's own `PATH` entries when the config's
# `system_path` is true.
comptime SYSTEM_PATH: StaticString = "/usr/bin:/bin:/usr/sbin:/sbin"


def tree_path(store_root: String, diff_id: DiffId) -> String:
    """The directory of a tree in the store:
    `<store_root>/v1/objects/trees/<hex>`. A function of the store root and the
    diff id, so one bundle has one absolute path on every host that uses the
    same root."""
    var tail = String("v1/objects/trees/", diff_id.hex())
    if store_root.byte_length() == 0:
        return tail
    if store_root.as_bytes()[store_root.byte_length() - 1] == UInt8(ord("/")):
        return store_root + tail
    return store_root + "/" + tail


struct Inputs(Copyable, Movable):
    """What a run supplies."""

    var store_root: String
    """The store root: an absolute, normalised path."""
    var writable: List[NamedPath]
    """The writable clone of each of the config's `writable_trees`, and of no
    other tree. A placeholder for such a tree resolves to the clone."""
    var developer_dir: Optional[String]
    """The selected Xcode's developer directory, if the job selects one. It
    becomes `DEVELOPER_DIR` and is what `${developer_dir}` expands to."""
    var base_env: List[EnvPair]
    """The environment the agent set before the bundle's rules (`HOME`,
    `TMPDIR`, ...)."""
    var job_env: List[EnvPair]
    """The job's environment: applied last, may not name a locked or reserved
    variable. Names are walked in order of name."""
    var job_args: List[String]
    """The job's arguments, with placeholders."""

    def __init__(out self, store_root: String):
        self.store_root = store_root
        self.writable = List[NamedPath]()
        self.developer_dir = Optional[String](None)
        self.base_env = List[EnvPair]()
        self.job_env = List[EnvPair]()
        self.job_args = List[String]()


struct Materialised(Copyable, Equatable, Movable):
    """A bundle resolved for a run."""

    var trees: List[NamedPath]
    """Each tree's directory: the store directory, or the writable clone, in
    order of tree name."""
    var env: List[EnvPair]
    """The environment: the base, then the bundle's rules in order, then
    `DEVELOPER_DIR`, then the job's. A variable keeps the position of its
    first appearance."""
    var args: List[String]
    """The job's arguments with placeholders resolved."""
    var reads: List[ReadGrantKind]
    """The reads for the profile builder, in the config's order."""
    var entrypoints: List[NamedPath]
    """Each entrypoint's resolved path, in order of name."""

    def __init__(
        out self,
        var trees: List[NamedPath],
        var env: List[EnvPair],
        var args: List[String],
        var reads: List[ReadGrantKind],
        var entrypoints: List[NamedPath],
    ):
        self.trees = trees^
        self.env = env^
        self.args = args^
        self.reads = reads^
        self.entrypoints = entrypoints^

    def tree(self, name: String) -> String:
        """The directory of the tree `name`, or an empty text when no layer
        has that name."""
        for i in range(len(self.trees)):
            if self.trees[i].name == name:
                return self.trees[i].path
        return ""

    def entrypoint(self, name: String) -> String:
        """The resolved path of the entrypoint `name`, or an empty text when
        the bundle has none of that name."""
        for i in range(len(self.entrypoints)):
            if self.entrypoints[i].name == name:
                return self.entrypoints[i].path
        return ""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.trees == other.trees
            and self.env == other.env
            and self.args == other.args
            and self.reads == other.reads
            and self.entrypoints == other.entrypoints
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _clean(path: String) -> Optional[String]:
    """An absolute, normalised path, or None: not absolute, an empty, `.` or
    `..` component, a control character (as a `Template` refuses them) or a
    `:` (these paths are joined into `PATH`-like values with it)."""
    var bytes = path.as_bytes()
    if len(bytes) == 0 or bytes[0] != UInt8(ord("/")):
        return Optional[String](None)
    var i = 0
    while i < len(bytes):
        var width = decode_width(bytes[i])
        if i + width > len(bytes):
            width = 1
        var code = code_at(bytes, i, width)
        if is_forbidden_code(code) or code == UInt32(ord(":")):
            return Optional[String](None)
        i += width
    var bad = False
    try:
        check_components(bytes[1:])
    except:
        bad = True
    if bad:
        return Optional[String](None)
    return Optional[String](path)


def _clean_or(path: String) raises MaterialiseError -> String:
    var cleaned = _clean(path)
    if not cleaned:
        raise MaterialiseError.bad_path(path)
    return cleaned.value()


def _find(env: List[EnvPair], name: String) -> Int:
    for i in range(len(env)):
        if env[i].name == name:
            return i
    return -1


def _put(mut env: List[EnvPair], name: String, value: String):
    var at = _find(env, name)
    if at >= 0:
        env[at].value = value
    else:
        env.append(EnvPair(name, value))


def _apply(mut env: List[EnvPair], op: EnvOp, name: String, joined: String):
    var at = _find(env, name)
    var present = at >= 0 and env[at].value.byte_length() > 0
    if present:
        if op == EnvOp.Default:
            return
        if op == EnvOp.Prepend:
            _put(env, name, joined + ":" + env[at].value)
            return
        if op == EnvOp.Append:
            _put(env, name, env[at].value + ":" + joined)
            return
    _put(env, name, joined)


def _expand_one(
    what: String, text: String, trees: List[NamedPath], developer_dir: Optional[String]
) raises MaterialiseError -> String:
    var failure = Optional[ExpandError](None)
    var expanded = String("")
    var template = Optional[Template](None)
    try:
        template = Optional[Template](Template.parse(text))
    except e:
        failure = Optional[ExpandError](ExpandError.template(e.copy()))
    if template:
        try:
            expanded = template.value().expand(trees, developer_dir)
        except e:
            failure = Optional[ExpandError](e.copy())
    if failure:
        raise MaterialiseError.expand(what, failure.value())
    return expanded^


def _has_name(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _sorted_pairs(pairs: List[EnvPair]) -> List[EnvPair]:
    var out = pairs.copy()
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j].name < out[j - 1].name:
            var held = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = held^
            j -= 1
    return out^


def materialise(config: BundleConfig, inputs: Inputs) raises MaterialiseError -> Materialised:
    """Resolves `config` for a run.

    The config is validated first. Then, in order: the trees (the store
    directory of each, or the writable clone); the environment (the base, the
    rules in order, then `PATH` extended by `SYSTEM_PATH` when `system_path` is
    set, then `DEVELOPER_DIR` when a developer directory is given, then the
    job's variables); the job's arguments; the entrypoints. The environment is
    bounded by `MAX_ENV_BYTES`. A job variable that is reserved
    (`check_env_name`) or locked by a bundle rule is refused."""
    var invalid = Optional[ConfigError](None)
    try:
        config.validate()
    except e:
        invalid = Optional[ConfigError](e.copy())
    if invalid:
        raise MaterialiseError.config(invalid.value())
    var root = _clean_or(inputs.store_root)
    var developer_dir = Optional[String](None)
    if inputs.developer_dir:
        developer_dir = Optional[String](_clean_or(inputs.developer_dir.value()))

    var wanted = List[TreeName]()
    for i in range(len(config.writable_trees)):
        wanted.append(config.writable_trees[i].copy())
    var clones = inputs.writable.copy()
    for i in range(1, len(clones)):
        var j = i
        while j > 0 and clones[j].name < clones[j - 1].name:
            var held = clones[j].copy()
            clones[j] = clones[j - 1].copy()
            clones[j - 1] = held^
            j -= 1
    for i in range(len(clones)):
        var known = False
        for k in range(len(wanted)):
            if wanted[k].as_str() == clones[i].name:
                known = True
        if not known:
            raise MaterialiseError.unexpected_writable(TreeName(_checked=clones[i].name))
    var dirs = List[NamedPath]()
    var paths = List[NamedPath]()
    for i in range(len(config.layers)):
        ref layer = config.layers[i]
        var name = layer.tree.as_str()
        var path = String("")
        var cloned = False
        for k in range(len(clones)):
            if clones[k].name == name:
                path = clones[k].path
                cloned = True
        if not cloned:
            for k in range(len(wanted)):
                if wanted[k] == layer.tree:
                    raise MaterialiseError.missing_writable(layer.tree)
            path = tree_path(root, layer.diff_id)
        dirs.append(NamedPath(name, _clean_or(path)))
        paths.append(NamedPath(name, path))
    _sort_paths(dirs)
    _sort_paths(paths)

    var env = inputs.base_env.copy()
    var locked = List[String]()
    for i in range(len(config.env)):
        ref rule = config.env[i]
        var parts = String("")
        for k in range(len(rule.values)):
            if k > 0:
                parts += ":"
            parts += _expand_one("env " + rule.name, rule.values[k].as_str(), dirs, developer_dir)
        _apply(env, rule.op, rule.name, parts)
        if rule.locked:
            locked.append(rule.name)
    if config.system_path:
        _apply(env, EnvOp.Append, "PATH", String(SYSTEM_PATH))
    if developer_dir:
        _put(env, "DEVELOPER_DIR", developer_dir.value())
    var job_env = _sorted_pairs(inputs.job_env)
    for i in range(len(job_env)):
        var name = job_env[i].name
        var why = Optional[EnvNameError](None)
        try:
            check_env_name(name)
        except e:
            why = Optional[EnvNameError](e.copy())
        if why:
            raise MaterialiseError.job_env_name(name, why.value())
        if _has_name(locked, name):
            raise MaterialiseError.locked(name)
        _put(env, name, _expand_one("env " + name, job_env[i].value, dirs, developer_dir))

    var size = 0
    for i in range(len(env)):
        size += env[i].name.byte_length() + env[i].value.byte_length() + 2
    if size > MAX_ENV_BYTES:
        raise MaterialiseError.env_too_large(size, MAX_ENV_BYTES)

    var args = List[String]()
    for i in range(len(inputs.job_args)):
        args.append(_expand_one(String("arg ", i), inputs.job_args[i], dirs, developer_dir))
    var entrypoints = List[NamedPath]()
    for i in range(len(config.entrypoints)):
        ref entry = config.entrypoints[i]
        entrypoints.append(
            NamedPath(entry.name, _expand_one("entrypoint " + entry.name, entry.path.as_str(), dirs, developer_dir))
        )
    return Materialised(paths^, env^, args^, config.seatbelt.reads.copy(), entrypoints^)


def _sort_paths(mut list: List[NamedPath]):
    for i in range(1, len(list)):
        var j = i
        while j > 0 and list[j].name < list[j - 1].name:
            var held = list[j].copy()
            list[j] = list[j - 1].copy()
            list[j - 1] = held^
            j -= 1
