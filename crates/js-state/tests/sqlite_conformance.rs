//! The SQLite store against the conformance suite, one test per clause.

mod common;

use common::SqliteBackend;
use js_state::conformance::{
    c1_linearizable_cas, c2_atomic_txn, c3_monotonic_counter, c4_store_clock_expiry, c5_feed_trim,
    c5_ordered_feed, c5_prefix_edges, c6_durable_ack, c7_group_commit, c8_bounded_range_scan,
    get_many_reads_each_live_key_once_in_key_order,
};

#[test]
fn c1_compare_and_set_is_linearizable() {
    c1_linearizable_cas(&SqliteBackend::new("c1"));
}

#[test]
fn c2_transactions_are_atomic() {
    c2_atomic_txn(&SqliteBackend::new("c2"));
}

#[test]
fn c3_counters_are_monotonic() {
    c3_monotonic_counter(&SqliteBackend::new("c3"));
}

#[test]
fn c4_expiry_follows_the_store_clock() {
    c4_store_clock_expiry(&SqliteBackend::new("c4"));
}

#[test]
fn c5_the_feed_resumes_without_skipping() {
    c5_ordered_feed(&SqliteBackend::new("c5"));
}

#[test]
fn c5_a_prefix_scan_returns_the_keys_under_it_at_the_byte_order_edges() {
    c5_prefix_edges(&SqliteBackend::new("c5prefix"));
}

#[test]
fn c5_the_feed_trims_and_refuses_a_stale_cursor() {
    c5_feed_trim(&SqliteBackend::new("c5trim"));
}

#[test]
fn c6_acknowledged_writes_survive_a_restart() {
    c6_durable_ack(&SqliteBackend::new("c6"));
}

#[test]
fn c7_a_burst_is_one_group() {
    c7_group_commit(&SqliteBackend::new("c7"));
}

#[test]
fn c8_a_range_scan_is_bounded_and_resumes() {
    c8_bounded_range_scan(&SqliteBackend::new("c8"));
}

#[test]
fn a_stamped_transaction_is_built_from_the_store_clock() {
    js_state::conformance::a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built(
        &SqliteBackend::new("stamped"),
    );
}

#[test]
fn a_batched_get_reads_each_live_key_once_in_key_order() {
    get_many_reads_each_live_key_once_in_key_order(&SqliteBackend::new("get_many"));
}
