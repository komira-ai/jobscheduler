# =============================================================================
# api.mojo: the calls of the Lambda Cloud API this package makes.
#
# The port of the part of `api.rs` of the Rust crate js-provider-lambdalabs that
# the watcher uses: the two reads, and with them the read by id and the
# terminate. The other five calls (launch, the firewall rulesets, the ssh
# keys) are added with the provider, step J30, to the second trait. Mojo has no
# blanket impls: the second trait refines the first, so every client that can
# make the whole API can read, and a handle bound by the first can name no
# call that spends.
# =============================================================================

from .error import ApiError
from .model import Instance, InstanceId, InstanceTypeOffer


trait LambdaRead(Movable, Deinitable):
    """The two reads of the account, all that a caller that must be unable to
    spend needs."""

    def read_instances(self) raises ApiError -> List[Instance]:
        """Every instance of the account (a list that carries a page token is
        `ApiError.Incomplete`, never a short list)."""
        ...

    def read_instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """The instance types, ordered by name."""
        ...


trait LambdaApi(LambdaRead):
    """The calls of the API: the reads, a read by id and the terminate. A copy
    of a client is the same client."""

    def instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """`GET /instance-types`, ordered by name."""
        ...

    def list_instances(self) raises ApiError -> List[Instance]:
        """`GET /instances`: every instance of the account."""
        ...

    def get_instance(self, id: InstanceId) raises ApiError -> Instance:
        """`GET /instances/{id}`. The answer is for `id`: a client that
        terminates what it read is sure of it."""
        ...

    def terminate(self, id: InstanceId) raises ApiError -> List[InstanceId]:
        """`POST /instance-operations/terminate` of one instance: the ids the
        answer lists. An empty list is a success that terminated nothing."""
        ...
