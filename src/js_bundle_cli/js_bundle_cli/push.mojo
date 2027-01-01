# =============================================================================
# push.mojo: `push`: a bundle in a layout, put into a registry under a tag.
#
# The port of crates/js-bundle-cli/src/push.rs. The bundle is read as `inspect` reads it (`load`: the manifest against
# its digest and the bundle kind, the config under the format's rules), then published by `Repository.publish`: the
# tag's manifest is looked up first, so a tag that names this manifest already is left as it is (`unchanged`), one
# that names another is refused and never moved, and otherwise every blob is uploaded and the manifest put under the
# tag (`pushed`). Only the repository `--to` names is on the client's allow-list.
#
# The registry's token realm is asked for a push token as `--user` with the password or token in `--password-file`
# (the realm on the registry's own host, over https, alone), or anonymously without them. No environment variable is
# read.
# =============================================================================

from js_oci import Allow, Credentials, Digest, Kind, Layout, Location, OciError, Policy, Published, Repository, Tag

from .command import PushArgs
from .error import BundleError
from .load import load_bundle
from .services import Output, Services, put


def _tag(text: String) raises BundleError -> Tag:
    try:
        return Tag.parse(text)
    except e:
        raise BundleError.plain(String(e))


def _location(name: String) raises BundleError -> Location:
    try:
        return Location.parse(name)
    except e:
        raise BundleError.plain(String(e))


def _allow(name: String) raises BundleError -> Allow:
    try:
        return Allow.parse(name)
    except e:
        raise BundleError.plain(String(e))


def _password_text[Sv: Services](services: Sv, path: String) raises BundleError -> String:
    """The text of the password file, the way `std::fs::read` and `String::from_utf8` word their failures."""
    try:
        return services.read_text(path)
    except e:
        var why = String(e)
        if why == "stream did not contain valid UTF-8":
            raise BundleError.password(path)
        raise BundleError.at_path(path, why)


def _credentials[Sv: Services](args: PushArgs, services: Sv) raises BundleError -> Optional[Credentials]:
    """The credentials `--user` and `--password-file` give, if they are given: the file's text with one trailing line
    end dropped."""
    if not args.user or not args.password_file:
        return None
    var text = _password_text(services, args.password_file.value())
    var password = text.copy()
    if password.endswith("\n"):
        var shorter = String(password[byte = 0 : password.byte_length() - 1])
        password = shorter^
    if password.endswith("\r"):
        var shorter = String(password[byte = 0 : password.byte_length() - 1])
        password = shorter^
    try:
        return Optional[Credentials](Credentials(args.user.value(), password))
    except e:
        raise BundleError.plain(String(e))


def _open_registry[
    Sv: Services
](mut services: Sv, authority: String, plain: Bool, allow: Allow) raises BundleError -> Sv.Transport:
    try:
        return services.open_registry(authority, plain, allow)
    except e:
        raise BundleError.plain(String(e))


def _publish[
    Sv: Services
](
    mut services: Sv,
    var policy: Policy,
    var location: Location,
    var transport: Sv.Transport,
    source: Layout,
    digest: Digest,
    tag: Tag,
) raises OciError -> Published:
    """Publishes the bundle over `transport` and gives the transport back to `services`, whatever the outcome."""
    var repository = Repository[Sv.Transport](policy^, location^, transport^)
    var published = Published.PUSHED
    var failure = Optional[OciError](None)
    try:
        published = repository.publish(source, digest, Kind.bundle(), tag)
    except e:
        failure = Optional[OciError](e^)
    services.release_registry(repository.transport)
    if failure:
        var error = failure.take()
        raise error^
    return published


def run_push[Sv: Services, O: Output](args: PushArgs, mut services: Sv, mut stdout: O) raises BundleError:
    """Publishes the bundle `args` names to the registry `--to` names and prints `pushed` or `unchanged` with the
    reference by digest."""
    var split = args.to.rfind(":").or_else(-1)
    if split < 0 or "/" in String(args.to[byte = split + 1 : args.to.byte_length()]):
        raise BundleError.target(args.to)
    var name = String(args.to[byte=0:split])
    var tag = _tag(String(args.to[byte = split + 1 : args.to.byte_length()]))
    var location = _location(name)
    var entry = _allow(name)
    if args.plain_http:
        entry = entry^.loopback().plain_http_loopback()
    var credentials = _credentials(args, services)
    if credentials:
        entry = entry^.with_credentials(credentials.take())
    var loaded = load_bundle(args.source)
    var allowed = List[Allow]()
    allowed.append(entry.copy())
    var transport = _open_registry(services, String(location.endpoint()), entry.is_plain_http(), entry)
    var digest = loaded.manifest.digest()
    var published = Published.PUSHED
    try:
        published = _publish(services, Policy(allowed^), location^, transport^, loaded.layout, digest, tag)
    except e:
        raise BundleError.plain(String(e))
    var word = "pushed" if published == Published.PUSHED else "unchanged"
    try:
        put(stdout, word + " " + name + ":" + tag.as_str() + "@" + digest.as_str() + "\n")
    except e:
        raise BundleError.plain(String(e))
