# =============================================================================
# js_job_service/bearer.mojo -- the bearer check in front of the job service
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/auth.rs: one check of
# `Authorization: Bearer <token>` as a komira `http_server` middleware, in
# front of the HTTP/JSON gateway. The header is read with `caller.bearer` and
# the token compared with every client's by `caller.identify`; the middleware
# holds no comparison of its own. A request whose token is a client's goes on
# with that client's name and role in the request context's attributes
# (`client` and `role`), where `caller_of` reads them, so the name and the role
# come from the token and never from the request's body. A request whose header
# is missing, is not `Bearer <token>`, or names no client's token reaches no
# handler: it is answered 401 with an empty body (`content-length: 0`).
#
# Differences from the Rust code:
#
#   - The Rust layer answers a gRPC request `UNAUTHENTICATED` with an empty
#     message and any other request 401. This middleware is the HTTP/1.1
#     half: komira's h2 requests do not go through the middleware chain, so it
#     answers 401 for every request it sees; a gRPC request's check is
#     `js_job_service.grpc` (the same `bearer` and `identify`, on the
#     `authorization` metadata, answering UNAUTHENTICATED with an empty
#     message).
#   - The clients are the set the middleware was given: the reload of the
#     clients (`LiveClients`, the tick) is not ported.
# =============================================================================

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from http_core.codec.types import HttpRequest, HttpResponse
from http_server.middleware import Middleware, RequestContext

from js_config.clients import Clients, Role

from js_job_service.caller import Caller, bearer, identify

comptime CLIENT_ATTRIBUTE = "client"
"""The attribute of a request's context that holds the client's name."""

comptime ROLE_ATTRIBUTE = "role"
"""The attribute of a request's context that holds the client's role."""

comptime AUTHORIZATION = "authorization"
"""The request header the token is read from (the headers' keys are
lowercase)."""


struct Bearer(Middleware, Movable, Deinitable):
    """Admits the requests that present the token of one of the clients, with
    the client's name and role in the request context, and answers any other
    401."""

    var clients: Clients
    """The clients in force."""

    def __init__(out self, var clients: Clients):
        """The check that admits requests that present the token of one of
        `clients`."""
        self.clients = clients^

    def caller(self, req: HttpRequest) -> Optional[Caller]:
        """The client whose token `req` presents, as an `authorization` value
        `Bearer <token>`; none when it presents none, or another's."""
        var key = String(AUTHORIZATION)
        if key not in req.headers:
            return None
        var token = Optional[String]()
        try:
            token = bearer(req.headers[key])
        except:
            return None
        if not token:
            return None
        var text = token.take()
        return identify(self.clients, text.as_bytes())

    def before[
        RT: Runtime
    ](
        mut self,
        mut req: HttpRequest,
        mut ctx: RequestContext,
        mut reactor: Reactor[RT.Sink],
    ) raises -> Optional[HttpResponse]:
        """Puts the client's name and role in `ctx` and lets the request
        through; answers 401 with an empty body to a request that presents no
        client's token. The check does no I/O, so the serve round's `reactor`
        goes unused."""
        _ = reactor
        var who = self.caller(req)
        if who:
            ctx.attributes.set(String(CLIENT_ATTRIBUTE), who.value().name.copy())
            ctx.attributes.set(
                String(ROLE_ATTRIBUTE), String(who.value().role.name())
            )
            return Optional[HttpResponse]()
        var refused = HttpResponse(status=Int32(401))
        refused.headers[String("content-length")] = String("0")
        return Optional[HttpResponse](refused^)

    def after(
        mut self,
        ref req: HttpRequest,
        mut resp: HttpResponse,
        ref ctx: RequestContext,
    ) raises:
        """Leaves the response as it is."""
        pass


def caller_of(ctx: RequestContext) -> Optional[Caller]:
    """The caller the bearer check admitted: the client and the role it put in
    `ctx`; none for a request no check admitted (or one whose role is not one
    this build knows)."""
    var name = ctx.attributes.get(String(CLIENT_ATTRIBUTE))
    var role_text = ctx.attributes.get(String(ROLE_ATTRIBUTE))
    if not name or not role_text:
        return None
    var role = Role.named(role_text.value())
    if not role:
        return None
    return Optional[Caller](Caller(name.take(), role.value()))
