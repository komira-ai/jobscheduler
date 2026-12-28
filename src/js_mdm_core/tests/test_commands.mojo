# =============================================================================
# test_commands.mojo: the arguments the host layer passes to the tools.
#
# Ports the tests of crates/js-mdm-core/tests/commands.rs, in its order:
# the_scep_ca_is_created_with_the_configured_subject and
# the_dep_certificate_request_carries_the_configured_name. The file is `config.example`,
# which BUCK stages as `golden/config.example`.
# =============================================================================

from std.testing import assert_equal

from js_mdm_core import MdmConfig, dep_cert_request_path, scep_ca_init_args
from js_mdm_core.testing import config, with_


def test_the_scep_ca_is_created_with_the_configured_subject() raises:
    var want: List[String] = [
        "ca",
        "-init",
        "-depot",
        "/var/lib/js-mdm/scep/depot",
        "-years",
        "10",
        "-common_name",
        "Example MDM SCEP CA",
        "-organization",
        "Example",
        "-organizational_unit",
        "js-mdm",
    ]
    var got = scep_ca_init_args(config())
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    var text = (
        with_("MDM_SCEP_CA_CN", "Site CA")
        .replace("MDM_SCEP_CA_OU=js-mdm", "MDM_SCEP_CA_OU=Site Unit")
        .replace("MDM_SCEP_CA_YEARS=10", "MDM_SCEP_CA_YEARS=3")
        .replace("MDM_ORG=Example", "MDM_ORG=Site Org")
    )
    var args = scep_ca_init_args(MdmConfig.parse(text))
    assert_equal(args[5], "3")
    assert_equal(args[7], "Site CA")
    assert_equal(args[9], "Site Org")
    assert_equal(args[11], "Site Unit")


def test_the_dep_certificate_request_carries_the_configured_name() raises:
    assert_equal(dep_cert_request_path(config()), "/v1/tokenpki/example?cn=js-mdm&validity_days=7")
    var text = (
        with_("MDM_DEP_CERT_CN", "site.cert")
        .replace("MDM_DEP_CERT_DAYS=7", "MDM_DEP_CERT_DAYS=30")
        .replace("MDM_DEP_NAME=example", "MDM_DEP_NAME=site")
    )
    assert_equal(dep_cert_request_path(MdmConfig.parse(text)), "/v1/tokenpki/site?cn=site.cert&validity_days=30")


def main() raises:
    test_the_scep_ca_is_created_with_the_configured_subject()
    test_the_dep_certificate_request_carries_the_configured_name()
    print("test_commands: PASS")
