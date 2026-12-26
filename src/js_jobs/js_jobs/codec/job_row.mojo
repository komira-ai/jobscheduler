# =============================================================================
# job_row.mojo: the bytes of a job row (`job/<id>`, `JobRecord`).
#
# The port of crates/js-jobs/src/codec.rs, the job half: `put_spec`,
# `encode_job`, `take_resources`, `take_spec`, `decode_job`, and the readers of
# a job row's own values (`ports_of`). The frame is `core.mojo`, the allocation
# row `alloc_row.mojo`, the readers of ids and enum codes `value_of.mojo`, and
# the fields of the other tag groups are in the `*_fields` modules. A row is
# written in tag order, so one record has one encoding, and what a reader does
# not know it carries (`JobRecord.carried`) into the next write.
#
# Differences from the Rust code:
# - The tags of a job row are the `JOB_*` constants of `tags.mojo` (Rust's
#   `job_tag::*`), imported here so they can be reached as
#   `js_jobs.codec.job_row.JOB_ID`; the field modules import them from
#   `tags.mojo`, which imports nothing, to avoid an import cycle.
# - Rust's `Fields::opt` and `Fields::need` take a reader closure; here a field
#   is taken as raw bytes (`take_raw`, `need_raw`) or through a typed method
#   (`opt_u64`, ...) and read with the reader of its type, in the order of the
#   Rust code, so the same error wins for a row with more than one.
# - Rust's test-only count of decodes (`peek::DECODES`) is not kept here: the
#   store counts its own decodes.
# =============================================================================

from js_types import ExecMode, HostId, Resources

from .._ordered import OrderedMap
from ..error import JobStoreError
from ..ids import ClientName
from ..record import Constraints, DeclaredPort, JobSpec, Needs
from ..record_rows import JobRecord
from ..states import NetworkPolicy
from .booked_fields import put_ask, take_ask
from .class_fields import put_job as put_class, take_job as take_class
from .core import Fields, Writer, be_u16
from .error import DecodeError
from .file_fields import put_files, take_files
from .host_fields import exec_code, exec_of, put_isolation, take_isolation
from .key_fields import put as put_key, take_history_key, take_labels
from .lost_fields import put_job as put_lost, take_job as take_lost
from .memory_retry_fields import (
    put_job as put_memory_retry,
    take_job as take_memory_retry,
)
from .attempt_fields import (
    put_job as put_attempt,
    put_retry,
    take_job as take_attempt,
    take_retry,
)
from .callback_fields import put_spec as put_callback, take_spec as take_callback
from .queue_fields import put_job as put_queue, take_job as take_queue
from .result_fields import put_result, take_result
from .rootfs_fields import (
    FORMAT_NO_IMAGE,
    format_of,
    put_detail,
    put_image,
    put_spec as put_rootfs,
    take_detail,
    take_image,
    take_spec as take_rootfs,
)
from .tags import (
    JOB_ARCH,
    JOB_ARGS,
    JOB_CANCEL_REQUESTED,
    JOB_CANCEL_REQUESTED_AT,
    JOB_CAPABILITIES,
    JOB_CLIENT,
    JOB_COMMAND,
    JOB_CPU_MILLIS,
    JOB_DEADLINE_FLOOR,
    JOB_DISK_BYTES,
    JOB_ENDED_AT,
    JOB_ENV,
    JOB_EXEC,
    JOB_FILE_DIGESTS,
    JOB_FILES,
    JOB_GPU_CLASS,
    JOB_GPUS,
    JOB_HOST,
    JOB_ID,
    JOB_IMAGE,
    JOB_LABELS,
    JOB_MEMORY_BYTES,
    JOB_NETWORK,
    JOB_OS,
    JOB_PLACED_AT,
    JOB_PORTS,
    JOB_PRIORITY,
    JOB_RESULT_ENDED_AT,
    JOB_RESULT_EXIT_CODE,
    JOB_RESULT_LOGS,
    JOB_RESULT_PLACED_AT,
    JOB_RESULT_QUEUED_AT,
    JOB_RESULT_REASON,
    JOB_RESULT_STARTED_AT,
    JOB_RESULT_STDERR,
    JOB_RESULT_STDOUT,
    JOB_RESULT_TRUNCATED,
    JOB_RESULT_USAGE,
    JOB_RETENTION_ENDS,
    JOB_STARTED_AT,
    JOB_STATE,
    JOB_SUBMITTED_AT,
    JOB_WALL_LIMIT_SECS,
    JOB_WHOLE_HOST,
)
from .value_of import (
    client_of,
    host_of,
    job_id_of,
    network_code,
    network_of,
    state_code,
    state_of,
)
from .vm_fields import put_spec as put_vm, take_spec as take_vm
from .whole_fields import put_job as put_whole, take_job as take_whole


