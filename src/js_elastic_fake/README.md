# js_elastic_fake

The in-memory provider the scaler and server tests use, in Mojo (`docs/design/mojo-jobscheduler.md`): the port of the
Rust crate `js-elastic-fake`, one module for each Rust file. `ElasticFake` is a `js_elastic.CapacityProvider` over
memory that keeps its own bill, at the granularity of the provider it stands for (`Billing`), from a `FakeClock` the
test moves. Steps (`Step`) script what clouds do to each call: a refusal, a lost answer that may have landed, a 429.
Nothing here reads the system clock, sleeps, opens a socket or names a real cloud. Its tests run the provider
conformance suite of the package `js_elastic_conformance` on it.

The examples below are built and run as tests with the package.

## A clock the test moves

Copies of a clock share one time.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_elastic_fake import FakeClock

var clock = FakeClock(1000)
var same = clock.copy()
same.advance(500)
assert_equal(clock.now_ms(), 1500)
```

## What a provider bills

Lambda bills every started minute, and at least one.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_elastic_fake import Billing

assert_equal(Billing.Lambda.billed_ms(1), 60000)
assert_equal(Billing.Lambda.billed_ms(60001), 120000)
```
