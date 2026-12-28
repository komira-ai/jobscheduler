# =============================================================================
# commands.mojo: the arguments the host layer passes to the tools, as pure functions of the settings.
#
# The port of crates/js-mdm-core/src/commands.rs.
# =============================================================================

from .config import MdmConfig


def scep_ca_init_args(c: MdmConfig) -> List[String]:
    """The arguments of `scepserver ca -init` that create the SCEP CA in `<MDM_STATE>/scep/depot`, after the binary's
    own path. The subject is the issuer of every Mac's MDM identity certificate; changing the CA later re-enrolls every
    Mac."""
    return [
        "ca",
        "-init",
        "-depot",
        c.state.as_str() + "/scep/depot",
        "-years",
        String(c.scep_ca.years),
        "-common_name",
        c.scep_ca.common_name,
        "-organization",
        c.org,
        "-organizational_unit",
        c.scep_ca.organizational_unit,
    ]


def dep_cert_request_path(c: MdmConfig) -> String:
    """The path (with its query) NanoDEP's API answers with the DEP token certificate:
    `GET /v1/tokenpki/<MDM_DEP_NAME>?cn=<MDM_DEP_CERT_CN>&validity_days=<MDM_DEP_CERT_DAYS>`."""
    return "/v1/tokenpki/" + c.dep_name + "?cn=" + c.dep_cert.common_name + "&validity_days=" + String(c.dep_cert.days)