# ---- writing ---------------------------------------------------------------


def _put_spec(mut row: Writer, spec: JobSpec):
    """Puts the fields of `spec` in `row`."""
    put_image(row, spec.image)
    row.put_texts(JOB_COMMAND, spec.command)
    row.put_texts(JOB_ARGS, spec.args)
    row.put_map(JOB_ENV, spec.env)
    if spec.needs.is_whole_host():
        row.put_marker(JOB_WHOLE_HOST)
    else:
        var resources = spec.needs.resources()
        row.put_u64(JOB_CPU_MILLIS, resources.cpu_millis())
        row.put_u64(JOB_MEMORY_BYTES, resources.memory_bytes())
        row.put_u64(JOB_GPUS, resources.gpus())
        row.put_opt_text(JOB_GPU_CLASS, resources.gpu_class())
        row.put_u64(JOB_DISK_BYTES, resources.disk_bytes())
        put_ask(row, resources.open_files())
    var constraints = spec.constraints.copy()
    row.put_opt_text(JOB_OS, constraints.os)
    row.put_opt_text(JOB_ARCH, constraints.arch)
    if constraints.exec:
        row.put_u8(JOB_EXEC, exec_code(constraints.exec.value()))
    row.put_map(JOB_CAPABILITIES, constraints.capabilities)
    put_isolation(row, constraints.isolation)
    row.put_u64(JOB_WALL_LIMIT_SECS, spec.wall_limit_secs)
    row.put_u8(JOB_NETWORK, network_code(spec.network))
    var ports = List[UInt8]()
    for i in range(len(spec.ports)):
        ports.extend(be_u16(spec.ports[i].host))
        ports.extend(be_u16(spec.ports[i].container))
    row.put(JOB_PORTS, ports^)
    put_files(row, spec.files)
    put_rootfs(row, spec.layers, spec.mounts, spec.host_ports)
    put_key(row, spec.labels, spec.history_key)
    put_retry(row, spec.retry)
    put_callback(row, spec.callback)
    put_vm(row, spec.vm)


def encode_job(job: JobRecord) raises JobStoreError -> List[UInt8]:
    """The row of `job`. Raises `JobStoreError.too_large` when a field is over
    4 GiB."""
    var row = Writer()
    row.put_text(JOB_ID, job.id.as_str())
    _put_spec(row, job.spec)
    row.put_i32(JOB_PRIORITY, job.priority)
    row.put_u8(JOB_STATE, state_code(job.state))
    row.put_time(JOB_SUBMITTED_AT, job.submitted_at)
    row.put_opt_time(JOB_PLACED_AT, job.placed_at)
    row.put_opt_time(JOB_STARTED_AT, job.started_at)
    row.put_opt_time(JOB_ENDED_AT, job.ended_at)
    if job.host:
        row.put_text(JOB_HOST, job.host.value().as_str())
    row.put_bool(JOB_CANCEL_REQUESTED, job.cancel_requested)
    row.put_opt_time(JOB_CANCEL_REQUESTED_AT, job.cancel_requested_at)
    row.put_opt_time(JOB_RETENTION_ENDS, job.retention_ends)
    put_result(row, job.result)
    put_detail(row, job.start_failure_detail)
    put_lost(row, job.lost_cause)
    row.put_opt_time(JOB_DEADLINE_FLOOR, job.deadline_floor)
    if job.client:
        row.put_text(JOB_CLIENT, job.client.value().as_str())
    put_whole(row, job)
    put_queue(row, job.queue)
    put_attempt(row, job.attempt)
    put_memory_retry(row, job.retry_memory_bytes)
    put_class(row, job.class_)
    var format = format_of(job.spec.image)
    return row.finish_as(format, job.carried)


