#!/usr/bin/env bash
# setup-nas.sh — Raspberry Pi 5 home NAS with WebDAV
#
# Generic NAS scaffolding (shares, users, Apache + mod_dav over HTTPS)
# with a Supernote-shaped share ready for the puller service.
#
# Idempotent and change-aware: every step detects whether it has already
# been done. A summary at the end reports what was new vs unchanged.
#
# Legend in output:
#   [+] starting a step
#   [=] already done, no action
#   [~] changed something this run
#   [!] warning
#   [x] error
#
# Usage: sudo ./setup-nas.sh

set -euo pipefail

# --- Configuration ----------------------------------------------------------
# Override any of these by exporting before running, e.g.:
#   STORAGE_DEVICE=/dev/sdb1 sudo -E ./setup-nas.sh

NAS_ROOT="${NAS_ROOT:-/srv/nas}"
NAS_QUOTA_GB="${NAS_QUOTA_GB:-128}"     # soft cap; 0 disables the check
STORAGE_DEVICE="${STORAGE_DEVICE:-}"    # leave empty to use root FS (boot SSD)
STORAGE_MOUNT="${STORAGE_MOUNT:-/mnt/storage}"
FORMAT_DEVICE="${FORMAT_DEVICE:-no}"    # set to "yes" to format if no FS present
FORCE_FORMAT="${FORCE_FORMAT:-no}"      # set to "yes" to reformat even if FS exists (DESTRUCTIVE)
WEBDAV_USER="${WEBDAV_USER:-nasuser}"
WEBDAV_PORT="${WEBDAV_PORT:-8443}"            # HTTPS port
WEBDAV_HTTP_PORT="${WEBDAV_HTTP_PORT:-8080}"  # HTTP port (for clients that won't accept self-signed certs, e.g. Supernote NetVirtualDisk)
WEBDAV_ENABLE_HTTP="${WEBDAV_ENABLE_HTTP:-yes}"
SERVER_NAME="${SERVER_NAME:-$(hostname).local}"

# Samba (SMB/CIFS) — native NAS access for Finder/Explorer
ENABLE_SMB="${ENABLE_SMB:-yes}"
SMB_USER="${SMB_USER:-${WEBDAV_USER}}"
SMB_PASSWORD="${SMB_PASSWORD:-${WEBDAV_PASSWORD:-}}"

# File Browser — web GUI for managing files
ENABLE_FILEBROWSER="${ENABLE_FILEBROWSER:-yes}"
FILEBROWSER_PORT="${FILEBROWSER_PORT:-8090}"
FILEBROWSER_ADMIN="${FILEBROWSER_ADMIN:-${WEBDAV_USER}}"
FILEBROWSER_PASSWORD="${FILEBROWSER_PASSWORD:-${WEBDAV_PASSWORD:-}}"
SKIP_APT_UPDATE="${SKIP_APT_UPDATE:-no}"

SHARES=("supernote" "media" "documents")
REQUIRED_PACKAGES=(apache2 apache2-utils python3 python3-venv python3-pip
                   curl ca-certificates ssl-cert rsync)
[[ "${ENABLE_SMB}" == "yes" ]] && REQUIRED_PACKAGES+=(samba samba-common-bin smbclient)

