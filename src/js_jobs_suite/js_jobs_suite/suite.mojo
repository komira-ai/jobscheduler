# =============================================================================
# suite.mojo: the job store suite, every check one after another.
#
# The port of `run_job_store_suite` of crates/js-jobs/src/suite/mod.rs, in
# Rust's order, followed by the callback checks (`callback_claims`,
# `callback_rows` and `callbacks`), which Rust's `job_store_tests!` macro runs
# as tests of their own and `run_job_store_suite` leaves out.
#
# Differences from the Rust code:
# - The checks of a Rust module that this port splits across files
#   (attempt_rows, attempts_run, callback_claims, claimed, dispatch, held,
#   idempotency, indexes, lifecycle, marks, nodes, placement, prepare,
#   retention) are imported from each of their files.
# - `memory_retry` is run through `run_memory_retry_checks`, as in Rust.
# - The names of the checks are in check_names.mojo (`check_names`).
# =============================================================================

from js_state_conformance import Backend

from .idempotency_a import (
    same_id_same_job_returns_the_existing_row,
    same_id_different_job_is_a_conflict,
    a_priority_only_difference_is_the_same_job,
    a_retry_by_another_client_keeps_the_first,
    the_same_job_is_found_by_value_not_by_bytes,
    a_concurrent_insert_answers_from_the_job_it_made,
    a_read_handed_to_the_insert_is_not_made_again,
)
from .idempotency_b import (
    minted_ids_do_not_repeat_across_instances,
    a_minted_id_collision_is_retried,
    minting_stops_at_its_budget,
)
from .placement_a import (
    placement_and_allocation_commit_together,
    a_failed_commit_changes_nothing,
    place_on_a_job_that_changed_is_stale,
    place_refuses_a_job_that_is_not_queued_or_still_booked,
)
from .failures import (
    a_failed_read_changes_nothing,
    opening_after_another_store_wrote_the_schema_reads_its_row,
)
from .placement_b import (
    a_requeued_job_gets_a_new_allocation,
    a_repeated_allocation_id_is_drawn_again,
    booked_on_sums_the_live_allocations_of_a_host,
    placement_books_the_jobs_host_ports,
)
from .hosts import (
    live_on_lists_the_live_allocations_of_one_host,
    rows_of_jobs_reads_each_job_as_its_gets_do,
    end_and_free_is_one_commit,
)
from .nodes_a import (
    two_servers_beating_one_host_at_once_apply_each_beat_once,
    a_beat_or_hello_that_loses_its_version_reads_the_row_again,
    a_beat_of_an_old_epoch_after_a_newer_hello_is_stale,
    a_beat_through_one_server_is_read_by_another,
)
from .guarded import (
    a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved,
    a_view_guarded_on_absence_writes_only_while_the_host_has_no_row,
    a_conflict_on_another_row_is_not_the_node_moving,
    a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving,
    a_guarded_view_shares_the_write_count_of_its_store,
    a_guarded_claimed_placement_honours_the_node_guard,
    settle_node_writes_at_the_version_and_keeps_the_other_fields,
)
from .unclean import the_unclean_hosts_follow_the_rows_between_calls
from .node_swap import a_beat_writes_the_claim_and_swap_size_it_decides
from .nodes_b import (
    a_hosts_orphans_are_kept_by_its_beats_and_hellos,
    each_hello_writes_its_own_agent_version,
    heard_at_is_the_store_clock_and_judges_live_nodes,
    a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field,
    forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing,
)
from .claimed_a import (
    a_claimed_placement_books_only_what_the_host_has_room_for,
    a_claimed_placement_refuses_a_host_placed_on_since_its_picture,
    a_whole_host_and_a_share_exclude_each_other_in_the_placement,
    a_job_another_writer_placed_is_not_placed_again,
)
from .claimed_b import (
    a_claimed_placement_moves_the_hosts_reservation_row,
    a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host,
    a_claimed_placement_deletes_the_marked_jobs_mark,
    a_claimed_placement_of_a_missing_job_is_stale,
    a_claimed_placement_calls_the_store_only_through_its_transaction,
    a_requeued_job_is_placed_again_over_its_freed_allocation,
    a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read,
)
from .duties import (
    a_duty_is_claimed_by_one_server_for_each_period,
    a_failed_claim_is_an_error_and_claims_nothing,
    a_duty_is_due_by_the_store_clock,
)
from .clock import (
    nothing_is_written_when_the_store_clock_cannot_be_read,
    every_time_is_the_store_clock_at_its_step,
    every_supported_end_is_stored_with_its_time_and_release,
)
from .races import (
    requeue_loses_to_a_change_of_either_row,
    a_move_that_loses_its_job_version_is_stale,
    a_cancel_that_loses_to_a_placement_is_stale,
    a_release_that_loses_to_a_free_is_stale,
    concurrent_frees_keep_the_first_committed_reason,
    a_placement_over_a_changed_freed_allocation_is_stale,
)
from .lifecycle_a import (
    a_freed_allocation_row_is_kept_as_history,
    free_twice_keeps_the_first_reason,
    an_ended_job_cannot_move_again,
    releasing_needs_an_end_or_a_cancel,
)
from .lifecycle_b import (
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit,
    cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent,
    cancel_twice_is_cancel_once,
)
from .rows import (
    a_row_with_unknown_tags_is_read_and_rewritten_intact,
    a_row_without_the_newest_tag_reads_with_defaults,
    a_row_with_a_higher_format_byte_is_unknown_not_missing,
    a_row_that_does_not_parse_is_corrupt,
    list_jobs_pages_in_key_order_and_filters_by_state,
)
from .compat import (
    unknown_fields_survive_every_rewrite,
    a_reserved_label_of_a_later_build_is_an_unknown_row,
    a_row_this_build_cannot_read_refuses_every_write,
    a_row_under_another_jobs_key_is_refused,
)
from .paging import (
    list_jobs_walks_past_pages_with_nothing_to_show,
    list_jobs_is_capped_at_max_page,
    list_jobs_follows_rows_that_change_between_pages,
)
from .live_list import (
    list_live_jobs_judges_the_row_not_the_entry,
    list_live_jobs_pages_as_the_table_filtered_to_live_jobs,
    list_live_jobs_reads_no_ended_row,
)
from .retention_a import (
    a_result_is_readable_until_the_retention_end_and_not_after,
    restart_keeps_results,
    a_result_survives_the_end_of_its_allocation,
    retention_ends_are_raised_at_boot_after_a_long_outage,
    a_boot_raises_floors_and_retention_ends_a_row_to_a_commit,
    retention_uses_the_injected_clock,
    the_result_and_the_state_change_commit_together,
)
from .boot import (
    a_boot_raise_that_other_writers_beat_reads_each_row_again_alone,
    a_boot_raise_wider_than_a_batch_takes_a_batch_per_group,
)
from .retention_b import (
    an_overlong_tail_is_cut_on_a_character_boundary,
    ending_an_ended_job_keeps_the_first_result,
    a_job_without_a_result_decodes,
    sweep_never_lists_a_job_that_has_not_ended,
    the_tick_deletes_in_batches_and_leaves_what_it_cannot_read,
    a_failed_sweep_or_raise_changes_nothing,
    a_sweep_that_loses_to_a_raise_is_stale,
)
from .queue import (
    queued_lists_the_queue_in_order,
    live_allocations_lists_every_booked_or_releasing_allocation,
    a_free_with_rows_beside_it_is_one_commit,
)
from .scrub import (
    ended_job_record_holds_no_file_bytes,
    live_job_keeps_file_bytes,
    an_ended_job_is_matched_by_the_digests_of_its_files,
    a_boot_digests_the_files_an_ended_row_still_holds,
)
from .logs import the_log_lengths_are_kept_with_the_result_and_swept_with_it
from .collect import (
    the_tick_deletes_only_freed_allocations_past_their_window,
    a_backlog_of_freed_allocations_clears_over_several_ticks,
    a_collection_that_loses_to_a_placement_keeps_the_booking,
)
from .bounded import (
    a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds,
    a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store,
    the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end,
    a_forgotten_host_takes_its_reservation_row_with_it,
)
from .indexes_a import (
    every_write_keeps_the_indexes_equal_to_a_scan,
    the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing,
)
from .indexes_b import (
    an_indexed_read_judges_the_row_not_the_entry,
    an_indexed_read_reads_every_page_of_entries,
    an_ended_row_without_a_retention_end_is_due_and_kept,
    a_backfill_that_loses_a_row_reads_it_again_and_indexes_it,
    a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries,
)
from .queued_index import (
    a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open,
    a_queued_job_stays_under_the_active_space_an_earlier_build_reads,
    every_write_moves_the_written_mark_and_no_read_does,
    another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head,
)
from .marks_a import (
    marks_are_additive_to_an_existing_store,
    a_mark_round_trips_with_its_exclusions_and_made,
    a_mark_keeps_a_later_builds_field_only_on_its_host,
    only_a_queued_whole_host_job_takes_a_mark,
    a_mark_row_this_build_cannot_read_is_refused_or_left,
)
from .marks_b import (
    marks_are_raised_at_boot,
    end_and_unmark_deletes_both_or_neither,
    delete_mark_removes_the_mark_it_read,
    a_marks_hello_wait_is_written_once,
    a_mark_that_loses_to_an_end_or_another_mark_is_stale,
)
from .taints import (
    a_host_isolation_placement_taints_its_host_in_the_same_commit,
    a_contained_placement_writes_no_taint,
    a_failed_host_placement_writes_no_taint,
    a_second_host_job_on_a_tainted_host_is_stale,
    a_whole_host_job_in_host_isolation_taints_its_host,
    host_taints_lists_every_taint_and_refuses_a_bad_row,
    the_retention_tick_keeps_taint_rows,
    drop_taints_deletes_the_named_rows_in_one_commit,
)
from .cordons import (
    a_cordon_is_placed_and_renewed_by_its_holder,
    another_holders_cordon_is_left_as_it_was,
    a_take_over_makes_the_cordon_the_askers,
    a_cordon_lapses_with_the_store_clock,
    a_lift_ends_a_cordon_by_the_rule,
    a_cordon_request_that_races_or_fails_writes_nothing,
    a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force,
    restore_cordon_writes_once_and_never_overwrites,
    restore_cordons_carries_the_bindings_once,
    a_placement_on_a_cordoned_host_commits_nothing,
    a_cordon_taken_during_a_placement_makes_it_stale,
)
from .whole import (
    place_with_writes_the_prepare_deadline_and_drops_the_mark,
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark,
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit,
    a_whole_host_start_refuses_a_host_a_row_holds_tainted,
)
from .prepare_a import (
    a_failed_prepare_requeues_the_job_with_its_count_and_bars,
    the_last_failed_prepare_ends_the_job_failed_to_start,
    a_failed_prepare_refuses_what_the_requeue_refuses,
)
from .held_a import (
    a_held_refusal_requeues_the_job_without_counting_a_failure,
    a_held_refusal_refuses_what_it_cannot_requeue,
)
from .held_b import (
    a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list,
    a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list,
    a_held_refusal_loses_to_a_change_of_either_row,
)
from .prepare_b import (
    a_failed_prepare_loses_to_a_change_of_either_row,
    a_failed_prepare_drops_its_mark_or_writes_nothing,
    a_restarted_prepare_moves_only_the_deadline,
    a_restarted_prepare_loses_to_a_change_of_either_row,
)
from .host_rows import (
    a_claimed_placement_refuses_a_tainted_host,
    a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale,
    a_hostmark_refuses_every_placement,
    a_live_allocations_host_port_refuses_a_claimed_placement,
    stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses,
    host_marks_are_written_and_deleted_at_the_version_read,
    drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version,
)
from .pools import (
    a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always,
    an_admission_that_loses_the_pool_row_counts_again,
    pool_admits_judges_as_the_admission_does_and_writes_nothing,
    two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one,
)
from .host_live import (
    a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process,
    a_hello_that_loses_the_row_to_another_process_is_refused,
)
from .silence import (
    live_nodes_reusing_takes_only_rows_at_the_stored_version,
    nodes_lists_every_readable_row_heard_or_not,
    forget_silent_nodes_deletes_only_the_rows_that_hold_nothing,
    forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding,
)
from .retire import (
    retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id,
    retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work,
    retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs,
    retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure,
)
from .dispatch_a import (
    two_servers_claiming_one_host_at_once_hand_out_each_message_once,
    a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock,
    an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing,
    every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none,
    a_whole_host_job_queues_its_start_when_it_moves_to_starting,
)
from .dispatch_b import (
    an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host,
    an_end_that_loses_to_a_claim_of_its_start_is_stale,
    the_sweep_deletes_a_jobs_messages_with_its_row,
    a_dispatch_row_of_another_build_is_read_or_left,
    a_failed_claim_or_ack_changes_nothing_and_says_so,
)
from .attempts import (
    a_retry_is_refused_as_an_illegal_move_and_writes_nothing,
    a_host_memory_retry_needs_no_policy_and_has_no_bound,
    no_job_has_an_attempt_row_or_a_callback_yet,
    an_answer_to_a_claim_no_row_holds_is_stale,
)
from .attempts_run_a import (
    job_that_exits_ends_after_one_attempt,
    a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts,
    a_resubmit_with_another_policy_conflicts,
    a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result,
)
from .attempts_run_b import (
    a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred,
    a_retry_keeps_files_and_sets_no_retention_end,
    a_retry_stops_its_start_only_where_the_server_decided_its_end,
    a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not,
)
from .attempts_run_c import (
    cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt,
    a_cancel_and_a_retry_on_one_version_make_one_change,
    two_retry_decisions_on_one_version_make_one_attempt,
)
from .memory_retry import run_memory_retry_checks
from .attempt_rows import (
    attempt_hosts_outlives_the_history_bound,
    attempt_history_keeps_its_bound_and_counts_the_dropped,
    each_attempt_writes_its_row_in_its_commit,
)
from .attempt_rows_b import (
    an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job,
)
from .attempt_sweep import (
    the_sweep_deletes_a_jobs_attempt_rows_first,
    the_sweep_deletes_orphan_attempt_rows,
    a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing,
    a_sweep_transaction_holds_at_most_a_page_of_attempt_rows,
)
from .callback_claims_a import (
    a_lapsed_callback_claim_is_taken_again,
    one_claim_per_callback_row,
    a_claim_drops_the_entries_no_row_calls_for,
)
from .callback_claims_b import (
    each_answer_is_recorded_by_the_claim_that_holds_the_row,
    the_signing_key_is_erased_when_delivery_ends,
    a_callback_past_its_deadline_expires,
    a_deadline_is_cut_to_the_retention_end,
)
from .callback_rows import (
    the_sweep_deletes_a_callback_with_its_job,
    boot_raises_due_callback_deadlines,
    the_boot_deletes_an_orphan_callback,
    the_pending_callbacks_are_counted,
)
from .callbacks import (
    the_signing_key_is_held_in_the_callback_row_only,
    a_resubmit_with_another_policy_or_callback_conflicts,
    an_end_makes_its_callback_due_in_the_same_commit,
    an_older_store_reader_leaves_callback_rows_intact,
)


