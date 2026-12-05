#!/usr/bin/env bash
# The probe P0 of VM leases on the Linux hosts (docs/design/vm-leases-linux.md, section 4), by
# hand only: it boots one Firecracker microVM through Firecracker's jailer on this node, inside a
# cgroup of its own, and checks what the design rests on: the VM boots on this CPU and kernel, the
# guest's PID 1 is systemd, a root unit in the guest completes a vsock round trip with a nonce it
# read from a read-only seed disk, crun, FUSE, cgroup v2, overlayfs and user namespaces work in the
# guest, the guest's RAM is charged to the cgroup's memory.current, and the jailer placed the VMM
# in that cgroup, as --uid, with seccomp on. It measures the cold boot time to the guest unit's
# first line, the VMM's memory overhead and the disk numbers that choose the per-run root.
# It is a held step: owner-only, run on one node.
#
# It is a dry run by default. A dry run reads the host (the CPU model, the kernel, /dev/kvm, the
# cgroup file system, the tools, the files given and whether --uid is unused), prints what it
# found and the VM it would boot, and changes nothing. With `--run` (as root) it boots the VM. It
# writes only below --out-dir (a copy of the root image with the probe's unit in it, the jail, the
# console and the readings), makes one cgroup directly under --cgroup-parent and removes it at
# the end. It creates no user, installs nothing, loads no module, changes no host setting, never
# forces anything and removes no file: remove --out-dir with the workspace's scratch tool after.
#
# Usage:
#   vm_probe.sh --out-dir D --firecracker F --jailer F --kernel F --rootfs F --uid N --gid N
#               [--cgroup-parent P] [--cpus N] [--mem-mib N] [--boot-timeout SECONDS]
#               [--sysroot DIR] [--run]
#
# --out-dir must exist (the workspace scratch directory). The root image is an ext4 image with
# systemd, crun, socat and util-linux; the kernel is an uncompressed vmlinux with vsock, overlayfs,
# FUSE, user namespaces and cgroup v2. It needs `socat`, `debugfs`, `getent`, `sha256sum` and
# `df` on PATH. Exit status: 0 the dry run found every prerequisite, or the run passed every check;
# 1 a prerequisite is missing, or a check failed; 2 the command line is wrong or --run is not root.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: vm_probe.sh --out-dir D --firecracker F --jailer F --kernel F --rootfs F --uid N --gid N
                   [--cgroup-parent P] [--cpus N] [--mem-mib N] [--boot-timeout SECONDS]
                   [--sysroot DIR] [--run]
  dry run by default; it boots one VM only with --run, as root
  --cgroup-parent  the cgroup, relative to the cgroup file system, the probe's cgroup is made in
                   (the root of the cgroup file system)
  --cpus           the guest's vCPUs (2)
  --mem-mib        the guest's RAM in MiB (2048); the guest fills 512 MiB of it
  --boot-timeout   seconds the guest gets to print its last line (180)
  --sysroot        the directory /proc, /sys and /dev are read under (/)
USAGE
  exit 2
}

fail() {
  printf 'vm_probe.sh: %s\n' "$1" >&2
  usage
}

out_dir=''
firecracker=''
jailer=''
kernel=''
rootfs=''
uid=''
gid=''
cgroup_parent=''
cpus=2
mem_mib=2048
boot_timeout=180
sysroot='/'
run=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help | -h)
      usage
      ;;
    --run)
      run=1
      shift
      ;;
    --out-dir | --firecracker | --jailer | --kernel | --rootfs | --uid | --gid | --cgroup-parent | --cpus | --mem-mib | --boot-timeout | --sysroot)
      [ "$#" -ge 2 ] || fail "$1 needs a value"
      case "$1" in
        --out-dir) out_dir=$2 ;;
        --firecracker) firecracker=$2 ;;
        --jailer) jailer=$2 ;;
        --kernel) kernel=$2 ;;
        --rootfs) rootfs=$2 ;;
        --uid) uid=$2 ;;
        --gid) gid=$2 ;;
        --cgroup-parent) cgroup_parent=$2 ;;
        --cpus) cpus=$2 ;;
        --mem-mib) mem_mib=$2 ;;
        --boot-timeout) boot_timeout=$2 ;;
        --sysroot) sysroot=$2 ;;
      esac
      shift 2
      ;;
    *)
      fail "unknown argument: $1"
      ;;
  esac