# --- Helpers ----------------------------------------------------------------
log()    { printf '\033[1;34m[+]\033[0m %s\n' "$*"; }
ok()     { printf '\033[1;32m[=]\033[0m %s\n' "$*"; }   # already done
change() { printf '\033[1;36m[~]\033[0m %s\n' "$*"; }   # changed this run
warn()   { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()    { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

# Change counters for the final summary
CHANGES=0
UNCHANGED=0
mark_changed()   { CHANGES=$((CHANGES + 1)); }
mark_unchanged() { UNCHANGED=$((UNCHANGED + 1)); }

# Track whether Apache needs a restart
APACHE_CONFIG_CHANGED=no

require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Run with sudo."
    exit 1
  fi
}

# --- 0. Pre-flight checks ---------------------------------------------------
preflight() {
  log "Pre-flight checks…"

  if ! command -v apt-get >/dev/null; then
    err "This script requires an apt-based distro (Debian/Raspberry Pi OS/Ubuntu)."
    err "Detected: $(grep ^NAME= /etc/os-release 2>/dev/null || uname -a)"
    exit 1
  fi

  local arch
  arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
  log "  Architecture: ${arch}"

  if [[ -r /proc/device-tree/model ]]; then
    local model
    model=$(tr -d '\0' < /proc/device-tree/model)
    log "  Hardware:     ${model}"
  fi

  if ! command -v systemctl >/dev/null; then
    err "systemd not found. This script requires systemd."
    exit 1
  fi

  if ! ping -c1 -W2 deb.debian.org >/dev/null 2>&1 && \
     ! ping -c1 -W2 archive.raspberrypi.org >/dev/null 2>&1; then
    warn "Couldn't reach package mirrors. apt may fail."
  fi

  ok "Pre-flight passed."
}

# --- 1. Packages ------------------------------------------------------------
pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

install_packages() {
  log "Checking required packages…"
  local missing=()
  for pkg in "${REQUIRED_PACKAGES[@]}"; do
    if ! pkg_installed "$pkg"; then
      missing+=("$pkg")
    fi
  done

  if (( ${#missing[@]} == 0 )); then
    ok "All required packages already installed."
    mark_unchanged
    return
  fi

  log "Missing: ${missing[*]}"
  export DEBIAN_FRONTEND=noninteractive

  if [[ "${SKIP_APT_UPDATE}" != "yes" ]]; then
    log "Running apt-get update…"
    apt-get update -qq
  fi
  apt-get install -y -qq "${missing[@]}"
  change "Installed ${#missing[@]} package(s): ${missing[*]}"
  mark_changed
}

# --- 2. Storage -------------------------------------------------------------
has_filesystem() {
  blkid -s TYPE -o value "$1" 2>/dev/null | grep -q .
}

setup_storage_boot_ssd() {
  log "Using boot SSD for NAS storage."
  local avail_gb buffer_gb required_gb
  avail_gb=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
  buffer_gb=20
  required_gb=$((NAS_QUOTA_GB + buffer_gb))
  if (( avail_gb < required_gb )); then
    err "Only ${avail_gb}G free on /; need at least ${required_gb}G (${NAS_QUOTA_GB}G NAS + ${buffer_gb}G OS buffer)."
    err "Set NAS_QUOTA_GB lower, or add an external drive via STORAGE_DEVICE."
    exit 1
  fi
  ok "Root FS has ${avail_gb}G free; ${NAS_QUOTA_GB}G reserved for NAS."
  mark_unchanged
}

setup_storage_external() {
  log "Setting up external storage at ${STORAGE_MOUNT}…"

  if [[ ! -b "${STORAGE_DEVICE}" ]]; then
    err "${STORAGE_DEVICE} not found. Plug it in, or unset STORAGE_DEVICE to use the boot SSD."
    exit 1
  fi

  mkdir -p "${STORAGE_MOUNT}"

  # Already mounted? Verify it's the right device.
  if mountpoint -q "${STORAGE_MOUNT}"; then
    local mounted_dev
    mounted_dev=$(findmnt -no SOURCE "${STORAGE_MOUNT}")
    if [[ "${mounted_dev}" == "${STORAGE_DEVICE}" ]]; then
      ok "${STORAGE_DEVICE} already mounted at ${STORAGE_MOUNT}."
      mark_unchanged
      return
    else
      err "${STORAGE_MOUNT} is mounted from ${mounted_dev}, not ${STORAGE_DEVICE}. Refusing to clobber."
      exit 1
    fi
  fi

  # Decide whether to format. CRITICAL: never destroy an existing FS unless
  # FORCE_FORMAT=yes is set in addition to FORMAT_DEVICE=yes.
  if [[ "${FORMAT_DEVICE}" == "yes" ]]; then
    if has_filesystem "${STORAGE_DEVICE}"; then
      if [[ "${FORCE_FORMAT}" != "yes" ]]; then
        local existing_fs
        existing_fs=$(blkid -s TYPE -o value "${STORAGE_DEVICE}")
        ok "${STORAGE_DEVICE} already has a ${existing_fs} filesystem; not reformatting."
        log "  (Set FORCE_FORMAT=yes to wipe it — DESTRUCTIVE.)"
      else
        warn "FORCE_FORMAT=yes — wiping ${STORAGE_DEVICE} in 10 seconds. Ctrl-C to abort."
        sleep 10
        mkfs.ext4 -F "${STORAGE_DEVICE}"
        change "Reformatted ${STORAGE_DEVICE}."
        mark_changed
      fi
    else
      log "No filesystem on ${STORAGE_DEVICE}; creating ext4."
      mkfs.ext4 -F "${STORAGE_DEVICE}"
      change "Created ext4 on ${STORAGE_DEVICE}."
      mark_changed
    fi
  fi

  if ! has_filesystem "${STORAGE_DEVICE}"; then
    err "No filesystem on ${STORAGE_DEVICE}. Re-run with FORMAT_DEVICE=yes to create one."
    exit 1
  fi

  local uuid
  uuid="$(blkid -s UUID -o value "${STORAGE_DEVICE}")"

  # Anchored, whitespace-aware match so we don't false-positive on substrings
  if grep -Eq "^UUID=${uuid}[[:space:]]" /etc/fstab; then
    ok "fstab already has entry for UUID=${uuid}."
  else
    echo "UUID=${uuid} ${STORAGE_MOUNT} ext4 defaults,noatime,nofail 0 2" >> /etc/fstab
    change "Added ${STORAGE_DEVICE} (UUID=${uuid}) to /etc/fstab."
    mark_changed
  fi

  mount "${STORAGE_MOUNT}"
  change "Mounted ${STORAGE_DEVICE} at ${STORAGE_MOUNT}."
  mark_changed
}

setup_storage() {
  if [[ -z "${STORAGE_DEVICE}" ]]; then
    setup_storage_boot_ssd
  else
    setup_storage_external
  fi
}

# --- 3. NAS directory layout ------------------------------------------------
setup_layout() {
  log "Ensuring NAS layout at ${NAS_ROOT}…"

  # If external storage is mounted, prefer placing NAS_ROOT on it via symlink
  if mountpoint -q "${STORAGE_MOUNT}" 2>/dev/null && [[ "${NAS_ROOT}" == "/srv/nas" ]]; then
    mkdir -p "${STORAGE_MOUNT}/nas"
    if [[ -L /srv/nas ]]; then
      local target
      target=$(readlink /srv/nas)
      if [[ "${target}" == "${STORAGE_MOUNT}/nas" ]]; then
        ok "/srv/nas already symlinked to ${STORAGE_MOUNT}/nas."
      else
        warn "/srv/nas symlinks to ${target}; leaving alone."
      fi
    elif [[ -d /srv/nas ]]; then
      warn "/srv/nas exists as a directory; not converting to symlink. Move contents manually."
    else
      ln -s "${STORAGE_MOUNT}/nas" /srv/nas
      change "Symlinked /srv/nas ? ${STORAGE_MOUNT}/nas."
      mark_changed
    fi
  fi

  # Top-level + share + Supernote dirs — only create what's missing
  local created=0
  local d
  for d in shares config services logs; do
    if [[ ! -d "${NAS_ROOT}/${d}" ]]; then
      mkdir -p "${NAS_ROOT}/${d}"
      created=$((created + 1))
    fi
  done
  for d in "${SHARES[@]}"; do
    if [[ ! -d "${NAS_ROOT}/shares/${d}" ]]; then
      mkdir -p "${NAS_ROOT}/shares/${d}"
      created=$((created + 1))
    fi
  done
  for d in current snapshots inbox; do
    if [[ ! -d "${NAS_ROOT}/shares/supernote/${d}" ]]; then
      mkdir -p "${NAS_ROOT}/shares/supernote/${d}"
      created=$((created + 1))
    fi
  done

  if (( created > 0 )); then
    change "Created ${created} directory/directories."
    mark_changed
  else
    ok "All directories already present."
    mark_unchanged
  fi

  # Ownership/permissions — only fix what's actually wrong
  local owner_fixed=0 perm_fixed=0
  while IFS= read -r -d '' path; do
    local owner
    owner=$(stat -c '%U:%G' "${path}")
    if [[ "${owner}" != "www-data:www-data" ]]; then
      chown www-data:www-data "${path}"
      owner_fixed=$((owner_fixed + 1))
    fi
    if [[ -d "${path}" ]]; then
      local mode
      mode=$(stat -c '%a' "${path}")
      if [[ "${mode}" != "775" ]]; then
        chmod 775 "${path}"
        perm_fixed=$((perm_fixed + 1))
      fi
    fi
  done < <(find "${NAS_ROOT}/shares" -print0)

  if (( owner_fixed > 0 )); then
    change "Fixed ownership on ${owner_fixed} path(s)."
    mark_changed
  fi
  if (( perm_fixed > 0 )); then
    change "Fixed permissions on ${perm_fixed} path(s)."
    mark_changed
  fi
  if (( owner_fixed == 0 && perm_fixed == 0 )); then
    ok "Ownership and permissions already correct."
  fi
}

# --- 4. WebDAV user ---------------------------------------------------------
setup_webdav_user() {
  local htpasswd_file="${NAS_ROOT}/config/webdav.htpasswd"
  log "Checking WebDAV user '${WEBDAV_USER}'…"

  if [[ -f "${htpasswd_file}" ]] && grep -q "^${WEBDAV_USER}:" "${htpasswd_file}"; then
    ok "User '${WEBDAV_USER}' already configured."
    log "  To change password: htpasswd ${htpasswd_file} ${WEBDAV_USER}"
    mark_unchanged
    return
  fi

  local create_flag="-c"
  [[ -f "${htpasswd_file}" ]] && create_flag=""

  if [[ -z "${WEBDAV_PASSWORD:-}" ]]; then
    warn "WEBDAV_PASSWORD not set — prompting interactively."
    htpasswd ${create_flag} "${htpasswd_file}" "${WEBDAV_USER}"
  else
    htpasswd -b ${create_flag} "${htpasswd_file}" "${WEBDAV_USER}" "${WEBDAV_PASSWORD}"
  fi
  chown www-data:www-data "${htpasswd_file}"
  chmod 640 "${htpasswd_file}"
  change "Added WebDAV user '${WEBDAV_USER}'."
  mark_changed
}

# --- 5. Apache + mod_dav ----------------------------------------------------
setup_apache() {
  log "Configuring Apache (HTTPS:${WEBDAV_PORT}$([ "${WEBDAV_ENABLE_HTTP}" = "yes" ] && echo ", HTTP:${WEBDAV_HTTP_PORT}"))…"

  # Modules — find which are missing first
  local needed=(dav dav_fs auth_basic authn_file ssl headers)
  local to_enable=()
  local m
  for m in "${needed[@]}"; do
    if ! apache2ctl -M 2>/dev/null | grep -q "${m}_module"; then
      to_enable+=("$m")
    fi
  done
  if (( ${#to_enable[@]} > 0 )); then
    a2enmod -q "${to_enable[@]}"
    change "Enabled Apache modules: ${to_enable[*]}."
    APACHE_CONFIG_CHANGED=yes
    mark_changed
  else
    ok "All required Apache modules already enabled."
  fi

  # DAV lock dir
  if [[ ! -d /var/lib/apache2/dav ]]; then
    mkdir -p /var/lib/apache2/dav
    chown www-data:www-data /var/lib/apache2/dav
    change "Created /var/lib/apache2/dav."
    APACHE_CONFIG_CHANGED=yes
    mark_changed
  fi

  # Listen directives — one per active port
  local ports_to_listen=("${WEBDAV_PORT}")
  [[ "${WEBDAV_ENABLE_HTTP}" == "yes" ]] && ports_to_listen+=("${WEBDAV_HTTP_PORT}")
  local p
  for p in "${ports_to_listen[@]}"; do
    if grep -Eq "^Listen[[:space:]]+${p}\b" /etc/apache2/ports.conf; then
      ok "Apache already listens on ${p}."
    else
      echo "Listen ${p}" >> /etc/apache2/ports.conf
      change "Added 'Listen ${p}' to ports.conf."
      APACHE_CONFIG_CHANGED=yes
      mark_changed
    fi
  done

  # Site config — write to temp, compare, only replace if different.
  # Both vhosts share the same <Directory> directives via a shared snippet.
  local site_file=/etc/apache2/sites-available/nas-webdav.conf
  local tmp_file
  tmp_file=$(mktemp)

  # Common directives — defined once, included by each vhost via a Location block
  local common_directives="    DocumentRoot ${NAS_ROOT}/shares

    Alias /webdav ${NAS_ROOT}/shares

    <Directory ${NAS_ROOT}/shares>
        Dav On
        Options Indexes FollowSymLinks
        AllowOverride None

        AuthType Basic
        AuthName \"NAS WebDAV\"
        AuthUserFile ${NAS_ROOT}/config/webdav.htpasswd
        Require valid-user

        DirectorySlash Off
    </Directory>"

  {
    echo "DavLockDB /var/lib/apache2/dav/DavLock"
    echo ""
    echo "# HTTPS virtual host (recommended for trusted clients with a real cert)"
    echo "<VirtualHost *:${WEBDAV_PORT}>"
    echo "    ServerName ${SERVER_NAME}"
    echo "    ServerAdmin webmaster@localhost"
    echo ""
    echo "    SSLEngine on"
    echo "    SSLCertificateFile    /etc/ssl/certs/ssl-cert-snakeoil.pem"
    echo "    SSLCertificateKeyFile /etc/ssl/private/ssl-cert-snakeoil.key"
    echo ""
    echo "${common_directives}"
    echo ""
    echo "    ErrorLog  \${APACHE_LOG_DIR}/nas-webdav-https-error.log"
    echo "    CustomLog \${APACHE_LOG_DIR}/nas-webdav-https-access.log combined"
    echo "</VirtualHost>"

    if [[ "${WEBDAV_ENABLE_HTTP}" == "yes" ]]; then
      echo ""
      echo "# HTTP virtual host (for clients that won't accept self-signed certs,"
      echo "# e.g. Supernote NetVirtualDisk on a trusted local network)."
      echo "<VirtualHost *:${WEBDAV_HTTP_PORT}>"
      echo "    ServerName ${SERVER_NAME}"
      echo "    ServerAdmin webmaster@localhost"
      echo ""
      echo "${common_directives}"
      echo ""
      echo "    ErrorLog  \${APACHE_LOG_DIR}/nas-webdav-http-error.log"
      echo "    CustomLog \${APACHE_LOG_DIR}/nas-webdav-http-access.log combined"
      echo "</VirtualHost>"
    fi
  } > "${tmp_file}"

  if [[ -f "${site_file}" ]] && cmp -s "${tmp_file}" "${site_file}"; then
    ok "Apache site config already up to date."
    rm -f "${tmp_file}"
  else
    mv "${tmp_file}" "${site_file}"
    chmod 644 "${site_file}"
    change "Wrote ${site_file}."
    APACHE_CONFIG_CHANGED=yes
    mark_changed
  fi

  # Enable our site, disable default
  if [[ ! -L /etc/apache2/sites-enabled/nas-webdav.conf ]]; then
    a2ensite -q nas-webdav.conf
    change "Enabled nas-webdav site."
    APACHE_CONFIG_CHANGED=yes
    mark_changed
  fi
  if [[ -L /etc/apache2/sites-enabled/000-default.conf ]]; then
    a2dissite -q 000-default.conf
    change "Disabled default Apache site."
    APACHE_CONFIG_CHANGED=yes
    mark_changed
  fi

  if ! apache2ctl configtest >/dev/null 2>&1; then
    err "Apache config invalid. Running configtest for details:"
    apache2ctl configtest
    exit 1
  fi

  # Only restart if something actually changed
  if [[ "${APACHE_CONFIG_CHANGED}" == "yes" ]]; then
    systemctl restart apache2
    change "Restarted apache2."
  else
    if ! systemctl is-active --quiet apache2; then
      systemctl start apache2
      change "Started apache2 (was not running)."
      mark_changed
    else
      ok "Apache already running with current config."
    fi
  fi
}

# --- 6. Samba (SMB/CIFS) ----------------------------------------------------
setup_samba() {
  if [[ "${ENABLE_SMB}" != "yes" ]]; then
    ok "Samba disabled by ENABLE_SMB=${ENABLE_SMB}; skipping."
    mark_unchanged
    return
  fi

  log "Configuring Samba (SMB/CIFS) shares…"

  # Unix user must exist before we can add it to Samba's passdb. Make a
  # system user with no shell/home if we don't already have one.
  if ! id -u "${SMB_USER}" >/dev/null 2>&1; then
    adduser --system --no-create-home --shell /usr/sbin/nologin \
            --group "${SMB_USER}" >/dev/null
    change "Created system user ${SMB_USER}."
    mark_changed
  else
    ok "System user ${SMB_USER} exists."
  fi

  # Samba password (separate database from unix passwords)
  if pdbedit -L 2>/dev/null | grep -q "^${SMB_USER}:"; then
    ok "Samba user '${SMB_USER}' already in passdb."
  else
    if [[ -z "${SMB_PASSWORD}" ]]; then
      warn "SMB_PASSWORD not set — prompting interactively for Samba password."
      smbpasswd -a "${SMB_USER}"
    else
      (echo "${SMB_PASSWORD}"; echo "${SMB_PASSWORD}") | smbpasswd -a -s "${SMB_USER}" >/dev/null
    fi
    smbpasswd -e "${SMB_USER}" >/dev/null
    change "Added Samba user '${SMB_USER}'."
    mark_changed
  fi

  # Build our share config. We append a marker-bounded block to smb.conf
  # rather than touching the rest of the file — easy to detect and replace.
  local marker_start="# === NAS shares (managed by setup-nas.sh) — DO NOT EDIT ==="
  local marker_end="# === end NAS shares ==="
  local desired_block tmp_block
  tmp_block=$(mktemp)
  {
    echo "${marker_start}"
    local share
    for share in "${SHARES[@]}"; do
      cat <<EOF
[${share}]
   comment = NAS — ${share}
   path = ${NAS_ROOT}/shares/${share}
   browseable = yes
   read only = no
   valid users = ${SMB_USER}
   force user = www-data
   force group = www-data
   create mask = 0664
   directory mask = 0775
   vfs objects = catia fruit streams_xattr
EOF
    done
    echo "${marker_end}"
  } > "${tmp_block}"

  # Extract any existing block to compare
  local existing_block
  existing_block=$(mktemp)
  awk "/${marker_start}/,/${marker_end}/" /etc/samba/smb.conf > "${existing_block}" 2>/dev/null || true

  if cmp -s "${tmp_block}" "${existing_block}"; then
    ok "Samba share config already current."
    rm -f "${tmp_block}" "${existing_block}"
  else
    # Strip any old block, then append the new one
    if grep -q "${marker_start}" /etc/samba/smb.conf; then
      sed -i "/${marker_start}/,/${marker_end}/d" /etc/samba/smb.conf
    fi
    echo "" >> /etc/samba/smb.conf
    cat "${tmp_block}" >> /etc/samba/smb.conf
    rm -f "${tmp_block}" "${existing_block}"
    change "Wrote Samba share definitions to /etc/samba/smb.conf."
    mark_changed

    # Validate config before restarting
    if ! testparm -s /etc/samba/smb.conf >/dev/null 2>&1; then
      err "Samba config invalid. Running testparm for details:"
      testparm -s /etc/samba/smb.conf
      exit 1
    fi

    systemctl restart smbd nmbd
    change "Restarted smbd and nmbd."
  fi

  # Ensure smbd is enabled and running
  if ! systemctl is-enabled --quiet smbd; then
    systemctl enable --now smbd nmbd
    change "Enabled smbd and nmbd."
    mark_changed
  elif ! systemctl is-active --quiet smbd; then
    systemctl start smbd nmbd
    change "Started smbd and nmbd."
    mark_changed
  else
    ok "smbd already running."
  fi
}

# --- 7. File Browser (web GUI) ----------------------------------------------
install_filebrowser() {
  if [[ "${ENABLE_FILEBROWSER}" != "yes" ]]; then
    ok "File Browser disabled by ENABLE_FILEBROWSER=${ENABLE_FILEBROWSER}; skipping."
    mark_unchanged
    return
  fi

  # Pin to a known-good version. v2.43+ shipped a Vue Router rewrite that has
  # an "e.params.catchAll is undefined" regression preventing the UI from
  # loading. v2.42.0 is the last working version as of this script.
  local fb_version="${FILEBROWSER_VERSION:-v2.42.0}"

  log "Installing File Browser ${fb_version} on port ${FILEBROWSER_PORT}…"

  local bin=/usr/local/bin/filebrowser
  local db_dir=/var/lib/filebrowser
  local db="${db_dir}/filebrowser.db"

  # Detect architecture for the right release tarball
  local arch fb_arch
  arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
  case "${arch}" in
    arm64|aarch64) fb_arch="linux-arm64" ;;
    amd64|x86_64)  fb_arch="linux-amd64" ;;
    armhf|armv7l)  fb_arch="linux-armv7" ;;
    *) err "Unsupported architecture for File Browser: ${arch}"; exit 1 ;;
  esac

  # Check if we have the right version already
  local installed_version=""
  if [[ -x "${bin}" ]]; then
    installed_version=$("${bin}" version 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)
  fi

  if [[ "${installed_version}" == "${fb_version}" ]]; then
    ok "filebrowser ${fb_version} already installed at ${bin}."
  else
    if [[ -n "${installed_version}" ]]; then
      log "  Replacing ${installed_version} with ${fb_version}…"
    else
      log "  Downloading filebrowser ${fb_version} (${fb_arch})…"
    fi
    local tmpdir
    tmpdir=$(mktemp -d)
    local url="https://github.com/filebrowser/filebrowser/releases/download/${fb_version}/${fb_arch}-filebrowser.tar.gz"
    if ! curl -fsSL "${url}" -o "${tmpdir}/fb.tar.gz"; then
      err "Failed to download filebrowser from ${url}"
      rm -rf "${tmpdir}"
      exit 1
    fi
    tar -xzf "${tmpdir}/fb.tar.gz" -C "${tmpdir}" filebrowser
    # If a different version is running, stop it before replacing the binary
    if systemctl is-active --quiet filebrowser.service 2>/dev/null; then
      systemctl stop filebrowser.service
    fi
    install -m 0755 "${tmpdir}/filebrowser" "${bin}"
    rm -rf "${tmpdir}"
    change "Installed filebrowser ${fb_version} at ${bin}."
    mark_changed
  fi

  # Database dir
  if [[ ! -d "${db_dir}" ]]; then
    mkdir -p "${db_dir}"
    chown www-data:www-data "${db_dir}"
    change "Created ${db_dir}."
    mark_changed
  fi

  # CRITICAL: BoltDB allows only one process to hold the database file at a
  # time. If filebrowser.service is running, any CLI call to read/write the DB
  # will block until "Error: timeout". We stop the service for the duration of
  # any DB work, then start it again at the end.
  local fb_was_running=no
  if systemctl list-unit-files filebrowser.service >/dev/null 2>&1 \
     && systemctl is-active --quiet filebrowser.service; then
    log "  Stopping filebrowser.service to release the database lock…"
    systemctl stop filebrowser.service
    fb_was_running=yes
  fi

  # Initialize database if missing
  if [[ ! -f "${db}" ]]; then
    sudo -u www-data "${bin}" -d "${db}" config init >/dev/null
    sudo -u www-data "${bin}" -d "${db}" config set \
      --address 0.0.0.0 \
      --port "${FILEBROWSER_PORT}" \
      --root "${NAS_ROOT}/shares" \
      --log "${NAS_ROOT}/logs/filebrowser.log" >/dev/null
    change "Initialized File Browser database."
    mark_changed
  else
    ok "File Browser database already exists at ${db}."
  fi

  # Admin user — only create if missing. Match exactly on the Username column
  # (column 2), not anywhere in the row, so partial substring hits don't lie.
  if sudo -u www-data "${bin}" -d "${db}" users ls 2>/dev/null \
       | awk 'NR>1 {print $2}' | grep -Fxq "${FILEBROWSER_ADMIN}"; then
    ok "File Browser admin '${FILEBROWSER_ADMIN}' already configured."
  else
    if [[ -z "${FILEBROWSER_PASSWORD}" ]]; then
      warn "FILEBROWSER_PASSWORD not set — prompting interactively."
      printf 'File Browser admin password: '
      read -rs FILEBROWSER_PASSWORD
      echo
    fi
    sudo -u www-data "${bin}" -d "${db}" users add \
      "${FILEBROWSER_ADMIN}" "${FILEBROWSER_PASSWORD}" --perm.admin >/dev/null
    change "Created File Browser admin user '${FILEBROWSER_ADMIN}'."
    mark_changed
  fi

  # systemd unit. Plain ASCII only in Description and comments — some systemd
  # parsers reject non-UTF-8 bytes and sed transformations can mangle multi-byte
  # characters silently.
  local unit_file=/etc/systemd/system/filebrowser.service
  local tmp_unit
  tmp_unit=$(mktemp)
  cat > "${tmp_unit}" <<EOF
[Unit]
Description=File Browser - web GUI for NAS
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=www-data
Group=www-data
ExecStart=${bin} -d ${db}
Restart=on-failure
RestartSec=5

# Hardening
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
ReadWritePaths=${NAS_ROOT} ${db_dir}

[Install]
WantedBy=multi-user.target
EOF

  # Validate before installing so we catch a bad unit early
  if ! systemd-analyze verify "${tmp_unit}" 2>&1; then
    err "Generated filebrowser.service failed validation:"
    cat "${tmp_unit}" >&2
    rm -f "${tmp_unit}"
    exit 1
  fi

  local unit_changed=no
  if [[ -f "${unit_file}" ]] && cmp -s "${tmp_unit}" "${unit_file}"; then
    ok "filebrowser.service already current."
    rm -f "${tmp_unit}"
  else
    mv "${tmp_unit}" "${unit_file}"
    chmod 644 "${unit_file}"
    systemctl daemon-reload
    unit_changed=yes
    change "Installed filebrowser.service."
    mark_changed
  fi

  # Enable + start (or restart if we stopped it earlier, or if unit changed)
  if ! systemctl is-enabled --quiet filebrowser.service 2>/dev/null; then
    systemctl enable filebrowser.service >/dev/null 2>&1
    change "Enabled filebrowser.service."
    mark_changed
  fi

  if [[ "${fb_was_running}" == "yes" || "${unit_changed}" == "yes" ]] \
     || ! systemctl is-active --quiet filebrowser.service; then
    systemctl start filebrowser.service
    # Confirm it stayed up — sometimes a config error kills it on launch
    sleep 1
    if systemctl is-active --quiet filebrowser.service; then
      change "Started filebrowser.service."
      mark_changed
    else
      err "filebrowser.service failed to start. Check: journalctl -u filebrowser.service -n 30"
      exit 1
    fi
  else
    ok "filebrowser.service already running."
  fi
}

# --- 8. Install Supernote puller service ------------------------------------
file_differs() {
  # 0 (true) if dst is missing or differs from src
  [[ ! -f "$2" ]] || ! cmp -s "$1" "$2"
}

install_supernote_puller() {
  log "Installing Supernote puller…"
  local svc_dir="${NAS_ROOT}/services/supernote-puller"
  local cfg="${NAS_ROOT}/config/supernote-sync.env"
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

  mkdir -p "${svc_dir}"

  # Puller script
  local src="${here}/../services/supernote_sync.py"
  local dst="${svc_dir}/supernote_sync.py"
  if [[ ! -f "${src}" ]]; then
    warn "supernote_sync.py not found at ${src} — skipping."
  elif file_differs "${src}" "${dst}"; then
    install -m 0755 "${src}" "${dst}"
    change "Updated ${dst}."
    mark_changed
  else
    ok "Puller script already up to date."
  fi

  # Env file — never clobber edits
  if [[ ! -f "${cfg}" ]]; then
    cat > "${cfg}" <<EOF
# Supernote sync configuration
# Edit MANTA_HOST to match your device's IP shown by Browse & Access.

MANTA_HOST=192.168.1.50
MANTA_PORT=8089
SYNC_TARGET=${NAS_ROOT}/shares/supernote/current
SNAPSHOT_DIR=${NAS_ROOT}/shares/supernote/snapshots
SNAPSHOT_RETENTION_DAYS=30
LOG_FILE=${NAS_ROOT}/logs/supernote-sync.log

# Soft cap on total NAS usage in GB. Sync refuses to copy when exceeded.
# Set to 0 to disable. Raise/remove when you add a dedicated disk.
NAS_ROOT=${NAS_ROOT}
NAS_QUOTA_GB=${NAS_QUOTA_GB}
EOF
    chmod 640 "${cfg}"
    chown www-data:www-data "${cfg}"
    change "Created default ${cfg}."
    mark_changed
  else
    ok "Sync env file exists at ${cfg} (left untouched)."
  fi

  # systemd unit files
  local unit_changed=no
  local unit
  for unit in supernote-sync.service supernote-sync.timer; do
    local usrc="${here}/../services/${unit}"
    local udst="/etc/systemd/system/${unit}"
    if [[ ! -f "${usrc}" ]]; then
      warn "${unit} not found at ${usrc}; skipping."
      continue
    fi
    if file_differs "${usrc}" "${udst}"; then
      install -m 0644 "${usrc}" "${udst}"
      change "Installed ${udst}."
      unit_changed=yes
      mark_changed
    else
      ok "${unit} already current."
    fi
  done

  if [[ "${unit_changed}" == "yes" ]]; then
    systemctl daemon-reload
    log "  Reloaded systemd daemon."
  fi

  # Enable and start the timer
  if systemctl is-enabled --quiet supernote-sync.timer 2>/dev/null; then
    if systemctl is-active --quiet supernote-sync.timer; then
      ok "supernote-sync.timer already enabled and active."
    else
      systemctl start supernote-sync.timer
      change "Started supernote-sync.timer."
      mark_changed
    fi
  else
    systemctl enable --now supernote-sync.timer
    change "Enabled and started supernote-sync.timer."
    mark_changed
  fi
}

# --- 7. Summary -------------------------------------------------------------
print_summary() {
  local quota_label="${NAS_QUOTA_GB} GB"
  [[ "${NAS_QUOTA_GB}" -eq 0 ]] && quota_label="disabled"

  cat <<EOF

--------------------------------------------------------
  Run summary: ${CHANGES} change(s), ${UNCHANGED} step(s) already done.

  Access methods:

  • WebDAV (HTTPS):  https://${SERVER_NAME}:${WEBDAV_PORT}/webdav/
EOF
  if [[ "${WEBDAV_ENABLE_HTTP}" == "yes" ]]; then
    cat <<EOF
  • WebDAV (HTTP):   http://${SERVER_NAME}:${WEBDAV_HTTP_PORT}/webdav/
                     ? use this from the Supernote NetVirtualDisk app
EOF
  fi
  if [[ "${ENABLE_SMB}" == "yes" ]]; then
    cat <<EOF
  • SMB (Finder/Explorer): smb://${SERVER_NAME}/supernote
                                     smb://${SERVER_NAME}/media
                                     smb://${SERVER_NAME}/documents
EOF
  fi
  if [[ "${ENABLE_FILEBROWSER}" == "yes" ]]; then
    cat <<EOF
  • Web GUI:         http://${SERVER_NAME}:${FILEBROWSER_PORT}/
EOF
  fi
  cat <<EOF

  Credentials:   user=${WEBDAV_USER}, password=<what you set above>
                 (WebDAV, SMB, and File Browser all use this same user)

  Storage root:  ${NAS_ROOT}
  Quota:         ${quota_label}
  Config:        ${NAS_ROOT}/config/

  Next steps for Supernote integration:
    1. On the Manta: Settings ? App Store ? install NetVirtualDisk.
       Add a connection:
         Protocol: HTTP   Host: <Pi IP>   Port: ${WEBDAV_HTTP_PORT}
         Path: /webdav/supernote
         Username: ${WEBDAV_USER}
       The share appears as a folder you can browse, read, and upload to.

    2. For automated background sync (optional):
       Edit ${NAS_ROOT}/config/supernote-sync.env, set MANTA_HOST.
       On the Manta, open Browse & Access. Then on the Pi:
         systemctl start supernote-sync.service
         journalctl -u supernote-sync.service -f

  Note: HTTP and SMB use clear-text auth — fine on a trusted home LAN.
  For production, replace the snakeoil HTTPS cert with a real one and
  re-run with WEBDAV_ENABLE_HTTP=no to disable plain HTTP.
--------------------------------------------------------
EOF
}

# --- Main -------------------------------------------------------------------
main() {
  require_root
  preflight
  install_packages
  setup_storage
  setup_layout
  setup_webdav_user
  setup_apache
  setup_samba
  install_filebrowser
  install_supernote_puller
  print_summary
}

main "$@"