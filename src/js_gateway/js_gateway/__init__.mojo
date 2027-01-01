"""The REST-and-JSON gateway of the job service, in Mojo (docs/design/mojo-jobscheduler.md,
step J28): the port of crates/js-api-gateway.

The modules: `gateway` (`Gateway`, the `http_server` dispatcher over a `JobService`),
`serve` (the router: template matching, the body limit, the call and its JSON
response), `input` and `check` (a call's request message from the path, the query
and the body, and the field to blame when it does not decode), `text` (percent
decoding and the job id grammar), `jsonx` (members in key order, exact integers),
`answer` (the error table, `Answer` and `answer_of`), `table` (the route and
message tables the generated modules fill), `rpc` (`RpcCalls`, a call by route),
and the two generated modules `routes` (the routes, the schema and the decoding
probe) and `calls` (`ServiceCalls`, the calls over a `JobService`). Import from the
modules."""

from .answer import Answer, answer_of
from .gateway import Gateway
from .rpc import RpcCalls
from .serve import BODY_LIMIT
from .table import FieldInfo, FieldKind, FieldShape, MessageInfo, Route, Schema
