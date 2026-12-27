# =============================================================================
# test_model.mojo: the small value types and the error text.
#
# The port of crates/js-provider-lambdalabs/tests/offline/model.rs (the two
# tests) and of the code table and spelling tests of
# crates/js-provider-lambdalabs/tests/http/errors.rs
# (the_error_codes_spell_themselves_as_lambda_does, and the kept-text part of
# a_code_that_is_not_known_is_kept_as_printable_text_and_shortened), with the
# helpers of `InstanceTypeOffer` and `Architecture` that the fixture tests read.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostRef

from js_provider_lambdalabs import (
    ApiError,
    Architecture,
    ErrorCode,
    InstanceId,
    InstanceTypeOffer,
    InvalidInstanceId,
    Region,
    cut,
    plain,
)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _id_refused(text: String) -> Optional[InvalidInstanceId]:
    try:
        _ = InstanceId.new(text)
    except e:
        return Optional[InvalidInstanceId](e^)
    return Optional[InvalidInstanceId]()


def test_an_instance_id_is_a_path_safe_token() raises:
    """An id of 1 to 64 letters, digits, `-` and `_` is taken and reads back
    as it was given; anything else, an empty text, a space, a slash, dots, a
    percent escape, a query mark or 65 characters, is refused with the
    sentence that names the rule."""
    var good: List[String] = ["a", "A1_-z", _rep("a", 64)]
    for text in good:
        var id = InstanceId.new(text)
        assert_equal(id.as_str(), text)
        assert_equal(String(id), text)
    var bad: List[String] = ["", "a b", "a/b", "..", "a%2fb", "a?b", _rep("a", 65), "é"]
    for text in bad:
        var refused = _id_refused(text)
        assert_true(Bool(refused), text)
        assert_equal(String(refused.value()), "an instance id is 1 to 64 letters, digits, '-' or '_'")


def test_an_instance_id_is_the_schedulers_reference_and_orders_by_text() raises:
    """The scheduler's reference to an instance is its id's text; ids compare
    by text."""
    var id = InstanceId.new("fake0001")
    assert_equal(id.host_ref(), HostRef("fake0001"))
    assert_true(InstanceId.new("a") == InstanceId.new("a"))
    assert_true(InstanceId.new("a") != InstanceId.new("b"))
    assert_true(InstanceId.new("a") < InstanceId.new("b"))


def test_errors_read_as_sentences_without_lambdas_own_text() raises:
    """Each error is one sentence that holds no text of the API's; only the
    documented 404 is absent."""
    var api = ApiError.Api(403, ErrorCode.AccountInactive(), Optional[String]("r1"))
    assert_equal(String(api), "the API answered 403 global/account-inactive")
    assert_false(api.is_absent())
    var limited = ApiError.RateLimited(Optional[Int](3), Optional[String]())
    assert_false(limited.is_absent())
    assert_equal(String(limited), "the API is rate limiting this client")
    assert_equal(String(ApiError.Transport("t")), "cannot talk to the API: t")
    assert_equal(String(ApiError.Malformed("m")), "the answer cannot be read: m")
    assert_equal(String(ApiError.Incomplete()), "the list answer is not complete: it carries a page token")
    var others = List[ApiError]()
    others.append(ApiError.Incomplete())
    others.append(ApiError.Transport(""))
    others.append(ApiError.Malformed(""))
    others.append(ApiError.Api(404, ErrorCode.NotFound(), Optional[String]()))
    others.append(ApiError.Api(500, ErrorCode.ObjectDoesNotExist(), Optional[String]()))
    for other in others:
        assert_false(other.is_absent(), String(other))
    assert_true(ApiError.Api(404, ErrorCode.ObjectDoesNotExist(), Optional[String]()).is_absent())


def test_errors_compare_by_every_field() raises:
    """Two errors are equal when their kind and every field are."""
    var a = ApiError.Api(400, ErrorCode.QuotaExceeded(), Optional[String]("x"))
    assert_true(a == ApiError.Api(400, ErrorCode.QuotaExceeded(), Optional[String]("x")))
    assert_true(a != ApiError.Api(401, ErrorCode.QuotaExceeded(), Optional[String]("x")))
    assert_true(a != ApiError.Api(400, ErrorCode.Forbidden(), Optional[String]("x")))
    assert_true(a != ApiError.Api(400, ErrorCode.QuotaExceeded(), Optional[String]()))
    var r = ApiError.RateLimited(Optional[Int](30), Optional[String]("q"))
    assert_true(r == ApiError.RateLimited(Optional[Int](30), Optional[String]("q")))
    assert_true(r != ApiError.RateLimited(Optional[Int](), Optional[String]("q")))
    assert_true(r != ApiError.RateLimited(Optional[Int](30), Optional[String]()))
    assert_true(ApiError.Transport("a") == ApiError.Transport("a"))
    assert_true(ApiError.Transport("a") != ApiError.Transport("b"))
    assert_true(ApiError.Transport("a") != ApiError.Malformed("a"))
    assert_true(ApiError.Incomplete() == ApiError.Incomplete())
    assert_true(ApiError.Incomplete() != r)


