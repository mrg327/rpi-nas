#!/usr/bin/env bash
# onboard-drive.sh — Add a new disk to the NAS and migrate data onto it.
#
# Designed to be re-run after any failure. Each stage detects whether it
# has already completed and skips if so. Safety-first: refuses to format
# anything that looks like the boot disk, refuses to wipe an existing
# filesystem unless you explicitly opt in, refuses to migrate while
# services are running.
#
# Typical use:
#   sudo ./onboard-drive.sh /dev/sda
#
# Optional flags via env vars:
#   LABEL=nas-storage         set ext4 label (default: nas-data)
#   FORCE_FORMAT=yes          wipe the disk even if it has a filesystem
#   SKIP_MIGRATION=yes        skip the rsync step (drive becomes empty NAS root)
#   KEEP_OLD_DATA=yes         after migration, leave the old data in place
#                             (default: rename to /srv/nas.old-<timestamp>)
#   ASSUME_YES=yes            skip all interactive confirmations
#
# Legend:
#   [+] starting   [=] already done   [~] changed   [!] warn   [x] error
#
# Stages (each is idempotent):
#   1. Validate target device
#   2. Partition (if needed)
#   3. Format (if needed and safe)
#   4. Add to fstab + mount
#   5. Stop NAS services
#   6. Migrate data with rsync
#   7. Swap /srv/nas to a symlink onto the new disk
#   8. Restart services and verify
#   9. Lift the quota cap

set -euo pipefail

# ─── Config defaults ────────────────────────────────────────────────────────
TARGET_DEVICE="${1:-}"
MOUNT_POINT="${MOUNT_POINT:-/mnt/nas-storage}"
LABEL="${LABEL:-nas-data}"
NAS_ROOT="${NAS_ROOT:-/srv/nas}"
ENV_FILE="${ENV_FILE:-${NAS_ROOT}/config/supernote-sync.env}"
FORCE_FORMAT="${FORCE_FORMAT:-no}"
SKIP_MIGRATION="${SKIP_MIGRATION:-no}"
KEEP_OLD_DATA="${KEEP_OLD_DATA:-no}"
ASSUME_YES="${ASSUME_YES:-no}"

