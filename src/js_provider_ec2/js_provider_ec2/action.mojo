# =============================================================================
# action.mojo: the calls of the cloud's API this provider makes, by the name
# the cloud gives each. It sits apart from api.mojo so that error.mojo, which
# names the action of a failed call, and api.mojo, which names the errors of a
# call, do not import each other.
# =============================================================================


@fieldwise_init
struct Action(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """One call of the API, as the cloud names it."""

    var _v: Int

    @staticmethod
    def DescribeInstanceTypes() -> Self:
        """`DescribeInstanceTypes`."""
        return Self(0)

    @staticmethod
    def DescribeInstanceTypeOfferings() -> Self:
        """`DescribeInstanceTypeOfferings`."""
        return Self(1)

    @staticmethod
    def GetProducts() -> Self:
        """`GetProducts` of the Pricing API."""
        return Self(2)

    @staticmethod
    def DescribeSpotPriceHistory() -> Self:
        """`DescribeSpotPriceHistory`."""
        return Self(3)

    @staticmethod
    def GetServiceQuota() -> Self:
        """`GetServiceQuota` of Service Quotas."""
        return Self(4)

    @staticmethod
    def DescribeCapacityBlockOfferings() -> Self:
        """`DescribeCapacityBlockOfferings`."""
        return Self(5)

    @staticmethod
    def RunInstances() -> Self:
        """`RunInstances`."""
        return Self(6)

    @staticmethod
    def DescribeInstances() -> Self:
        """`DescribeInstances`."""
        return Self(7)

    @staticmethod
    def TerminateInstances() -> Self:
        """`TerminateInstances`."""
        return Self(8)

    @staticmethod
    def PurchaseCapacityBlock() -> Self:
        """`PurchaseCapacityBlock`."""
        return Self(9)

    @staticmethod
    def DescribeCapacityReservations() -> Self:
        """`DescribeCapacityReservations`."""
        return Self(10)

    def name(self) -> String:
        """The name the cloud gives the call."""
        var names: List[String] = [
            "DescribeInstanceTypes",
            "DescribeInstanceTypeOfferings",
            "GetProducts",
            "DescribeSpotPriceHistory",
            "GetServiceQuota",
            "DescribeCapacityBlockOfferings",
            "RunInstances",
            "DescribeInstances",
            "TerminateInstances",
            "PurchaseCapacityBlock",
            "DescribeCapacityReservations",
        ]
        return names[self._v]

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the call."""
        writer.write(self.name())
