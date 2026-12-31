"""The fake fails each read as scripted, and reads a page token it cannot use
as the first page."""

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.api import Method
from js_provider_gce.error import ApiError
from js_provider_gce.fake import FakeGce
from js_provider_gce.launch import Label, ListFilter
from js_provider_gce.model import Project, Region, Zone


def _project() raises -> Project:
    return Project.new("sample-project")


def _zones() raises -> List[Zone]:
    var out = List[Zone]()
    out.append(Zone.new("region-one-a"))
    return out^


def _fails(error: Optional[ApiError], want: ApiError) raises:
    assert_true(Bool(error))
    assert_true(error.value() == want)


def _accelerators(fake: FakeGce, project: Project, zones: List[Zone]) -> Optional[ApiError]:
    try:
        _ = fake.accelerator_types(project, zones)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _prices(fake: FakeGce, region: Region) -> Optional[ApiError]:
    try:
        _ = fake.prices(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _quotas(fake: FakeGce, project: Project, region: Region) -> Optional[ApiError]:
    try:
        _ = fake.region_quotas(project, region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_scripted_failure_of_each_catalog_read_is_raised_once() raises:
    var fake = FakeGce()
    var region = Zone.new("region-one-a").region()
    var project = _project()
    var zones = _zones()
    fake.fail_next(Method.AcceleratorTypes, ApiError.Timeout())
    _fails(_accelerators(fake, project, zones), ApiError.Timeout())
    assert_false(Bool(_accelerators(fake, project, zones)))
    fake.fail_next(Method.Prices, ApiError.Timeout())
    _fails(_prices(fake, region), ApiError.Timeout())
    assert_false(Bool(_prices(fake, region)))
    fake.fail_next(Method.RegionQuotas, ApiError.Timeout())
    _fails(_quotas(fake, project, region), ApiError.Timeout())
    assert_false(Bool(_quotas(fake, project, region)))


def test_a_page_token_with_no_digits_or_too_many_is_the_first_page() raises:
    var fake = FakeGce()
    var tokens: List[String] = ["page-", "page-99999999999999999999999"]
    for token in tokens:
        var page = fake.list_instances(
            ListFilter(project=_project(), labels=List[Label](), page_token=Optional[String](token))
        )
        assert_equal(len(page.items), 0, token)


def main() raises:
    test_a_scripted_failure_of_each_catalog_read_is_raised_once()
    test_a_page_token_with_no_digits_or_too_many_is_the_first_page()
    print("test_fake_edges: PASS")
