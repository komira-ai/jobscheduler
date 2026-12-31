# =============================================================================
# http_api.mojo: the real client of the port: `HttpEc2` makes each call of
# `Ec2Api` as one signed HTTPS request (or one walk over the pages of one list)
# over a transport, and reads the answer into the package's own records.
#
# The port of `http.rs` of the Rust crate js-provider-ec2. A success is read
# into the records of `model.mojo` and `launch.mojo`; a field the documentation
# says is there and is not makes the call `ApiError.Unreadable`. A failure is
# told by the cloud's error code and nothing else (see `exchange.mojo`), and a
# call is never retried. No text of this module holds a key, a session token or
# a signature; the text of a client is its region.
#
# `RealEc2` is the client over the real transport and the system clock, made by
# `connect`. The transport sends a request to an `http` address over plain
# sockets (the instance metadata service, and the address a test gives) and to
# an `https` address over TLS with the bundled public roots, reads at most 32
# MiB of an answer, and bounds each call by the limit `connect` was given.
#
# What differs from the Rust crate: the transport is komira's `http_client`
# instead of `ureq`, a client built with an address of its own sends every
# request there (for a test), and the limit bounds the wait for the head of the
# answer, as komira's client bounds it.
# =============================================================================

from aws_core import AwsClock, AwsConnectorTransport, AwsEndpoint, AwsHttpTransport, CredentialHttpRequest, HttpResult, SystemAwsClock
from http_client import (
    HttpClientConfig,
    KernelSchemeConnector,
    OUTBOUND_CEILING_NONE,
    kernel_plain_scheme_connector,
    kernel_tls_scheme_connector,
    outbound_budget_us,
)
from http_core.tls import tls_init

from .api import Ec2Api, PurchaseKind
from .catalog_calls import read_capacity_blocks, read_instance_types, read_spot_prices, read_zone_offerings
from .credential import Credentials
from .error import ApiError, SettingsError
from .exchange import EC2_API_VERSION, Exchange
from .launch import BlockPurchase, CapacityReservation, DescribeFilter, Instance, InstanceId, RunRequest, Tag
from .launch_calls import launch, purchase_block, read_instances, read_reservations, terminate
from .model import BlockOffering, InstanceTypeInfo, Region, TypePrice, VcpuQuota, ZoneOffering, ZonePrice
from .pricing import read_on_demand_prices, read_vcpu_quota
from .quota import QuotaFamily

# The most of an answer that is read.
comptime _ANSWER_LIMIT: Int = 32 * 1024 * 1024


