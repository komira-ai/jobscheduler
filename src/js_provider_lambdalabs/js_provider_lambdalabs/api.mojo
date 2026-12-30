# =============================================================================
# api.mojo: the calls of the Lambda Cloud API this package makes.
#
# The port of `api.rs` of the Rust crate js-provider-lambdalabs: the two reads
# in the first trait, and in the second the read by id, the terminate, the
# launch, the firewall rulesets and the ssh keys. Mojo has no
# blanket impls: the second trait refines the first, so every client that can
# make the whole API can read, and a handle bound by the first can name no
# call that spends.
# =============================================================================

from .error import ApiError
from .model import FirewallRuleset, Instance, InstanceId, InstanceTypeOffer, LaunchRequest, SshKey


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
    """The calls of the API: the reads, a read by id, the launch, the terminate,
    the firewall rulesets and the ssh keys. A copy of a client is the same
    client."""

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

    def launch(self, request: LaunchRequest) raises ApiError -> List[InstanceId]:
        """Launches one instance: the ids the API says it started. A lost answer
        is an error even though the instance may exist, so the caller lists
        before it asks again. The call checks nothing about what it launches."""
        ...

    def list_firewall_rulesets(self) raises ApiError -> List[FirewallRuleset]:
        """Every firewall ruleset of the account, in the order the API gave."""
        ...

    def create_firewall_ruleset(self, region: String, name: String) raises ApiError -> FirewallRuleset:
        """Creates a ruleset named `name` in `region` with no rules, so that it
        lets nothing in. A ruleset of that name in that region already is an
        error of the API (409)."""
        ...

    def list_ssh_keys(self) raises ApiError -> List[SshKey]:
        """Every ssh key of the account, in the order the API gave."""
        ...

    def create_ssh_key(self, name: String) raises ApiError -> SshKey:
        """Has the API make a key pair named `name`, and keeps neither half: the
        private half the API returns is not read."""
        ...