done

for pair in "--out-dir:$out_dir" "--firecracker:$firecracker" "--jailer:$jailer" \
  "--kernel:$kernel" "--rootfs:$rootfs" "--uid:$uid" "--gid:$gid"; do
  [ -n "${pair#*:}" ] || fail "${pair%%:*} is required"
done
for pair in "--uid:$uid" "--gid:$gid" "--cpus:$cpus" "--mem-mib:$mem_mib" "--boot-timeout:$boot_timeout"; do
  case "${pair#*:}" in
    '' | *[!0-9]*) fail "${pair%%:*} must be a number: ${pair#*:}" ;;
  esac
done
if [ "$uid" -eq 0 ] || [ "$gid" -eq 0 ]; then fail "--uid and --gid must not be 0"; fi
[ "$mem_mib" -ge 1024 ] || fail "--mem-mib must be at least 1024: the guest fills 512 MiB"
[ -d "$out_dir" ] || fail "--out-dir must be a directory that exists: $out_dir"
case "$cgroup_parent" in
  /* | *..*) fail "--cgroup-parent must be relative and must not climb: $cgroup_parent" ;;
esac

out_dir=$(cd "$out_dir" && pwd)
[ -d "$sysroot" ] || fail "--sysroot must be a directory: $sysroot"
sysroot=$(cd "$sysroot" && pwd)
sysroot=${sysroot%/}
cgroup_fs="$sysroot/sys/fs/cgroup"
parent_dir="$cgroup_fs${cgroup_parent:+/$cgroup_parent}"

# The host, read only. Each missing prerequisite is one `missing:` line.
missing=0
lack() {
  printf 'missing: %s\n' "$1"
  missing=$((missing + 1))
}

cpu_model=$(sed -n '/^model name/{s/^model name[[:space:]]*:[[:space:]]*//p;q}' "$sysroot/proc/cpuinfo" 2>/dev/null || true)
kernel_release=$(cat "$sysroot/proc/sys/kernel/osrelease" 2>/dev/null || true)
printf 'cpu: %s\n' "${cpu_model:-unknown}"
printf 'kernel: %s\n' "${kernel_release:-unknown}"
[ -e "$sysroot/dev/kvm" ] || lack "$sysroot/dev/kvm"
if [ -f "$cgroup_fs/cgroup.controllers" ]; then
  for controller in cpu memory pids; do
    grep -qw "$controller" "$parent_dir/cgroup.subtree_control" 2>/dev/null ||
      lack "the controller $controller in $parent_dir/cgroup.subtree_control"
  done
else
  lack "cgroup v2 at $cgroup_fs"
fi
for tool in socat debugfs getent sha256sum df; do
  command -v "$tool" >/dev/null 2>&1 || lack "the tool $tool"
done
for file in "$firecracker" "$jailer" "$kernel" "$rootfs"; do
  if [ -f "$file" ]; then
    printf 'file: %s sha256 %s\n' "$file" "$(sha256sum "$file" | cut -d ' ' -f 1)"
  else
    lack "$file"
  fi
done
if getent passwd "$uid" >/dev/null 2>&1; then
  lack "an unused --uid: $uid belongs to a user"
fi
printf 'vm: %s vCPUs, %s MiB, cgroup under %s, readings in %s\n' "$cpus" "$mem_mib" "$parent_dir" "$out_dir"

if [ "$run" -eq 0 ]; then
  if [ "$missing" -gt 0 ]; then
    printf 'not ready: %s prerequisites missing\n' "$missing"
    exit 1
  fi
  printf 'dry run: nothing was changed; run again with --run, as root, to boot one VM\n'
  exit 0
fi

