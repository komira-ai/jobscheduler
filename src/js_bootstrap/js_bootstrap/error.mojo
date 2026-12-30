# =============================================================================
# error.mojo: why a plan cannot be rendered.
#
# The port of `RenderError` of crates/js-lease-server/src/bootstrap/mod.rs. No
# variant holds a secret; a slot is named. A struct with one constructor per
# variant: `slot` is the field of the slot variants and of `BadValue`, `count`
# that of `TooManySteps`, `size` and `limit` those of `PayloadTooLarge`, and
# `count` and `size` the slots' and the secrets' lengths of `UnequalLists`.
# `UnequalLists` has no Rust counterpart: Rust's secrets are built from pairs,
# and `BootSecrets.new` takes two lists.
# =============================================================================

# The most steps a plan may hold, the provider's and the network mode's together.
comptime MAX_STEPS: Int = 64

# The most bytes one secret may have.
comptime MAX_SECRET_BYTES: Int = 4096


struct RenderError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a plan cannot be rendered. `String(e)` is the message of the Rust
    error."""

    var _tag: UInt8
    # The slot named, or the field whose value holds a control character.
    var slot: String
    # The number of steps of `TooManySteps`, or of slots of `UnequalLists`.
    var count: Int
    # The payload's size of `PayloadTooLarge`, or the number of secrets of
    # `UnequalLists`.
    var size: Int
    # The provider's limit of `PayloadTooLarge`.
    var limit: Int

    def __init__(out self, tag: UInt8, var slot: String, count: Int, size: Int, limit: Int):
        self._tag = tag
        self.slot = slot^
        self.count = count
        self.size = size
        self.limit = limit

    @staticmethod
    def MissingSlot(var slot: String) -> Self:
        """A step names a slot that no secret fills."""
        return Self(0, slot^, 0, 0, 0)

    @staticmethod
    def UnusedSlot(var slot: String) -> Self:
        """A secret fills a slot that no step names."""
        return Self(1, slot^, 0, 0, 0)

    @staticmethod
    def DuplicateSlot(var slot: String) -> Self:
        """Two secrets fill one slot."""
        return Self(2, slot^, 0, 0, 0)

    @staticmethod
    def BadSecret(var slot: String) -> Self:
        """A secret is empty, has a NUL, or is over `MAX_SECRET_BYTES`."""
        return Self(3, slot^, 0, 0, 0)

    @staticmethod
    def TooManySteps(count: Int) -> Self:
        """The plan has more steps than `MAX_STEPS`."""
        return Self(4, String(""), count, 0, 0)

    @staticmethod
    def EmptyRun() -> Self:
        """A `Run` step has no program."""
        return Self(5, String(""), 0, 0, 0)

    @staticmethod
    def BadValue(var field: String) -> Self:
        """A value of the plan has a control character, which a line of the
        script cannot hold; `field` names it."""
        return Self(6, field^, 0, 0, 0)

    @staticmethod
    def PayloadTooLarge(size: Int, limit: Int) -> Self:
        """The rendered payload is over what the provider carries."""
        return Self(7, String(""), 0, size, limit)

    @staticmethod
    def UnequalLists(slots: Int, secrets: Int) -> Self:
        """`BootSecrets.new` was given `slots` slots and `secrets` secrets, a
        number that differs."""
        return Self(8, String(""), slots, secrets, 0)

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal with the same values."""
        return (
            self._tag == other._tag
            and self.slot == other.slot
            and self.count == other.count
            and self.size == other.size
            and self.limit == other.limit
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the refusal."""
        if self._tag == 0:
            writer.write("no secret for the slot ", self.slot)
        elif self._tag == 1:
            writer.write("the slot ", self.slot, " is filled but no step names it")
        elif self._tag == 2:
            writer.write("the slot ", self.slot, " is filled twice")
        elif self._tag == 3:
            writer.write(
                "the secret for the slot ",
                self.slot,
                " must be 1 to ",
                MAX_SECRET_BYTES,
                " bytes with no NUL",
            )
        elif self._tag == 4:
            writer.write("a plan holds at most ", MAX_STEPS, " steps, not ", self.count)
        elif self._tag == 5:
            writer.write("a run step needs a program")
        elif self._tag == 6:
            writer.write("the ", self.slot, " must not hold a control character")
        elif self._tag == 7:
            writer.write(
                "the boot payload is ",
                self.size,
                " bytes and the provider carries at most ",
                self.limit,
            )
        else:
            writer.write(
                "the slots and the secrets must be lists of one length, not ",
                self.count,
                " and ",
                self.size,
            )