# ─── Helpers ────────────────────────────────────────────────────────────────
log()    { printf '\033[1;34m[+]\033[0m %s\n' "$*"; }
ok()     { printf '\033[1;32m[=]\033[0m %s\n' "$*"; }
change() { printf '\033[1;36m[~]\033[0m %s\n' "$*"; }
warn()   { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()    { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

CHANGES=0
mark_changed() { CHANGES=$((CHANGES + 1)); }

confirm() {
  local prompt="$1"
  if [[ "${ASSUME_YES}" == "yes" ]]; then
    log "  (auto-confirmed: ${prompt})"
    return 0
  fi
  read -r -p "  ${prompt} [y/N] " ans
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

usage() {
  cat <<EOF
Usage: sudo $0 <device>

  device   Whole disk to onboard, e.g. /dev/sda. NOT a partition (no /dev/sda1).

Examples:
  sudo $0 /dev/sda
  sudo FORCE_FORMAT=yes $0 /dev/sda
  sudo SKIP_MIGRATION=yes $0 /dev/sda     # fresh disk, no migration

Env vars: MOUNT_POINT, LABEL, NAS_ROOT, ENV_FILE, FORCE_FORMAT,
          SKIP_MIGRATION, KEEP_OLD_DATA, ASSUME_YES

This script is safe to re-run after a failure. Each stage detects
whether it has already completed.
EOF
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Run with sudo."
    exit 1
  fi
}

# ─── 1. Validate target device ──────────────────────────────────────────────
# Get the disk that hosts the root filesystem, so we never touch it.
root_disk() {
  local src
  src=$(findmnt -no SOURCE /)
  # Strip partition number if any. lsblk PKNAME gives the parent disk; if
  # empty, root IS a whole disk (rare but happens on minimal images).
  local parent
  parent=$(lsblk -no PKNAME "${src}" 2>/dev/null | head -1)
  if [[ -n "${parent}" ]]; then
    echo "${parent}"
  else
    basename "${src}"
  fi
}

validate_target() {
  log "Validating ${TARGET_DEVICE}…"

  if [[ -z "${TARGET_DEVICE}" ]]; then
    err "No device specified."
    usage
    exit 2
  fi

  # Refuse partitions — we want a whole disk so we control the partition table
  if [[ "${TARGET_DEVICE}" =~ [0-9]+$ ]]; then
    err "${TARGET_DEVICE} looks like a partition, not a disk."
    err "Pass the whole-disk path (e.g. /dev/sda, not /dev/sda1)."
    exit 2
  fi

  if [[ ! -b "${TARGET_DEVICE}" ]]; then
    err "${TARGET_DEVICE} is not a block device."
    exit 2
  fi

  # Most important check: don't let the user nuke their boot SSD
  local root_dev
  root_dev=$(root_disk)
  if [[ -n "${root_dev}" ]]; then
    local target_name
    target_name=$(basename "${TARGET_DEVICE}")
    if [[ "${target_name}" == "${root_dev}" ]]; then
      err "${TARGET_DEVICE} is the root disk (hosts /). Refusing to touch it."
      err "Onboard a SEPARATE drive, not the boot SSD."
      exit 2
    fi
  fi

  # Refuse a disk that's currently mounted somewhere (other than our target)
  local mounts
  mounts=$(lsblk -no MOUNTPOINTS "${TARGET_DEVICE}" 2>/dev/null | grep -v "^$" || true)
  if [[ -n "${mounts}" ]]; then
    # Filter out our intended mount — re-running should be fine
    local other_mounts
    other_mounts=$(echo "${mounts}" | grep -vF "${MOUNT_POINT}" || true)
    if [[ -n "${other_mounts}" ]]; then
      err "${TARGET_DEVICE} or its partitions are mounted at:"
      echo "${other_mounts}" | sed 's/^/    /' >&2
      err "Unmount before re-running."
      exit 2
    fi
  fi

  # Show device details before doing anything destructive
  log "  Target details:"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,UUID,MOUNTPOINTS "${TARGET_DEVICE}" | sed 's/^/    /'

  ok "Validation passed."
}

# ─── 2. Partition ───────────────────────────────────────────────────────────
target_partition() {
  # Convention: single partition, "p1" suffix for nvme/mmc, "1" otherwise
  case "${TARGET_DEVICE}" in
    *nvme*|*mmcblk*) echo "${TARGET_DEVICE}p1" ;;
    *) echo "${TARGET_DEVICE}1" ;;
  esac
}

setup_partition() {
  local part
  part=$(target_partition)
  log "Checking partition layout (target: ${part})…"

  # Already has a partition we expect? Done.
  if [[ -b "${part}" ]]; then
    ok "Partition ${part} already exists."
    return
  fi

  # Need to create one. Confirm first.
  warn "About to create a single GPT partition on ${TARGET_DEVICE}."
  warn "This will overwrite any existing partition table."
  if ! confirm "Proceed?"; then
    err "Aborted by user."
    exit 1
  fi

  # GPT, single ext4-typed partition spanning the disk
  sgdisk --zap-all "${TARGET_DEVICE}" >/dev/null
  sgdisk -n 1:0:0 -t 1:8300 -c 1:"${LABEL}" "${TARGET_DEVICE}" >/dev/null
  partprobe "${TARGET_DEVICE}"
  sleep 1

  if [[ ! -b "${part}" ]]; then
    err "Partition ${part} did not appear after partprobe."
    exit 1
  fi
  change "Created partition ${part}."
  mark_changed
}

# ─── 3. Format ──────────────────────────────────────────────────────────────
has_filesystem() {
  blkid -s TYPE -o value "$1" 2>/dev/null | grep -q .
}

setup_filesystem() {
  local part
  part=$(target_partition)
  log "Checking filesystem on ${part}…"

  if has_filesystem "${part}"; then
    local fs label_existing
    fs=$(blkid -s TYPE -o value "${part}")
    label_existing=$(blkid -s LABEL -o value "${part}" 2>/dev/null || echo "")

    if [[ "${FORCE_FORMAT}" != "yes" ]]; then
      ok "${part} already has ${fs} filesystem (label='${label_existing}'). Not reformatting."
      log "  (Set FORCE_FORMAT=yes to wipe — DESTRUCTIVE.)"
      return
    fi

    warn "FORCE_FORMAT=yes — wiping ${part} (${fs}, label='${label_existing}')."
    if ! confirm "Really destroy data on ${part}?"; then
      err "Aborted by user."
      exit 1
    fi
  fi

  log "Formatting ${part} as ext4 (label=${LABEL})…"
  mkfs.ext4 -F -L "${LABEL}" "${part}" >/dev/null
  change "Formatted ${part}."
  mark_changed
}

# ─── 4. Mount + fstab ───────────────────────────────────────────────────────
setup_mount() {
  local part uuid
  part=$(target_partition)
  uuid=$(blkid -s UUID -o value "${part}")
  log "Setting up mount at ${MOUNT_POINT}…"

  mkdir -p "${MOUNT_POINT}"

  # Already mounted from the right device?
  if mountpoint -q "${MOUNT_POINT}"; then
    local mounted_dev
    mounted_dev=$(findmnt -no SOURCE "${MOUNT_POINT}")
    if [[ "${mounted_dev}" == "${part}" ]]; then
      ok "${part} already mounted at ${MOUNT_POINT}."
    else
      err "${MOUNT_POINT} is mounted from ${mounted_dev}, not ${part}. Refusing to clobber."
      exit 1
    fi
  fi

  # fstab entry (anchored match on UUID)
  if grep -Eq "^UUID=${uuid}[[:space:]]" /etc/fstab; then
    ok "fstab already has entry for UUID=${uuid}."
  else
    echo "UUID=${uuid} ${MOUNT_POINT} ext4 defaults,noatime,nofail 0 2" >> /etc/fstab
    change "Added ${part} (UUID=${uuid}) to /etc/fstab."
    mark_changed
  fi

  if ! mountpoint -q "${MOUNT_POINT}"; then
    mount "${MOUNT_POINT}"
    change "Mounted ${part} at ${MOUNT_POINT}."
    mark_changed
  fi

  # Verify writability
  local probe="${MOUNT_POINT}/.write-test-$$"
  if ! touch "${probe}" 2>/dev/null; then
    err "${MOUNT_POINT} is not writable. Check permissions."
    exit 1
  fi
  rm -f "${probe}"
}

# ─── 5. Stop services before migration ──────────────────────────────────────
stop_services() {
  log "Stopping NAS services for safe migration…"
  local stopped=0
  for unit in supernote-sync.timer supernote-sync.service apache2; do
    if systemctl is-active --quiet "${unit}" 2>/dev/null; then
      systemctl stop "${unit}"
      change "Stopped ${unit}."
      stopped=$((stopped + 1))
      mark_changed
    fi
  done
  if (( stopped == 0 )); then
    ok "All NAS services already stopped."
  fi

  # Wait briefly for any in-flight writes to flush
  sync
  sleep 1
}

start_services() {
  log "Starting NAS services…"
  for unit in apache2 supernote-sync.timer; do
    if ! systemctl is-active --quiet "${unit}"; then
      systemctl start "${unit}"
      change "Started ${unit}."
      mark_changed
    else
      ok "${unit} already running."
    fi
  done
}

# ─── 6. Migrate data ────────────────────────────────────────────────────────
migrate_data() {
  local new_root="${MOUNT_POINT}/nas"
  log "Migrating data: ${NAS_ROOT} → ${new_root}"

  if [[ "${SKIP_MIGRATION}" == "yes" ]]; then
    warn "SKIP_MIGRATION=yes — leaving existing data on the boot SSD."
    mkdir -p "${new_root}"
    return
  fi

  # If NAS_ROOT is already a symlink to the new location, migration is done
  if [[ -L "${NAS_ROOT}" ]]; then
    local existing_target
    existing_target=$(readlink -f "${NAS_ROOT}")
    if [[ "${existing_target}" == "${new_root}" ]]; then
      ok "${NAS_ROOT} already points to ${new_root}. Migration appears complete."
      return
    else
      err "${NAS_ROOT} is a symlink to ${existing_target}, not ${new_root}."
      err "Manual intervention needed — refusing to mess with an existing symlink."
      exit 1
    fi
  fi

  if [[ ! -d "${NAS_ROOT}" ]]; then
    warn "${NAS_ROOT} does not exist; nothing to migrate. Creating empty target."
    mkdir -p "${new_root}"
    return
  fi

  mkdir -p "${new_root}"

  # Verify destination has room
  local need_kb avail_kb
  need_kb=$(du -sk "${NAS_ROOT}" | awk '{print $1}')
  avail_kb=$(df -k --output=avail "${MOUNT_POINT}" | tail -1)
  if (( avail_kb < need_kb * 105 / 100 )); then
    err "Destination has ${avail_kb}K available, need ~${need_kb}K (+5% slack)."
    exit 1
  fi
  log "  Source size: $(( need_kb / 1024 ))M, destination free: $(( avail_kb / 1024 ))M"

  # rsync: -a archive (perms/times/symlinks/etc), -H hardlinks (preserves
  # snapshot space savings), -A xattrs, -X ACLs, --info=progress2 for output.
  # Re-running rsync is itself idempotent — already-copied files skip.
  log "Running rsync (re-runnable; uses checksums on incomplete files)…"
  rsync -aHAX --info=progress2 --partial \
        "${NAS_ROOT}/" "${new_root}/"

  # Sanity check: file counts should match
  local src_count dst_count
  src_count=$(find "${NAS_ROOT}" -type f | wc -l)
  dst_count=$(find "${new_root}" -type f | wc -l)
  if (( src_count != dst_count )); then
    err "File count mismatch after rsync: source=${src_count}, dest=${dst_count}"
    err "NOT swapping the symlink. Investigate and re-run."
    exit 1
  fi
  ok "rsync verified: ${src_count} files copied."
  change "Migrated data to ${new_root}."
  mark_changed
}

# ─── 7. Swap the pointer ────────────────────────────────────────────────────
swap_symlink() {
  local new_root="${MOUNT_POINT}/nas"
  log "Swapping ${NAS_ROOT} to point at ${new_root}…"

  # Already a correct symlink?
  if [[ -L "${NAS_ROOT}" ]]; then
    local existing_target
    existing_target=$(readlink -f "${NAS_ROOT}")
    if [[ "${existing_target}" == "${new_root}" ]]; then
      ok "${NAS_ROOT} already symlinked to ${new_root}."
      return
    fi
  fi

  # Move the old directory aside so /srv/nas can become a symlink
  if [[ -d "${NAS_ROOT}" && ! -L "${NAS_ROOT}" ]]; then
    local stamp backup_path
    stamp=$(date +%Y%m%d-%H%M%S)
    backup_path="${NAS_ROOT}.old-${stamp}"
    mv "${NAS_ROOT}" "${backup_path}"
    change "Moved old data aside to ${backup_path}."
    mark_changed
    log "  (Will be deleted if KEEP_OLD_DATA=no, else kept as backup.)"
  fi

  ln -s "${new_root}" "${NAS_ROOT}"
  change "Symlinked ${NAS_ROOT} → ${new_root}."
  mark_changed
}

# ─── 8. Cleanup old data ────────────────────────────────────────────────────
cleanup_old_data() {
  # Match the dated backups our swap_symlink would have made
  local backups=()
  while IFS= read -r -d '' f; do
    backups+=("$f")
  done < <(find /srv -maxdepth 1 -name "$(basename ${NAS_ROOT}).old-*" -print0 2>/dev/null)

  if (( ${#backups[@]} == 0 )); then
    return
  fi

  if [[ "${KEEP_OLD_DATA}" == "yes" ]]; then
    log "KEEP_OLD_DATA=yes — leaving ${#backups[@]} backup(s) in place:"
    printf '    %s\n' "${backups[@]}"
    return
  fi

  warn "Found ${#backups[@]} old data backup(s):"
  printf '    %s\n' "${backups[@]}"
  if ! confirm "Delete them now?"; then
    log "  Leaving backups in place. Delete manually when you're confident in the migration."
    return
  fi
  for b in "${backups[@]}"; do
    rm -rf "${b}"
    change "Removed ${b}."
    mark_changed
  done
}

# ─── 9. Lift the quota ──────────────────────────────────────────────────────
lift_quota() {
  log "Lifting quota in ${ENV_FILE}…"

  if [[ ! -f "${ENV_FILE}" ]]; then
    warn "${ENV_FILE} not found; skipping quota update."
    return
  fi

  local current
  current=$(grep -E "^NAS_QUOTA_GB=" "${ENV_FILE}" | tail -1 | cut -d= -f2 || echo "")
  if [[ "${current}" == "0" ]]; then
    ok "NAS_QUOTA_GB is already 0 (disabled)."
    return
  fi

  # Use a temp file + atomic move to avoid partial writes
  local tmp
  tmp=$(mktemp)
  if grep -qE "^NAS_QUOTA_GB=" "${ENV_FILE}"; then
    sed 's/^NAS_QUOTA_GB=.*/NAS_QUOTA_GB=0/' "${ENV_FILE}" > "${tmp}"
  else
    cp "${ENV_FILE}" "${tmp}"
    echo "NAS_QUOTA_GB=0" >> "${tmp}"
  fi
  chmod --reference="${ENV_FILE}" "${tmp}"
  chown --reference="${ENV_FILE}" "${tmp}"
  mv "${tmp}" "${ENV_FILE}"
  change "Set NAS_QUOTA_GB=0 (was ${current})."
  mark_changed
}

# ─── 10. Verify ─────────────────────────────────────────────────────────────
verify() {
  log "Verifying final state…"
  local issues=0

  if [[ ! -L "${NAS_ROOT}" ]]; then
    err "  ${NAS_ROOT} is not a symlink."
    issues=$((issues + 1))
  else
    local tgt; tgt=$(readlink -f "${NAS_ROOT}")
    if [[ "${tgt}" != "${MOUNT_POINT}/nas" ]]; then
      err "  ${NAS_ROOT} points to ${tgt}, expected ${MOUNT_POINT}/nas"
      issues=$((issues + 1))
    else
      ok "  Symlink correct."
    fi
  fi

  if mountpoint -q "${MOUNT_POINT}"; then
    ok "  ${MOUNT_POINT} is mounted."
  else
    err "  ${MOUNT_POINT} is not mounted!"
    issues=$((issues + 1))
  fi

  if [[ -d "${NAS_ROOT}/shares/supernote" ]]; then
    ok "  Supernote share visible through symlink."
  else
    warn "  Supernote share dir missing — first-time setup, or migration skipped?"
  fi

  if systemctl is-active --quiet apache2; then
    ok "  Apache running."
  else
    err "  Apache is not running."
    issues=$((issues + 1))
  fi

  if (( issues > 0 )); then
    err "Verification found ${issues} issue(s). Investigate before considering the migration complete."
    return 1
  fi
}

# ─── Summary ────────────────────────────────────────────────────────────────
print_summary() {
  local df_line
  df_line=$(df -h "${MOUNT_POINT}" | tail -1)
  cat <<EOF

────────────────────────────────────────────────────────
  Drive onboarding complete. ${CHANGES} change(s) this run.

  New disk:   ${TARGET_DEVICE} → ${MOUNT_POINT}
  Usage:      ${df_line}
  NAS root:   ${NAS_ROOT} → $(readlink -f ${NAS_ROOT} 2>/dev/null || echo '(not a symlink)')

  What's different now:
    - All NAS data lives on the new disk
    - The quota check is disabled (you have a dedicated disk)
    - Services restarted and verified

  Next steps:
    - Run \`systemctl status supernote-sync.timer apache2\` to confirm
    - If KEEP_OLD_DATA=no and you confirmed deletion: backups are gone.
      If still present, delete /srv/nas.old-* once you're confident.
────────────────────────────────────────────────────────
EOF
}

# ─── Main ───────────────────────────────────────────────────────────────────
main() {
  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
  fi

  if [[ -z "${TARGET_DEVICE}" ]]; then
    err "No device specified."
    usage
    exit 2
  fi

  require_root
  validate_target

  # Need sgdisk and rsync — install if missing (only after we know we're proceeding)
  local need_install=()
  command -v sgdisk >/dev/null || need_install+=(gdisk)
  command -v rsync  >/dev/null || need_install+=(rsync)
  if (( ${#need_install[@]} > 0 )); then
    log "Installing prerequisites: ${need_install[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_install[@]}"
  fi

  setup_partition
  setup_filesystem
  setup_mount
  stop_services
  migrate_data
  swap_symlink
  cleanup_old_data
  lift_quota
  start_services
  verify
  print_summary
}

main "$@"