[ "$(id -u)" -eq 0 ] || fail "--run needs root: the jailer builds the jail and drops to --uid"
if [ "$missing" -gt 0 ]; then
  printf 'not run: %s prerequisites missing; nothing was changed\n' "$missing"
  exit 1
fi

# The run. Everything it writes is below $run_dir, but the cgroup.
id="vmprobe-$(date +%s)"
run_dir="$out_dir/$id"
jail_base="$run_dir/jail"
exec_name=$(basename "$firecracker")
chroot="$jail_base/$exec_name/$id/root"
leaf_rel="${cgroup_parent:+$cgroup_parent/}$id"
leaf="$cgroup_fs/$leaf_rel"
mkdir "$run_dir"
mkdir -p "$chroot"

# The disk numbers (check 8): free space, whether a reflink copy works, and the copy's time.
avail_kib=$(df -Pk "$run_dir" | awk 'NR == 2 { print $4 }')
copy_start=$(date +%s%N)
cp --sparse=always "$rootfs" "$chroot/rootfs.ext4"
copy_ms=$((($(date +%s%N) - copy_start) / 1000000))
# A reflink copy within --out-dir's file system, from the copy just made there.
if cp --reflink=always "$chroot/rootfs.ext4" "$run_dir/reflink-test.ext4" 2>/dev/null; then reflink=yes; else reflink=no; fi
cp "$kernel" "$chroot/vmlinux"

# The seed disk: a random nonce, 64 hex characters, in 4 KiB.
nonce=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
printf '%s' "$nonce" >"$chroot/seed.img"
truncate -s 4096 "$chroot/seed.img"

# The guest's check script and its unit, written into the copy without mounting it.
cat >"$run_dir/vmprobe-guest" <<'GUEST'
#!/bin/sh
# Runs once in the guest as root at boot (vmprobe.service), one line per check on the console.
say() { printf 'VMPROBE %s\n' "$*" >/dev/ttyS0; }
check() { name=$1; shift; if "$@" >/dev/null 2>&1; then say "$name ok"; else say "$name fail"; fi; }
say ready
check root test "$(id -u)" = 0
check systemd test "$(cat /proc/1/comm)" = systemd
nonce=$(head -c 64 /dev/vdb)
reply=$(printf '%s\n' "$nonce" | timeout 20 socat - VSOCK-CONNECT:2:5002 || true)
check vsock test "$reply" = "$nonce"
check cgroup2 test "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs
check fuse sh -c 'test -c /dev/fuse && grep -qw fuse /proc/filesystems'
mkdir -p /run/vp/l /run/vp/u /run/vp/w /run/vp/m /run/vp/fill /run/vp/b/rootfs
check overlay sh -c 'mount -t overlay overlay -o lowerdir=/run/vp/l,upperdir=/run/vp/u,workdir=/run/vp/w /run/vp/m && umount /run/vp/m'
check userns unshare --user --map-root-user true
check crun sh -c 'mount --bind / /run/vp/b/rootfs && cd /run/vp/b && crun spec &&
  sed -i -e "s/\"terminal\": true/\"terminal\": false/" -e "s/^\( *\)\"sh\"$/\1\"true\"/" config.json &&
  crun run -b /run/vp/b vmprobe; status=$?; umount /run/vp/b/rootfs; exit $status'
mount -t tmpfs -o size=600m tmpfs /run/vp/fill
head -c 512M /dev/zero >/run/vp/fill/fill
used=$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 } END { print (t - a) * 1024 }' /proc/meminfo)
say "filled $used"
sleep 15
say done
systemctl reboot
GUEST
cat >"$run_dir/vmprobe.service" <<'UNIT'
[Unit]
Description=The VM probe's checks

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vmprobe-guest

