# =============================================================================
# rpc.mojo: the seam between the gateway and the job service: a call by route.
#
# The Rust crate generates `call`, a function over the service's generated
# trait (`JobService`), which decodes the request message into the method's
# request type, calls the method and encodes the response
# (crates/js-api-gateway/src/gateway.rs). In Mojo that function is the struct
# `ServiceCalls` of the generated calls.mojo, over the service struct of
# `js_job_service`; this trait is what the gateway needs of it, so that the
# gateway's own tests call it with a service that records what it is asked and
# answers what it is told to.
# =============================================================================

from js_job_service.caller import Caller
from js_job_service.status import CallStatus


trait RpcCalls(Movable, Deinitable):
    """The methods of the job service, called by name with their messages as
    proto3 JSON text."""

    def call(
        mut self, caller: Optional[Caller], rpc: String, request: String
    ) raises CallStatus -> String:
        """Calls the method `rpc` (such as `GetJob`) as `caller`, with the
        request message `request`, and answers its response message as proto3
        JSON text. Raises the status the method answers; UNIMPLEMENTED for a
        name that is no method's."""
        ...
