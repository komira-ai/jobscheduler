"""`js_provider_ec2`: the EC2 provider in Mojo (docs/design/mojo-jobscheduler.md, step J30).

This part holds the pure data of the provider: the errors and the cloud's error codes, the records of the cloud's answers,
the launch side's ids, states, tags and request, the ownership marks, prices in cents, the running-vCPU quota families, the
translation of GPU names, the `Ec2Api` port with its actions, the refusal table of a failed launch, the settings and the check
of a machine's signed identity. The catalog (an instance type as offers, selected by the settings) and the in-memory
account are the second part. The provider (`Ec2Provider`, the `CapacityProvider` over the `Ec2Api` port, with its launch
guard) and the `ec2` kind that builds one from a provider table are the third. The real client (`HttpEc2`: the keys it
signs with, the signed requests, the reading of the cloud's answers, and `connect`, which makes the client over the real
transport) is the fourth; `script` and `loopback` are the test support that runs it over a scripted transport and over a
socket on the loopback address."""

from .action import Action
from .api import Ec2Api, PurchaseKind
from .catalog import CatalogAnswer, CatalogNote, Ec2Catalog, Ec2CatalogSettings
from .config import ConfigError, Ec2Config, Images, Mode
from .credential import Credentials, EnvLookup, StaticKeys
from .error import ApiError, CallError, ErrorCode, SettingsError
from .fake import Call, FakeEc2
from .exchange import EC2_API_VERSION
from .gpu import GpuRow, Gpus, gpu_rows, pass_through, translate
from .http_api import HttpEc2, RealEc2, RealTransport, connect
from .identity import AwsIdentityVerifier, FakeIdentityVerifier, IdentityDocument, IdentityVerifier, aws_modulus
from .kind import API_TIMEOUT_NS, Built, Context, Refused, build, build_over
from .launch import (
    ACQUIRE_TAG,
    BLOCK_END_TAG,
    LABEL_PREFIX,
    NAME_TAG,
    SCHEDULER_TAG,
    BlockPurchase,
    CapacityReservation,
    CapacityReservationId,
    ClientToken,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    LaunchPurchase,
    ReservationState,
    RunRequest,
    Tag,
    UserData,
)
from .model import (
    ArchName,
    BlockOffering,
    GpuInfo,
    InstanceType,
    InstanceTypeInfo,
    Region,
    TypePrice,
    VcpuQuota,
    Zone,
    ZoneOffering,
    ZonePrice,
)
from .provider import PAYLOAD_LIMIT, PROVIDER_NAME, Ec2Provider
from .own import MAX_KEY, MAX_TAGS, MAX_VALUE, LabelError, Owner
from .pricing import QUOTAS_TARGET
from .price import TypeCents, ZoneCents, cents_from_decimal, hourly_share, on_demand, spot, upfront
from .quota import QuotaFamily, QuotaRow, quota_family, quota_rows
from .refusal import launch_answer
