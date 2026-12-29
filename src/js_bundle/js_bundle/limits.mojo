# =============================================================================
# limits.mojo: the numbers the config document and a run are held to.
#
# The public constants of crates/js-bundle/src/validate.rs and materialise.rs,
# in one file that imports nothing, so the template, the config and the
# validator can all name them. The private ones of validate.rs (`MAX_NAME`,
# `MAX_LICENSE`, `MAX_URL`, `MAX_TOOL`, `MAX_ENTRYPOINTS`, `SCHEMA`) are in
# validate.mojo.
# =============================================================================

# The longest config document read, in bytes (format section 1.1).
comptime MAX_CONFIG_BYTES: Int = 1 << 20
# The most layers (and so trees) a bundle has.
comptime MAX_LAYERS: Int = 32
# The most environment rules a config has.
comptime MAX_ENV_RULES: Int = 64
# The most values one environment rule has.
comptime MAX_VALUES_PER_RULE: Int = 64
# The longest placeholder string (an environment value, an argument), in bytes.
comptime MAX_VALUE_BYTES: Int = 4096
# The most bytes one layer may declare, and the most the layers declare together:
# 16 GiB, the same ceiling the registry client puts on a bundle.
comptime MAX_TOTAL_BYTES: UInt64 = 16 << 30
# The most entries one layer may declare.
comptime MAX_ENTRIES: UInt64 = 1 << 24
# The most bytes the materialised environment may hold: every name and value, with the
# `=` and the terminating NUL of each. 256 KiB keeps it far below the 1 MiB that macOS
# allows for arguments and environment together, so a program with arguments still
# starts; a larger environment is refused here, not by the kernel at exec.
comptime MAX_ENV_BYTES: Int = 256 * 1024
# The longest message of a `Json` config error, in bytes: what the parser echoes of the
# document (a key, a value) is escaped and cut to this.
comptime MAX_JSON_ERROR_BYTES: Int = 512