[Install]
WantedBy=multi-user.target
UNIT
cat >"$run_dir/debugfs.cmds" <<CMDS
mkdir /usr/local/sbin
write $run_dir/vmprobe-guest /usr/local/sbin/vmprobe-guest
sif /usr/local/sbin/vmprobe-guest mode 0100755
write $run_dir/vmprobe.service /etc/systemd/system/vmprobe.service
mkdir /etc/systemd/system/multi-user.target.wants
symlink /etc/systemd/system/multi-user.target.wants/vmprobe.service /etc/systemd/system/vmprobe.service
CMDS
debugfs -w -f "$run_dir/debugfs.cmds" "$chroot/rootfs.ext4" >"$run_dir/debugfs.log" 2>&1 || true
listing=$(debugfs -R 'ls /usr/local/sbin' "$chroot/rootfs.ext4" 2>/dev/null || true)
case "$listing" in
  *vmprobe-guest*) ;;
  *) printf 'not run: the probe unit could not be written into the root image (%s)\n' "$run_dir/debugfs.log"
    exit 1
    ;;
esac

cat >"$chroot/config.json" <<CONFIG
{
  "boot-source": { "kernel_image_path": "vmlinux", "boot_args": "console=ttyS0 reboot=k panic=1" },
  "drives": [
    { "drive_id": "rootfs", "path_on_host": "rootfs.ext4", "is_root_device": true, "is_read_only": false },
    { "drive_id": "seed", "path_on_host": "seed.img", "is_root_device": false, "is_read_only": true }
  ],
  "machine-config": { "vcpu_count": $cpus, "mem_size_mib": $mem_mib },
  "vsock": { "guest_cid": 3, "uds_path": "v.sock" }
}
CONFIG
chown -R "$uid:$gid" "$chroot"

# Ends whatever is left, once, on every way out from here (a check's end, an error, Ctrl-C): the
# VMM through the cgroup, the listener, then the cgroup itself.
ended=0
cleanup_ok=1
end_vm() {
  [ "$ended" -eq 0 ] || return 0
  ended=1
  if [ -s "$leaf/cgroup.procs" ]; then
    printf '1\n' >"$leaf/cgroup.kill" || true
    tries=0
    while [ -s "$leaf/cgroup.procs" ] && [ "$tries" -lt 50 ]; do
      sleep 0.2
      tries=$((tries + 1))
    done
  fi
  if [ -n "${socat_pid:-}" ]; then
    kill "$socat_pid" 2>/dev/null || true
    wait "$socat_pid" 2>/dev/null || true
  fi
  if [ -n "${jailer_pid:-}" ]; then
    kill -KILL "$jailer_pid" 2>/dev/null || true
    wait "$jailer_pid" 2>/dev/null || true
  fi
  rmdir "$leaf" || cleanup_ok=0
}
mkdir "$leaf"
trap end_vm EXIT
trap 'exit 130' INT TERM
socat UNIX-LISTEN:"$chroot/v.sock_5002",user="$uid",group="$gid",mode=0600 SYSTEM:"tee $run_dir/vsock-host.txt" \
  2>"$run_dir/socat.err" &
socat_pid=$!

start_ns=$(date +%s%N)
"$jailer" --id "$id" --exec-file "$firecracker" --uid "$uid" --gid "$gid" \
  --chroot-base-dir "$jail_base" --cgroup-version 2 --parent-cgroup "$leaf_rel" --new-pid-ns \
  -- --no-api --config-file config.json >"$run_dir/console.log" 2>"$run_dir/jailer.err" &
jailer_pid=$!