# ---- reading ---------------------------------------------------------------


def ports_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> List[DeclaredPort]:
    """The declared ports of a job row: 4 bytes each, the host port and then
    the container port. `BadLength` unless the length is a multiple of 4."""
    if len(value) % 4 != 0:
        raise DecodeError.bad_length(tag)
    var out = List[DeclaredPort]()
    var i = 0
    while i < len(value):
        var host = (UInt16(value[i]) << 8) | UInt16(value[i + 1])
        var container = (UInt16(value[i + 2]) << 8) | UInt16(value[i + 3])
        out.append(DeclaredPort(host=host, container=container))
        i += 4
    return out^


def _opt_texts(mut fields: Fields, tag: UInt16) raises DecodeError -> List[String]:
    """The list of text `tag`, empty when the row lacks it."""
    var value = fields.opt_texts(tag)
    if value:
        return value.take()
    return List[String]()


def _opt_map(
    mut fields: Fields, tag: UInt16
) raises DecodeError -> OrderedMap[String, String]:
    """The map of text `tag`, empty when the row lacks it."""
    var value = fields.opt_text_map(tag)
    if value:
        return value.take()
    return OrderedMap[String, String]()


def _take_resources(mut fields: Fields) raises DecodeError -> Resources:
    """The resources a job row asks for: each count the row lacks is zero.
    `BadValue` of `JOB_GPUS` when the GPUs and their class do not agree."""
    var cpu_millis = fields.opt_u64(JOB_CPU_MILLIS)
    var memory_bytes = fields.opt_u64(JOB_MEMORY_BYTES)
    var gpus = fields.opt_u64(JOB_GPUS)
    var gpu_class = fields.opt_text(JOB_GPU_CLASS)
    var disk_bytes = fields.opt_u64(JOB_DISK_BYTES)
    var open_files = take_ask(fields)
    try:
        var resources = Resources.new(
            cpu_millis.or_else(0),
            memory_bytes.or_else(0),
            gpus.or_else(0),
            gpu_class^,
        )
        return resources^.with_disk_bytes(disk_bytes.or_else(0)).with_open_files(
            open_files
        )
    except:
        raise DecodeError.bad_value(JOB_GPUS)


def _take_spec(mut fields: Fields) raises DecodeError -> JobSpec:
    """The spec a job row holds. The fields are read in the order of the Rust
    code, so the same error wins for a row with more than one."""
    var image = take_image(fields)
    var command = _opt_texts(fields, JOB_COMMAND)
    var args = _opt_texts(fields, JOB_ARGS)
    var env = _opt_map(fields, JOB_ENV)
    var needs: Needs
    if fields.has(JOB_WHOLE_HOST):
        needs = Needs.whole_host()
    else:
        needs = Needs.shape(_take_resources(fields))
    var os = fields.opt_text(JOB_OS)
    var arch = fields.opt_text(JOB_ARCH)
    var exec = Optional[ExecMode]()
    var raw_exec = fields.take_raw(JOB_EXEC)
    if raw_exec:
        exec = exec_of(JOB_EXEC, raw_exec.value())
    var capabilities = _opt_map(fields, JOB_CAPABILITIES)
    var isolation = take_isolation(fields)
    var constraints = Constraints(
        os=os^,
        arch=arch^,
        exec=exec^,
        capabilities=capabilities^,
        isolation=isolation,
    )
    var wall_limit_secs = fields.need_u64(JOB_WALL_LIMIT_SECS)
    var network = NetworkPolicy.Nothing
    var raw_network = fields.take_raw(JOB_NETWORK)
    if raw_network:
        network = network_of(JOB_NETWORK, raw_network.value())
    var ports = List[DeclaredPort]()
    var raw_ports = fields.take_raw(JOB_PORTS)
    if raw_ports:
        ports = ports_of(JOB_PORTS, raw_ports.value())
    var rootfs = take_rootfs(fields)
    var files = take_files(fields)
    var labels = take_labels(fields)
    var history_key = take_history_key(fields)
    var retry = take_retry(fields)
    var callback = take_callback(fields)
    var vm = take_vm(fields)
    return JobSpec(
        image=image^,
        command=command^,
        args=args^,
        env=env^,
        needs=needs^,
        constraints=constraints^,
        wall_limit_secs=wall_limit_secs,
        network=network,
        ports=ports^,
        files=files^,
        labels=labels^,
        layers=rootfs.layers.copy(),
        mounts=rootfs.mounts.copy(),
        host_ports=rootfs.host_ports.copy(),
        history_key=history_key^,
        retry=retry^,
        callback=callback^,
        vm=vm^,
    )


