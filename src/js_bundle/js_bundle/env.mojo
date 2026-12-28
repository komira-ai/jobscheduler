# =============================================================================
# env.mojo: which environment names a bundle or a job may set (format section
# 1.3). The reserved list is `js_types.env`'s, the same one the agent's wire
# check reads. The port of crates/js-bundle/src/env.rs.
# =============================================================================

from js_types.env import MAX_ENV_NAME_LEN, env_name_reserved

from .error import EnvNameError


def check_env_name(name: String) raises EnvNameError:
    """Checks an environment name a bundle rule or a job sets:
    `[A-Za-z_][A-Za-z0-9_]*`, at most `MAX_ENV_NAME_LEN` bytes, and not
    reserved (`js_types.env.env_name_reserved`)."""
    var bytes = name.as_bytes()
    var ok = len(bytes) > 0
    for i in range(len(bytes)):
        var b = bytes[i]
        var letter = (b >= UInt8(ord("a")) and b <= UInt8(ord("z"))) or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        if not (letter or b == UInt8(ord("_")) or (digit and i > 0)):
            ok = False
            break
    if not ok:
        raise EnvNameError.malformed()
    if len(bytes) > MAX_ENV_NAME_LEN:
        raise EnvNameError.too_long(MAX_ENV_NAME_LEN)
    if env_name_reserved(name):
        raise EnvNameError.forbidden()
