# =============================================================================
# keys.mojo: every key of the configuration file (`--config`) and of the pool
# file (`--agent-pool-config`) the Rust release knows, table by table, in the
# order the Rust release lists them in a refusal (`unknown field; known: ...`).
#
# The lists of the tables this release reads are the ones its readers refuse
# an unknown key with. The lists of the tables of parts this release does not
# serve yet (an elastic pool's `network`, `agent` and `provider_limits`
# tables, `[budget]`, `[[platform]]`, `[logs]`) are here too: every key of the
# Rust release is known, and a page of the documentation is held to them.
# =============================================================================


def root_keys() -> List[String]:
    """The top-level keys of the configuration file."""
    return [
        "server",
        "client",
        "pool",
        "budget",
        "machine_provider",
        "platform",
        "logs",
    ]


def server_keys() -> List[String]:
    """The keys of `[server]`."""
    return [
        "listen",
        "agent_listen",
        "advertise_url",
        "scheduler_id",
        "state_file",
        "boot",
        "client_token_file",
        "tls_cert",
        "tls_key",
        "agent_client_ca",
        "tick",
        "max_lease_wall",
        "max_connections",
        "handshake_timeout",
        "header_timeout",
        "read_timeout",
        "write_timeout",
        "max_requests",
        "drain_timeout",
        "drain_hold",
        "agent_hello_burst",
        "agent_hello_interval",
        "require_host_credential",
        "placement",
        "estimate_feed",
        "cpu_slack",
        "pack_limit",
        "backfill_bounds_enforced",
        "backfill_margin",
        "score_balance",
        "score_slack_tolerance_ppm",
        "key_share_percent",
        "cold_cpu_millis",
        "cold_memory_bytes",
        "cold_memory_bytes_on",
        "cold_cpu_millis_on",
        "placement_curves",
        "placement_kind_curves",
        "curve_hosts",
        "memory_curve_hosts",
        "usage_db",
        "usage_off",
        "profile_store_bytes",
        "history_retention_days",
        "alert_webhook_url",
        "alert_webhook_token_file",
        "alert_repeat_after",
        "max_spend_per_day_total",
        "max_spend_per_month_total",
        "max_spend_since_go_total",
        "job_retention",
        "job_feed_retention",
        "job_allocation_retention",
        "job_listen",
        "max_job_wall",
        "store",
        "allow_sqlite_store",
        "store_unreachable_after",
        "log_level",
        "silence_limit",
        "dispatch_lease_secs",
        "dispatch_recheck_ms",
        "metrics_listen",
        "ready_listen",
    ]


def client_keys() -> List[String]:
    """The keys of a `[[client]]` table."""
    return ["name", "token_file", "role", "class", "trusted"]


def pool_keys() -> List[String]:
    """The keys of an elastic `[[pool]]` (one without a `kind`)."""
    return [
        "name",
        "class",
        "exec",
        "memory_schedulable_percent",
        "max_instances",
        "max_machines",
        "max_spend_per_hour",
        "max_spend_per_day",
        "idle",
        "max_age",
        "min_host_lifetime",
        "boot_timeout",
        "boot_fail_cooldown_max",
        "boot_fail_trip_after",
        "boot_fail_reset_after",
        "launch",
        "live_until",
        "agent",
        "join_token_file",
        "provider",
        "platforms",
        "provider_limits",
        "max_queue_wait",
        "start_timeout",
        "capacity_requeues",
        "capacity_refusal_bar",
        "path_grace",
        "network",
    ]


def joined_keys() -> List[String]:
    """The keys of a joined `[[pool]]` (one with `kind = "joined"`)."""
    return [
        "kind",
        "name",
        "class",
        "shape",
        "capabilities",
        "exec",
        "max_machines",
        "memory_schedulable_percent",
        "heartbeat_interval",
        "grace",
        "lost_retention",
        "join_token_file",
        "share_class",
        "prepare_timeout",
    ]


def joined_shape_keys() -> List[String]:
    """The keys of a joined pool's `shape` table."""
    return ["cpu_millis", "memory_bytes", "gpus", "gpu_class"]


def launching_keys() -> List[String]:
    """The keys of a pool that launches machines, which a joined pool refuses,
    in the order it looks for them."""
    return [
        "launch",
        "provider",
        "network",
        "max_instances",
        "max_spend_per_hour",
        "max_spend_per_day",
        "idle",
        "max_age",
        "min_host_lifetime",
        "boot_timeout",
        "boot_fail_cooldown_max",
        "boot_fail_trip_after",
        "boot_fail_reset_after",
    ]


def tailscale_keys() -> List[String]:
    """The keys of an elastic pool's `network` table."""
    return ["kind", "oauth_client_file", "tag", "binary", "api_url"]


def artifact_keys() -> List[String]:
    """The keys of a downloaded artifact: an elastic pool's `agent.<arch>`
    and `network.binary` tables."""
    return ["url", "sha256"]


def limit_keys() -> List[String]:
    """The keys of an elastic pool's `provider_limits.<name>` tables."""
    return [
        "allowed_instance_types",
        "max_price_cents_per_hour",
        "max_machines",
        "max_spot_machines",
        "quota_backoff",
        "acquire_retry",
        "catalog_refresh",
        "offer_cooldown",
        "size_tolerance_percent",
    ]


def total_keys() -> List[String]:
    """The keys of a `[budget.<kind>]` table."""
    return [
        "max_spend_per_day_total",
        "max_spend_per_month_total",
        "max_spend_since_go_total",
    ]


def platform_keys() -> List[String]:
    """The keys of a `[[platform]]` table."""
    return ["name", "kind", "machine_providers"]


def logs_keys() -> List[String]:
    """The keys of `[logs]`."""
    return [
        "sink",
        "url",
        "region",
        "endpoint",
        "path_style",
        "read_key_file",
        "credentials",
        "sts_endpoint",
        "role_arn",
        "mint_key_file",
        "signing_key_file",
        "credential_ttl",
        "max_follow",
    ]


def pool_file_keys() -> List[String]:
    """The top-level keys of a pool file, in the order the Rust release's
    reader declares them (its `expected one of` list)."""
    return [
        "name",
        "class",
        "max_machines",
        "shape",
        "memory_schedulable_percent",
        "capabilities",
        "heartbeat_interval",
        "grace",
        "lost_retention",
        "exec",
        "max_whole_node",
        "max_draining",
        "max_whole_node_per_consumer",
        "keep_for_ordinary",
        "allow_last_capable",
        "drain_after",
        "drain_deadline",
        "reserve_backoff",
        "max_reserve_attempts",
        "prepare_timeout",
        "max_replace",
        "regain_grace",
        "share_class",
        "join_token_file",
    ]


def pool_file_shape_keys() -> List[String]:
    """The keys of a pool file's `[shape]` table, in declaration order."""
    return ["cpu_millis", "memory_bytes", "gpus", "gpu_class", "disk_bytes"]
