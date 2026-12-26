# js_elastic

The provider-neutral contract of jobscheduler's elastic capacity, in Mojo (`docs/design/mojo-jobscheduler.md`): the
port of the Rust crate `js-elastic`, one module for each Rust file. It holds the ids a scheduler and a provider
share, the offers a provider makes and how an offer fits a demand, the answers of a provider (`Acquired`,
`Released`, `Observed`), boot plans and secrets, the catalog cache and the cooldowns, the `CapacityProvider` trait and
the `ReadHandle` that can look and cannot buy. It is pure: it reads no clock, sleeps no time and opens no socket;
time enters as an `Instant`. A provider's fake is the package `js_elastic_fake`, and the cases every provider runs
are the package `js_elastic_conformance`.

The examples below are built and run as tests with the package.

## A host's name

A host's name is derived from the scheduler and the acquire. It starts with a prefix that only that scheduler's
hosts carry, `js-`, the first 12 hex digits of the SHA-256 of the scheduler's text, and `-`.

<!-- mojo-hidden from std.testing import assert_true, assert_equal -->
```mojo
from js_elastic import AcquireId, HostName, SchedulerId

var scheduler = SchedulerId.new("main")
var name = HostName.derive(scheduler, AcquireId.new("a1"))
var prefix = HostName.prefix(scheduler)
assert_true(name.as_str().startswith(prefix))
assert_equal(prefix.byte_length(), 3 + 12 + 1)
```

## When to fetch a catalog again

A cache that has never fetched is due. Nothing is read from it until a catalog has come whole.

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from js_elastic import CatalogCache, Instant

var cache = CatalogCache(60000)
assert_true(cache.refresh_due(Instant.from_millis(0)))
assert_true(cache.read(Instant.from_millis(0)).is_never())
assert_false(Bool(cache.fetched()))
```

## Awaiting a catalog

`block_on` polls a `CatalogFuture` until it is ready. A `ReadyCatalog` is a call that is already complete.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from async_api.token import CancellationToken
from js_elastic import Offer, ReadyCatalog, block_on

var offers = block_on(ReadyCatalog.offers(List[Offer]()), CancellationToken.never())
assert_equal(len(offers), 0)
```