def decode_job(row: List[UInt8]) raises DecodeError -> JobRecord:
    """The job a row holds. `Newer` for a row a later build wrote (a format
    byte above `FORMAT_NO_IMAGE` or an enum value this build does not know);
    another `DecodeError` for a bad one. A tag the row holds and this build
    does not know is carried."""
    var fields = Fields.parse(row, FORMAT_NO_IMAGE)
    var id = job_id_of(JOB_ID, fields.need_raw(JOB_ID))
    var spec = _take_spec(fields)
    var priority = fields.opt_i32(JOB_PRIORITY).or_else(0)
    var state = state_of(JOB_STATE, fields.need_raw(JOB_STATE))
    var submitted_at = fields.need_time(JOB_SUBMITTED_AT)
    var placed_at = fields.opt_time(JOB_PLACED_AT)
    var started_at = fields.opt_time(JOB_STARTED_AT)
    var ended_at = fields.opt_time(JOB_ENDED_AT)
    var host = Optional[HostId]()
    var raw_host = fields.take_raw(JOB_HOST)
    if raw_host:
        host = host_of(JOB_HOST, raw_host.value())
    var cancel_requested = fields.opt_bool(JOB_CANCEL_REQUESTED).or_else(False)
    var cancel_requested_at = fields.opt_time(JOB_CANCEL_REQUESTED_AT)
    var retention_ends = fields.opt_time(JOB_RETENTION_ENDS)
    var result = take_result(fields)
    var start_failure_detail = take_detail(fields)
    var client = Optional[ClientName]()
    var raw_client = fields.take_raw(JOB_CLIENT)
    if raw_client:
        client = client_of(JOB_CLIENT, raw_client.value())
    var whole = take_whole(fields)
    var lost_cause = take_lost(fields)
    var deadline_floor = fields.opt_time(JOB_DEADLINE_FLOOR)
    var queue = take_queue(fields)
    var attempt = take_attempt(fields)
    var retry_memory_bytes = take_memory_retry(fields)
    var class_ = take_class(fields)
    return JobRecord(
        id=id^,
        spec=spec^,
        priority=priority,
        state=state,
        submitted_at=submitted_at,
        placed_at=placed_at^,
        started_at=started_at^,
        ended_at=ended_at^,
        host=host^,
        cancel_requested=cancel_requested,
        cancel_requested_at=cancel_requested_at^,
        result=result^,
        start_failure_detail=start_failure_detail^,
        lost_cause=lost_cause^,
        retention_ends=retention_ends^,
        deadline_floor=deadline_floor^,
        client=client^,
        failed_prepares=whole.failed_prepares,
        prepare_bars=whole.prepare_bars.copy(),
        held_refusals=whole.held_refusals.copy(),
        capacity_refusals=whole.capacity_refusals.copy(),
        input_refusals=whole.input_refusals.copy(),
        queue=queue^,
        attempt=attempt^,
        retry_memory_bytes=retry_memory_bytes^,
        class_=class_,
        carried=fields.carried(),
    )
