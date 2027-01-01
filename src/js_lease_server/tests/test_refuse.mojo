# =============================================================================
# test_refuse.mojo: what the program refuses by name (js_lease_server.refuse).
#
# Each refusal is held by its whole text (design 5.2): the flag or key that
# asks for a part the program does not serve, and the fixed reason. A
# configuration that asks for nothing unserved is accepted.
# =============================================================================

from std.testing import assert_equal

from js_config.program import configure
from js_config.refusal import StartupError

from js_lease_server.refuse import refuse_unserved, refuse_verb
from js_lease_server.testing import MemoryFiles, start_args

comptime NOT_SERVED = " is not served by this release yet; the Rust release of js-lease-server serves it"


def _refusal(extra: List[String], listen: String = "127.0.0.1:0") raises -> String:
    """The refusal of a start with `extra` flags, `accepted` when it starts."""
    var config = configure(start_args(extra, listen), String("0.1.0"), MemoryFiles())
    try:
        refuse_unserved(config)
    except refused:
        return String(refused)
    return String("accepted")


def test_a_start_that_asks_for_nothing_unserved_is_accepted() raises:
    """A start with a listen address, a ready and a metrics address is accepted."""
    var extra = List[String]()
    extra.append("--ready-listen")
    extra.append("127.0.0.1:0")
    extra.append("--metrics-listen")
    extra.append("127.0.0.1:0")
    assert_equal(_refusal(extra), "accepted")


def test_the_job_listener_is_refused_by_name() raises:
    """`--job-listen` is refused: the job service is not served."""
    var extra = List[String]()
    extra.append("--job-listen")
    extra.append("127.0.0.1:0")
    assert_equal(_refusal(extra), "--job-listen: the job service" + NOT_SERVED)


def test_tls_is_refused_by_name() raises:
    """`--tls-cert` with its key is refused: TLS is not served."""
    var extra = List[String]()
    extra.append("--tls-cert")
    extra.append("/p/cert")
    extra.append("--tls-key")
    extra.append("/p/key")
    assert_equal(_refusal(extra), "--tls-cert: TLS" + NOT_SERVED)


def test_a_store_is_refused_by_name() raises:
    """`--store` is refused: no store is opened."""
    var extra = List[String]()
    extra.append("--store")
    extra.append("/p/store")
    extra.append("--allow-sqlite-store")
    assert_equal(_refusal(extra), "--store: a store" + NOT_SERVED)


def test_an_ipv6_listen_address_is_refused_naming_its_flag() raises:
    """An IPv6 address of `--listen`, `--job-listen`, `--metrics-listen` or
    `--ready-listen` is refused by the flag that holds it."""
    assert_equal(_refusal(List[String](), "[::1]:0"), "--listen: an IPv6 listen address" + NOT_SERVED)
    var ready = List[String]()
    ready.append("--ready-listen")
    ready.append("[::1]:0")
    assert_equal(_refusal(ready), "--ready-listen: an IPv6 listen address" + NOT_SERVED)
    var metrics = List[String]()
    metrics.append("--metrics-listen")
    metrics.append("[::1]:0")
    assert_equal(_refusal(metrics), "--metrics-listen: an IPv6 listen address" + NOT_SERVED)


def test_the_job_store_verb_is_refused_before_any_flag() raises:
    """The verb `job-store` is refused by name whatever follows it."""
    var args = List[String]()
    args.append("job-store")
    args.append("--not-a-flag")
    var text = String()
    try:
        refuse_verb(args)
    except refused:
        text = String(refused)
    assert_equal(text, "job-store: the job-store cutover" + NOT_SERVED)
    var other = List[String]()
    other.append("--listen")
    refuse_verb(other)
    refuse_verb(List[String]())


def main() raises:
    test_a_start_that_asks_for_nothing_unserved_is_accepted()
    test_the_job_listener_is_refused_by_name()
    test_tls_is_refused_by_name()
    test_a_store_is_refused_by_name()
    test_an_ipv6_listen_address_is_refused_naming_its_flag()
    test_the_job_store_verb_is_refused_before_any_flag()
    print("test_refuse: PASS")