struct HttpEc2[X: AwsHttpTransport, K: AwsClock & Movable & Deinitable](Ec2Api, Copyable, Movable, Writable):
    """The cloud's client over a transport `X` and a wall clock `K` (read only
    to sign, and to date a role credential). A copy shares the transport, the
    clock and the credential cache. Written as `HttpEc2(region: <code>)`."""

    var _exchange: Exchange[Self.X, Self.K]
    var _limit_ns: UInt64

    def __init__(out self, var exchange: Exchange[Self.X, Self.K], limit_ns: UInt64):
        self._exchange = exchange^
        self._limit_ns = limit_ns

    @staticmethod
    def new(var region: Region, var credentials: Credentials, var transport: Self.X, var clock: Self.K) -> Self:
        """A client for `region`, signing with `credentials` and talking over
        `transport`. `clock` is the time of every signature and of the expiry
        of a role credential. The launch calls go to `region`; a catalog call
        goes to the region it is given. The limit is zero: the transport bounds
        its calls itself (or not)."""
        return Self(Exchange[Self.X, Self.K](region^, credentials^, Optional[AwsEndpoint](), transport^, clock^), 0)

    @staticmethod
    def at(
        var region: Region,
        var credentials: Credentials,
        var base: AwsEndpoint,
        var transport: Self.X,
        var clock: Self.K,
        limit_ns: UInt64,
    ) -> Self:
        """A client that sends every request to the address `base` and not to
        the cloud's endpoints, and carries the limit its transport was built
        with."""
        return Self(
            Exchange[Self.X, Self.K](region^, credentials^, Optional[AwsEndpoint](base^), transport^, clock^), limit_ns
        )

    def limit_ns(self) -> UInt64:
        """The most one call may take, in nanoseconds; zero for a client whose
        transport was given to it."""
        return self._limit_ns

    def write_to(self, mut writer: Some[Writer]):
        """Writes the client's region and nothing else."""
        writer.write("HttpEc2(region: ", self._exchange.region, ")")

    def instance_types(self, region: Region) raises ApiError -> List[InstanceTypeInfo]:
        """`DescribeInstanceTypes`, every page."""
        return read_instance_types(self._exchange, region)

    def zone_offerings(self, region: Region) raises ApiError -> List[ZoneOffering]:
        """`DescribeInstanceTypeOfferings` by availability zone, every page."""
        return read_zone_offerings(self._exchange, region)

    def on_demand_prices(self, region: Region) raises ApiError -> List[TypePrice]:
        """`GetProducts`, every page."""
        return read_on_demand_prices(self._exchange, region)

    def spot_prices(self, region: Region) raises ApiError -> List[ZonePrice]:
        """`DescribeSpotPriceHistory` from now, every page."""
        return read_spot_prices(self._exchange, region)

    def vcpu_quota(
        self, region: Region, family: QuotaFamily, purchase: PurchaseKind
    ) raises ApiError -> Optional[VcpuQuota]:
        """`GetServiceQuota` of `family` for `purchase`."""
        return read_vcpu_quota(self._exchange, region, family, purchase)

    def capacity_block_offerings(self, region: Region, hours: UInt32) raises ApiError -> List[BlockOffering]:
        """`DescribeCapacityBlockOfferings` for blocks of `hours`, every page."""
        return read_capacity_blocks(self._exchange, region, hours)

    def run_instances(self, request: RunRequest) raises ApiError -> List[InstanceId]:
        """`RunInstances` for one instance."""
        return launch(self._exchange, request)

    def describe_instances(self, filter: DescribeFilter) raises ApiError -> List[Instance]:
        """`DescribeInstances`, every page."""
        return read_instances(self._exchange, filter)

    def terminate_instances(self, ids: List[InstanceId]) raises ApiError:
        """`TerminateInstances`."""
        terminate(self._exchange, ids)

    def purchase_capacity_block(self, request: BlockPurchase) raises ApiError -> CapacityReservation:
        """`PurchaseCapacityBlock`."""
        return purchase_block(self._exchange, request)

    def capacity_reservations(self, tags: List[Tag]) raises ApiError -> List[CapacityReservation]:
        """`DescribeCapacityReservations`, every page."""
        return read_reservations(self._exchange, tags)


struct RealTransport(AwsHttpTransport, Movable, Deinitable):
    """The transport of the real client: a request to an `https` address goes
    over TLS and any other over a plain socket."""

    var _plain: AwsConnectorTransport[KernelSchemeConnector]
    var _tls: AwsConnectorTransport[KernelSchemeConnector]

    def __init__(out self, limit_ns: UInt64) raises:
        tls_init()
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = _ANSWER_LIMIT
        config.request_timeout_us = outbound_budget_us(Int(limit_ns // 1000), OUTBOUND_CEILING_NONE)
        self._plain = AwsConnectorTransport[KernelSchemeConnector](config, kernel_plain_scheme_connector())
        self._tls = AwsConnectorTransport[KernelSchemeConnector](config, kernel_tls_scheme_connector())

    def send(mut self, req: CredentialHttpRequest) raises -> HttpResult:
        """Sends `req` and returns the answer; raises with a text that starts
        `HttpError[<kind>]` when none arrives."""
        if req.scheme == "https":
            return self._tls.send(req)
        return self._plain.send(req)


comptime RealEc2 = HttpEc2[RealTransport, SystemAwsClock]
"""The client over the real transport and the system clock."""


def connect(
    var region: Region, var credentials: Credentials, base_url: Optional[String], limit_ns: UInt64
) raises SettingsError -> RealEc2:
    """The client of the cloud for `region`, signing with `credentials`, whose
    requests go to `base_url` (a plain `http://host:port` address, for a test)
    when there is one and to `https://ec2.<region>.amazonaws.com/` when not;
    every call is bound by `limit_ns`. Raises `SettingsError.Endpoint` when the
    address is not one or the transport cannot be made."""
    var base = Optional[AwsEndpoint]()
    if base_url:
        try:
            base = Optional[AwsEndpoint](AwsEndpoint.parse(base_url.value(), "the address of the cloud"))
        except:
            raise SettingsError.Endpoint("the address of the cloud is not scheme://host[:port]")
    var transport: RealTransport
    try:
        transport = RealTransport(limit_ns)
    except:
        raise SettingsError.Endpoint("the transport to the cloud cannot be made")
    if base:
        return RealEc2.at(region^, credentials^, base.take(), transport^, SystemAwsClock(), limit_ns)
    return RealEc2(
        Exchange[RealTransport, SystemAwsClock](region^, credentials^, Optional[AwsEndpoint](), transport^, SystemAwsClock()),
        limit_ns,
    )