def test_the_error_codes_spell_themselves_as_lambda_does() raises:
    """Each documented code, a provider code and an unknown one read back as
    the text they were parsed from; `Unparsed` spells `unparsed`."""
    var all: List[String] = [
        "global/invalid-api-key",
        "global/forbidden",
        "global/account-inactive",
        "global/invalid-address",
        "global/object-does-not-exist",
        "global/not-found",
        "global/rate-limited",
        "global/internal-error",
        "global/invalid-parameters",
        "instance-operations/launch/insufficient-capacity",
        "global/quota-exceeded",
        "instance-operations/launch/file-system-in-wrong-region",
        "provider/internal-unavailable",
        "something/else",
    ]
    for text in all:
        var code = ErrorCode.parse(text)
        assert_equal(code.as_str(), text)
        assert_equal(String(code), text)
    assert_true(ErrorCode.parse("global/invalid-api-key") == ErrorCode.InvalidApiKey())
    assert_true(ErrorCode.parse("global/forbidden") == ErrorCode.Forbidden())
    assert_true(ErrorCode.parse("global/account-inactive") == ErrorCode.AccountInactive())
    assert_true(ErrorCode.parse("global/invalid-address") == ErrorCode.InvalidAddress())
    assert_true(ErrorCode.parse("global/object-does-not-exist") == ErrorCode.ObjectDoesNotExist())
    assert_true(ErrorCode.parse("global/not-found") == ErrorCode.NotFound())
    assert_true(ErrorCode.parse("global/rate-limited") == ErrorCode.RateLimited())
    assert_true(ErrorCode.parse("global/internal-error") == ErrorCode.InternalError())
    assert_true(ErrorCode.parse("global/invalid-parameters") == ErrorCode.InvalidParameters())
    assert_true(
        ErrorCode.parse("instance-operations/launch/insufficient-capacity") == ErrorCode.InsufficientCapacity()
    )
    assert_true(ErrorCode.parse("global/quota-exceeded") == ErrorCode.QuotaExceeded())
    assert_true(
        ErrorCode.parse("instance-operations/launch/file-system-in-wrong-region")
        == ErrorCode.FileSystemInWrongRegion()
    )
    assert_true(ErrorCode.parse("provider/internal-unavailable") == ErrorCode.Provider("provider/internal-unavailable"))
    assert_true(ErrorCode.parse("something/else") == ErrorCode.Other("something/else"))
    assert_true(ErrorCode.parse("provider/x") != ErrorCode.Other("provider/x"))
    assert_equal(ErrorCode.Unparsed().as_str(), "unparsed")
    assert_true(ErrorCode.Unparsed() != ErrorCode.Other("unparsed"))


def test_a_code_that_is_not_known_is_kept_as_printable_text_and_shortened() raises:
    """A code outside the table keeps its printable ASCII characters only and
    at most 80 of them, whether it is a provider code or not."""
    var long = _rep("x", 200)
    var other = ErrorCode.parse("weird/" + chr(7) + "code " + long)
    assert_true(other == ErrorCode.Other(other.as_str()))
    assert_true(other.as_str().startswith("weird/code"), other.as_str())
    assert_equal(other.as_str().byte_length(), 80)
    var provider = ErrorCode.parse("provider/" + chr(1) + "a b" + long)
    assert_true(provider == ErrorCode.Provider(provider.as_str()))
    assert_true(provider.as_str().startswith("provider/ab"), provider.as_str())
    assert_equal(provider.as_str().byte_length(), 80)


def test_plain_and_cut_shorten_text() raises:
    """`plain` keeps the printable ASCII characters up to a count; `cut` keeps
    the first characters of any text."""
    assert_equal(plain("a b" + chr(7) + "c", 10), "abc")
    assert_equal(plain("abcdef", 3), "abc")
    assert_equal(plain("", 3), "")
    assert_equal(cut("a b" + chr(7) + "c", 3), "a b")
    assert_equal(cut("abc", 10), "abc")
    assert_equal(cut("éèê", 2), "éè")


def _offer(regions: List[Region]) -> InstanceTypeOffer:
    return InstanceTypeOffer(
        name="t",
        description="",
        gpu_description="",
        price_cents_per_hour=UInt64(1),
        vcpus=1,
        memory_gib=1,
        storage_gib=1,
        gpus=1,
        architecture=Architecture.X86_64(),
        regions=regions.copy(),
    )


def test_an_offer_has_capacity_where_a_region_lists_it() raises:
    """An offer with a region has capacity and is available in exactly the
    regions it names."""
    var none = List[Region]()
    assert_false(_offer(none).has_capacity())
    assert_false(_offer(none).available_in("region-a"))
    var some = List[Region]()
    some.append(Region("region-b", "Place B"))
    some.append(Region("region-a", "Place A"))
    var offer = _offer(some)
    assert_true(offer.has_capacity())
    assert_true(offer.available_in("region-a"))
    assert_true(offer.available_in("region-b"))
    assert_false(offer.available_in("region-c"))


def test_architectures_compare_and_print() raises:
    """The two known architectures and an other one compare by their text."""
    assert_true(Architecture.X86_64() == Architecture.X86_64())
    assert_true(Architecture.X86_64() != Architecture.Arm64())
    assert_true(Architecture.Other("riscv") == Architecture.Other("riscv"))
    assert_true(Architecture.Other("riscv") != Architecture.Other("sparc"))
    assert_true(Architecture.Other("x86_64") != Architecture.X86_64())
    assert_equal(String(Architecture.X86_64()), "X86_64")
    assert_equal(String(Architecture.Arm64()), "Arm64")
    assert_equal(String(Architecture.Other("riscv")), 'Other("riscv")')


def main() raises:
    test_an_instance_id_is_a_path_safe_token()
    test_an_instance_id_is_the_schedulers_reference_and_orders_by_text()
    test_errors_read_as_sentences_without_lambdas_own_text()
    test_errors_compare_by_every_field()
    test_the_error_codes_spell_themselves_as_lambda_does()
    test_a_code_that_is_not_known_is_kept_as_printable_text_and_shortened()
    test_plain_and_cut_shorten_text()
    test_an_offer_has_capacity_where_a_region_lists_it()
    test_architectures_compare_and_print()
    print("test_model: PASS")