# Waits for the guest's lines; reads the cgroup and the VMM's process while the guest holds its
# filled memory.
ready_ms=''
mem_current=''
mem_peak=''
guest_used=''
vmm_ok=0
vmm_detail='no process in the cgroup'
timed_out=0
deadline=$((SECONDS + boot_timeout))
# One line of the guest, whole, with or without the serial console's carriage return.
seen() { grep -qE "^VMPROBE $1"$'\r'"?\$" "$run_dir/console.log"; }
while :; do
  if [ -z "$ready_ms" ] && seen ready; then
    ready_ms=$((($(date +%s%N) - start_ns) / 1000000))
  fi
  if [ -z "$mem_current" ] && seen 'filled [0-9]+'; then
    guest_used=$(sed -n '/^VMPROBE filled /{s/^VMPROBE filled \([0-9]*\).*/\1/p;q}' "$run_dir/console.log")
    mem_current=$(cat "$leaf/memory.current" 2>/dev/null || true)
    mem_current=${mem_current:-unknown}
    mem_peak=$(cat "$leaf/memory.peak" 2>/dev/null || echo unknown)
    while read -r pid; do
      [ -n "$pid" ] || continue
      status_file="$sysroot/proc/$pid/status"
      # The kernel keeps the first 15 bytes of a program's name in comm.
      [ "$(cat "$sysroot/proc/$pid/comm" 2>/dev/null)" = "${exec_name:0:15}" ] || continue
      pid_uid=$(awk '/^Uid:/ { print $2 }' "$status_file" 2>/dev/null || true)
      seccomp=$(awk '/^Seccomp:/ { print $2 }' "$status_file" 2>/dev/null || true)
      vmm_detail="pid $pid uid $pid_uid seccomp $seccomp"
      if [ "$pid_uid" = "$uid" ] && [ "$seccomp" = 2 ]; then vmm_ok=1; fi
    done <"$leaf/cgroup.procs" || true
  fi
  seen done && break
  if ! kill -0 "$jailer_pid" 2>/dev/null && [ ! -s "$leaf/cgroup.procs" ]; then break; fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    timed_out=1
    break
  fi
  sleep 0.2
done

end_vm

# The verdicts.
verdict() { if seen "$1 ok"; then echo ok; else echo fail; fi; }
summary="$run_dir/summary.txt"
failed=0
line() {
  printf '%s %s %s\n' "$1" "$2" "$3" >>"$summary"
  case "$2" in fail) failed=$((failed + 1)) ;; esac
}
: >"$summary"
if grep -q '^VMPROBE ' "$run_dir/console.log"; then boot=ok; else boot=fail; fi
late=''
if [ "$timed_out" -eq 1 ]; then late=' (timed out)'; fi
line 1-boot "$boot" "cpu '${cpu_model:-unknown}' host kernel ${kernel_release:-unknown}$late"
line 2-systemd "$(verdict systemd)" 'the guest PID 1'
vsock=$(verdict vsock)
grep -qx "$nonce" "$run_dir/vsock-host.txt" 2>/dev/null || vsock=fail
root=$(verdict root)
if [ "$root" = ok ]; then root_vsock=$vsock; else root_vsock=fail; fi
line 3-root-vsock "$root_vsock" "root $root, round trip $vsock"
guest=ok
detail=''
for name in crun fuse cgroup2 overlay userns; do
  [ "$(verdict "$name")" = ok ] || guest=fail
  detail="$detail $name $(verdict "$name")"
done
line 4-guest "$guest" "${detail# }"
line 5-boot-time measured "${ready_ms:-none} ms to the guest's first line"
memory=fail
case "$mem_current" in
  '' | *[!0-9]*) ;;
  *) if [ "$mem_current" -ge $((512 * 1024 * 1024)) ]; then memory=ok; fi ;;
esac
overhead='unknown'
case "$mem_peak:$guest_used" in
  *unknown* | :* | *:) ;;
  *) overhead=$((mem_peak - guest_used)) ;;
esac
line 6-memory "$memory" "memory.current ${mem_current:-none} memory.peak ${mem_peak:-none} guest used ${guest_used:-none} overhead $overhead"
if [ "$vmm_ok" -eq 1 ]; then jailed=ok; else jailed=fail; fi
line 7-jailer "$jailed" "$vmm_detail"
line 8-disk measured "avail ${avail_kib} KiB, reflink $reflink, copy ${copy_ms} ms"
if [ "$cleanup_ok" -eq 0 ]; then
  line cleanup fail "the cgroup $leaf is left: remove it once it is empty"
fi
cat "$summary"
if [ "$failed" -gt 0 ]; then
  printf 'probe failed: checks failed: %s; the readings are in %s\n' "$failed" "$run_dir"
  exit 1
fi
printf 'probe passed; the readings are in %s\n' "$run_dir"