def run_job_store_suite[B: Backend](backend: B) raises:
    """Runs every check of the job store suite against `backend`, one after
    another, each on a store of its own; the first check that fails raises an
    `Error` whose text starts with the check's name."""
    same_id_same_job_returns_the_existing_row(backend)
    same_id_different_job_is_a_conflict(backend)
    a_priority_only_difference_is_the_same_job(backend)
    a_retry_by_another_client_keeps_the_first(backend)
    the_same_job_is_found_by_value_not_by_bytes(backend)
    a_concurrent_insert_answers_from_the_job_it_made(backend)
    a_read_handed_to_the_insert_is_not_made_again(backend)
    minted_ids_do_not_repeat_across_instances(backend)
    a_minted_id_collision_is_retried(backend)
    minting_stops_at_its_budget(backend)
    placement_and_allocation_commit_together(backend)
    a_failed_commit_changes_nothing(backend)
    a_failed_read_changes_nothing(backend)
    opening_after_another_store_wrote_the_schema_reads_its_row(backend)
    place_on_a_job_that_changed_is_stale(backend)
    place_refuses_a_job_that_is_not_queued_or_still_booked(backend)
    a_requeued_job_gets_a_new_allocation(backend)
    a_repeated_allocation_id_is_drawn_again(backend)
    booked_on_sums_the_live_allocations_of_a_host(backend)
    placement_books_the_jobs_host_ports(backend)
    live_on_lists_the_live_allocations_of_one_host(backend)
    rows_of_jobs_reads_each_job_as_its_gets_do(backend)
    two_servers_beating_one_host_at_once_apply_each_beat_once(backend)
    a_beat_or_hello_that_loses_its_version_reads_the_row_again(backend)
    a_guarded_write_commits_at_the_node_version_and_fails_after_it_moved(backend)
    a_view_guarded_on_absence_writes_only_while_the_host_has_no_row(backend)
    a_conflict_on_another_row_is_not_the_node_moving(backend)
    a_conflict_on_a_job_row_when_the_node_moved_too_is_the_node_moving(backend)
    a_guarded_view_shares_the_write_count_of_its_store(backend)
    a_guarded_claimed_placement_honours_the_node_guard(backend)
    settle_node_writes_at_the_version_and_keeps_the_other_fields(backend)
    the_unclean_hosts_follow_the_rows_between_calls(backend)
    a_beat_of_an_old_epoch_after_a_newer_hello_is_stale(backend)
    a_beat_through_one_server_is_read_by_another(backend)
    a_beat_writes_the_claim_and_swap_size_it_decides(backend)
    a_hosts_orphans_are_kept_by_its_beats_and_hellos(backend)
    each_hello_writes_its_own_agent_version(backend)
    heard_at_is_the_store_clock_and_judges_live_nodes(backend)
    a_node_row_without_the_optional_fields_reads_and_keeps_a_later_builds_field(backend)
    forget_node_deletes_only_the_row_it_read_and_a_failed_write_changes_nothing(backend)
    a_claimed_placement_books_only_what_the_host_has_room_for(backend)
    a_claimed_placement_refuses_a_host_placed_on_since_its_picture(backend)
    a_whole_host_and_a_share_exclude_each_other_in_the_placement(backend)
    a_job_another_writer_placed_is_not_placed_again(backend)
    a_claimed_placement_moves_the_hosts_reservation_row(backend)
    a_claimed_placement_locks_the_hosts_row_before_it_sums_the_host(backend)
    a_claimed_placement_deletes_the_marked_jobs_mark(backend)
    a_claimed_placement_of_a_missing_job_is_stale(backend)
    a_claimed_placement_calls_the_store_only_through_its_transaction(backend)
    a_requeued_job_is_placed_again_over_its_freed_allocation(backend)
    a_placement_counts_past_a_stray_entry_and_refuses_a_row_it_cannot_read(backend)
    a_duty_is_claimed_by_one_server_for_each_period(backend)
    a_failed_claim_is_an_error_and_claims_nothing(backend)
    a_duty_is_due_by_the_store_clock(backend)
    nothing_is_written_when_the_store_clock_cannot_be_read(backend)
    end_and_free_is_one_commit(backend)
    requeue_loses_to_a_change_of_either_row(backend)
    a_move_that_loses_its_job_version_is_stale(backend)
    a_cancel_that_loses_to_a_placement_is_stale(backend)
    a_release_that_loses_to_a_free_is_stale(backend)
    concurrent_frees_keep_the_first_committed_reason(backend)
    a_placement_over_a_changed_freed_allocation_is_stale(backend)
    a_freed_allocation_row_is_kept_as_history(backend)
    free_twice_keeps_the_first_reason(backend)
    an_ended_job_cannot_move_again(backend)
    ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit(backend)
    cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent(backend)
    cancel_twice_is_cancel_once(backend)
    releasing_needs_an_end_or_a_cancel(backend)
    every_time_is_the_store_clock_at_its_step(backend)
    every_supported_end_is_stored_with_its_time_and_release(backend)
    a_row_with_unknown_tags_is_read_and_rewritten_intact(backend)
    unknown_fields_survive_every_rewrite(backend)
    a_row_without_the_newest_tag_reads_with_defaults(backend)
    a_row_with_a_higher_format_byte_is_unknown_not_missing(backend)
    a_reserved_label_of_a_later_build_is_an_unknown_row(backend)
    a_row_this_build_cannot_read_refuses_every_write(backend)
    a_row_that_does_not_parse_is_corrupt(backend)
    a_row_under_another_jobs_key_is_refused(backend)
    list_jobs_pages_in_key_order_and_filters_by_state(backend)
    list_jobs_walks_past_pages_with_nothing_to_show(backend)
    list_jobs_is_capped_at_max_page(backend)
    list_jobs_follows_rows_that_change_between_pages(backend)
    list_live_jobs_judges_the_row_not_the_entry(backend)
    list_live_jobs_pages_as_the_table_filtered_to_live_jobs(backend)
    list_live_jobs_reads_no_ended_row(backend)
    a_result_is_readable_until_the_retention_end_and_not_after(backend)
    restart_keeps_results(backend)
    a_result_survives_the_end_of_its_allocation(backend)
    retention_ends_are_raised_at_boot_after_a_long_outage(backend)
    a_boot_raises_floors_and_retention_ends_a_row_to_a_commit(backend)
    a_boot_raise_that_other_writers_beat_reads_each_row_again_alone(backend)
    a_boot_raise_wider_than_a_batch_takes_a_batch_per_group(backend)
    retention_uses_the_injected_clock(backend)
    the_result_and_the_state_change_commit_together(backend)
    an_overlong_tail_is_cut_on_a_character_boundary(backend)
    ending_an_ended_job_keeps_the_first_result(backend)
    a_job_without_a_result_decodes(backend)
    sweep_never_lists_a_job_that_has_not_ended(backend)
    the_tick_deletes_in_batches_and_leaves_what_it_cannot_read(backend)
    a_failed_sweep_or_raise_changes_nothing(backend)
    a_sweep_that_loses_to_a_raise_is_stale(backend)
    queued_lists_the_queue_in_order(backend)
    live_allocations_lists_every_booked_or_releasing_allocation(backend)
    a_free_with_rows_beside_it_is_one_commit(backend)
    ended_job_record_holds_no_file_bytes(backend)
    live_job_keeps_file_bytes(backend)
    an_ended_job_is_matched_by_the_digests_of_its_files(backend)
    a_boot_digests_the_files_an_ended_row_still_holds(backend)
    the_log_lengths_are_kept_with_the_result_and_swept_with_it(backend)
    the_tick_deletes_only_freed_allocations_past_their_window(backend)
    a_backlog_of_freed_allocations_clears_over_several_ticks(backend)
    a_backlog_of_finished_rows_drains_at_a_fixed_rate_in_commits_a_page_bounds(backend)
    a_start_reads_no_finished_row_and_the_ticks_pass_over_an_old_store(backend)
    the_pass_over_an_old_store_goes_a_few_pages_a_tick_to_its_end(backend)
    a_forgotten_host_takes_its_reservation_row_with_it(backend)
    a_collection_that_loses_to_a_placement_keeps_the_booking(backend)
    every_write_keeps_the_indexes_equal_to_a_scan(backend)
    the_backfill_makes_the_indexes_agree_and_a_second_changes_nothing(backend)
    an_indexed_read_judges_the_row_not_the_entry(backend)
    an_indexed_read_reads_every_page_of_entries(backend)
    an_ended_row_without_a_retention_end_is_due_and_kept(backend)
    a_backfill_that_loses_a_row_reads_it_again_and_indexes_it(backend)
    a_backfill_whose_row_is_deleted_before_its_commit_deletes_its_entries(backend)
    a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open(backend)
    a_queued_job_stays_under_the_active_space_an_earlier_build_reads(backend)
    every_write_moves_the_written_mark_and_no_read_does(backend)
    another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head(backend)
    marks_are_additive_to_an_existing_store(backend)
    a_mark_round_trips_with_its_exclusions_and_made(backend)
    a_mark_keeps_a_later_builds_field_only_on_its_host(backend)
    only_a_queued_whole_host_job_takes_a_mark(backend)
    a_mark_row_this_build_cannot_read_is_refused_or_left(backend)
    marks_are_raised_at_boot(backend)
    end_and_unmark_deletes_both_or_neither(backend)
    delete_mark_removes_the_mark_it_read(backend)
    a_marks_hello_wait_is_written_once(backend)
    a_mark_that_loses_to_an_end_or_another_mark_is_stale(backend)
    a_host_isolation_placement_taints_its_host_in_the_same_commit(backend)
    a_contained_placement_writes_no_taint(backend)
    a_failed_host_placement_writes_no_taint(backend)
    a_second_host_job_on_a_tainted_host_is_stale(backend)
    a_whole_host_job_in_host_isolation_taints_its_host(backend)
    host_taints_lists_every_taint_and_refuses_a_bad_row(backend)
    the_retention_tick_keeps_taint_rows(backend)
    a_cordon_is_placed_and_renewed_by_its_holder(backend)
    another_holders_cordon_is_left_as_it_was(backend)
    a_take_over_makes_the_cordon_the_askers(backend)
    a_cordon_lapses_with_the_store_clock(backend)
    a_lift_ends_a_cordon_by_the_rule(backend)
    a_cordon_request_that_races_or_fails_writes_nothing(backend)
    a_cordon_row_that_cannot_be_read_is_refused_and_kept_in_force(backend)
    restore_cordon_writes_once_and_never_overwrites(backend)
    restore_cordons_carries_the_bindings_once(backend)
    a_placement_on_a_cordoned_host_commits_nothing(backend)
    a_cordon_taken_during_a_placement_makes_it_stale(backend)
    drop_taints_deletes_the_named_rows_in_one_commit(backend)
    place_with_writes_the_prepare_deadline_and_drops_the_mark(backend)
    a_placement_that_drops_a_mark_loses_to_a_change_of_the_job_or_the_mark(backend)
    a_cancel_of_a_queued_job_drops_its_mark_in_the_same_commit(backend)
    a_failed_prepare_requeues_the_job_with_its_count_and_bars(backend)
    a_held_refusal_requeues_the_job_without_counting_a_failure(backend)
    a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list(backend)
    a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list(backend)
    a_held_refusal_refuses_what_it_cannot_requeue(backend)
    a_held_refusal_loses_to_a_change_of_either_row(backend)
    the_last_failed_prepare_ends_the_job_failed_to_start(backend)
    a_failed_prepare_refuses_what_the_requeue_refuses(backend)
    a_failed_prepare_loses_to_a_change_of_either_row(backend)
    a_failed_prepare_drops_its_mark_or_writes_nothing(backend)
    a_restarted_prepare_moves_only_the_deadline(backend)
    a_restarted_prepare_loses_to_a_change_of_either_row(backend)
    a_whole_host_start_refuses_a_host_a_row_holds_tainted(backend)
    a_claimed_placement_refuses_a_tainted_host(backend)
    a_plain_placement_of_a_contained_job_on_a_tainted_host_is_stale(backend)
    a_hostmark_refuses_every_placement(backend)
    a_live_allocations_host_port_refuses_a_claimed_placement(backend)
    stray_on_host_entries_hold_no_port_and_an_unreadable_row_refuses(backend)
    host_marks_are_written_and_deleted_at_the_version_read(backend)
    drop_taints_keeps_other_jobs_rows_and_reads_again_after_a_lost_version(backend)
    a_pool_admits_new_hosts_up_to_its_cap_and_a_known_host_always(backend)
    an_admission_that_loses_the_pool_row_counts_again(backend)
    pool_admits_judges_as_the_admission_does_and_writes_nothing(backend)
    two_servers_admitting_hosts_one_slot_from_the_cap_admit_exactly_one(backend)
    a_hello_of_a_live_host_is_refused_unless_it_names_the_rows_process(backend)
    a_hello_that_loses_the_row_to_another_process_is_refused(backend)
    live_nodes_reusing_takes_only_rows_at_the_stored_version(backend)
    nodes_lists_every_readable_row_heard_or_not(backend)
    forget_silent_nodes_deletes_only_the_rows_that_hold_nothing(backend)
    forget_silent_nodes_keeps_a_row_that_moved_and_refuses_an_unreadable_binding(backend)
    retire_node_deletes_a_lost_row_so_a_full_pool_admits_a_new_id(backend)
    retire_node_keeps_the_row_of_a_host_that_holds_or_is_owed_work(backend)
    retire_node_gives_up_the_unconfirmed_stops_of_ended_jobs(backend)
    retire_node_judges_again_a_row_that_moved_or_went_and_deletes_nothing_on_a_failure(backend)
    two_servers_claiming_one_host_at_once_hand_out_each_message_once(backend)
    a_message_whose_claim_lapses_is_handed_out_again_by_the_store_clock(backend)
    an_ack_deletes_only_what_was_handed_out_and_a_repeat_changes_nothing(backend)
    every_placement_that_books_a_host_queues_its_start_and_a_refused_one_none(backend)
    a_whole_host_job_queues_its_start_when_it_moves_to_starting(backend)
    an_end_leaves_a_stop_only_where_the_start_may_have_reached_the_host(backend)
    an_end_that_loses_to_a_claim_of_its_start_is_stale(backend)
    the_sweep_deletes_a_jobs_messages_with_its_row(backend)
    a_dispatch_row_of_another_build_is_read_or_left(backend)
    a_failed_claim_or_ack_changes_nothing_and_says_so(backend)
    a_retry_is_refused_as_an_illegal_move_and_writes_nothing(backend)
    a_host_memory_retry_needs_no_policy_and_has_no_bound(backend)
    no_job_has_an_attempt_row_or_a_callback_yet(backend)
    an_answer_to_a_claim_no_row_holds_is_stale(backend)
    job_that_exits_ends_after_one_attempt(backend)
    a_job_without_a_policy_is_requeued_as_the_same_job_until_four_attempts(backend)
    a_resubmit_with_another_policy_conflicts(backend)
    a_retry_queues_the_next_attempt_with_its_counts_reset_and_its_host_barred(backend)
    a_retry_keeps_files_and_sets_no_retention_end(backend)
    a_retried_attempt_keeps_what_it_used_and_the_last_leaves_it_to_the_result(backend)
    a_retry_stops_its_start_only_where_the_server_decided_its_end(backend)
    a_placement_after_a_retry_counts_the_next_attempt_and_a_requeue_does_not(backend)
    cancel_in_backoff_ends_the_job_at_once_without_a_new_attempt(backend)
    a_cancel_and_a_retry_on_one_version_make_one_change(backend)
    two_retry_decisions_on_one_version_make_one_attempt(backend)
    run_memory_retry_checks(backend)
    attempt_hosts_outlives_the_history_bound(backend)
    attempt_history_keeps_its_bound_and_counts_the_dropped(backend)
    each_attempt_writes_its_row_in_its_commit(backend)
    an_attempt_row_is_read_only_for_an_ended_attempt_of_this_job(backend)
    the_sweep_deletes_a_jobs_attempt_rows_first(backend)
    the_sweep_deletes_orphan_attempt_rows(backend)
    a_sweep_page_that_loses_to_a_change_of_its_job_deletes_nothing(backend)
    a_sweep_transaction_holds_at_most_a_page_of_attempt_rows(backend)
    a_lapsed_callback_claim_is_taken_again(backend)
    one_claim_per_callback_row(backend)
    a_claim_drops_the_entries_no_row_calls_for(backend)
    each_answer_is_recorded_by_the_claim_that_holds_the_row(backend)
    the_signing_key_is_erased_when_delivery_ends(backend)
    a_callback_past_its_deadline_expires(backend)
    a_deadline_is_cut_to_the_retention_end(backend)
    the_sweep_deletes_a_callback_with_its_job(backend)
    boot_raises_due_callback_deadlines(backend)
    the_boot_deletes_an_orphan_callback(backend)
    the_pending_callbacks_are_counted(backend)
    the_signing_key_is_held_in_the_callback_row_only(backend)
    a_resubmit_with_another_policy_or_callback_conflicts(backend)
    an_end_makes_its_callback_due_in_the_same_commit(backend)
    an_older_store_reader_leaves_callback_rows_intact(backend)
