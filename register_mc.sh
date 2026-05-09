#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: sudo $0 <server_path> <backup_folder>"
  echo
  echo "Example: sudo $0 /home/ec2-user/persistent_servers/atm9 simplebackups"
  echo "Example: sudo $0 ./persistent_servers/atm9 simplebackups"
  echo
  echo "Expected persistent layout:"
  echo "  <server_path>/             # server files, including run.sh"
  echo "  <server_path>/<backups>/   # world backups made by the mod/server"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Error: run this script with sudo."
  exit 1
fi

if [[ $# -ne 2 ]]; then
  usage
  exit 1
fi

SERVER_PATH="$1"
SERVER_BACKUP_FOLDER="$2"

if [[ "${SERVER_PATH}" == *$'\0'* ]]; then
  echo "Error: server path contains an invalid null byte."
  exit 1
fi

if [[ ! "${SERVER_PATH}" =~ ^[A-Za-z0-9._~/-]+$ ]]; then
  echo "Error: server path may only contain letters, numbers, dot, tilde, underscore, slash, and dash."
  exit 1
fi

if [[ "${SERVER_BACKUP_FOLDER}" = /* || "${SERVER_BACKUP_FOLDER}" == *..* ]]; then
  echo "Error: backup folder must be a relative folder inside the server directory."
  exit 1
fi

if [[ ! "${SERVER_BACKUP_FOLDER}" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "Error: backup folder may only contain letters, numbers, dot, underscore, slash, and dash."
  exit 1
fi

MC_USER="${MC_USER:-ec2-user}"
MC_GROUP="${MC_GROUP:-ec2-user}"
LIVE_ROOT="${LIVE_ROOT:-/mnt/minecraft_live}"
if [[ "${SERVER_PATH}" == "~" || "${SERVER_PATH}" == ~/* ]]; then
  if [[ -n "${SUDO_USER:-}" ]]; then
    SERVER_PATH="/home/${SUDO_USER}${SERVER_PATH:1}"
  else
    SERVER_PATH="${HOME}${SERVER_PATH:1}"
  fi
fi
if [[ "${SERVER_PATH}" = /* ]]; then
  SERVER_DIR="${SERVER_PATH}"
else
  SERVER_DIR="${PWD}/${SERVER_PATH}"
fi
SERVER_DIR="$(readlink -m "${SERVER_DIR}")"
BACKUP_DIR="${SERVER_DIR}/${SERVER_BACKUP_FOLDER}"
SERVER_ID="$(echo "${SERVER_DIR}" | sed 's#^/##; s#[^A-Za-z0-9._-]#_#g')"
LIVE_PACK_DIR="${LIVE_ROOT}/${SERVER_ID}"
LIVE_WORLD_DIR="${LIVE_PACK_DIR}/world"
NVME_DEVICE="${NVME_DEVICE:-}"

case "${LIVE_ROOT}" in
  /mnt/*) ;;
  *) echo "Error: LIVE_ROOT must be an absolute path under /mnt."; exit 1 ;;
esac

required_commands=(blkid cp cut date echo find findmnt grep head ln mkdir mkfs.ext4 mount mv readlink rm sed sleep sort systemctl tar tmux unzip)
for required_command in "${required_commands[@]}"; do
  if ! command -v "${required_command}" >/dev/null 2>&1; then
    echo "Error: ${required_command} is required. Install it in the AMI before registering a server."
    exit 1
  fi
done

if [[ -z "${NVME_DEVICE}" ]]; then
  shopt -s nullglob
  instance_store_links=(/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage_*)
  shopt -u nullglob
  if [[ "${#instance_store_links[@]}" -eq 1 ]]; then
    NVME_DEVICE="$(readlink -f "${instance_store_links[0]}")"
  elif [[ "${#instance_store_links[@]}" -gt 1 ]]; then
    echo "Error: multiple instance-store NVMe devices found:"
    printf '  %s\n' "${instance_store_links[@]}"
    echo "Set NVME_DEVICE=/dev/your-device explicitly."
    exit 1
  else
    echo "Error: no AWS instance-store NVMe device was found."
    echo "Set NVME_DEVICE=/dev/your-device if this instance exposes the ephemeral disk differently."
    exit 1
  fi
fi

if [[ ! -b "${NVME_DEVICE}" ]]; then
  echo "Error: live device ${NVME_DEVICE} does not exist or is not a block device."
  exit 1
fi

if [[ ! -f "${SERVER_DIR}/run.sh" ]]; then
  echo "Error: ${SERVER_DIR}/run.sh is missing."
  exit 1
fi

mkdir -p "${SERVER_DIR}" "${BACKUP_DIR}"
chown -R "${MC_USER}:${MC_GROUP}" "${SERVER_DIR}"

echo "Registering Minecraft server at: ${SERVER_DIR}"
echo "Persistent server directory: ${SERVER_DIR}"
echo "Backup directory: ${BACKUP_DIR}"
echo "Live NVMe mount root: ${LIVE_ROOT}"
echo "Live world directory: ${LIVE_WORLD_DIR}"
echo "Live NVMe device: ${NVME_DEVICE}"

cat > /etc/systemd/system/mc-startup.service <<EOF
[Unit]
Description=Minecraft Server (${SERVER_DIR})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${MC_USER}
Group=${MC_GROUP}
WorkingDirectory=${SERVER_DIR}
Restart=always
RestartSec=20
KillSignal=SIGINT
TimeoutStopSec=180

PermissionsStartOnly=true
ExecStartPre=/bin/mkdir -p ${LIVE_ROOT}
ExecStartPre=/bin/bash -c 'blkid ${NVME_DEVICE} >/dev/null 2>&1 || mkfs.ext4 -F ${NVME_DEVICE}'
ExecStartPre=/bin/bash -c 'mountpoint -q ${LIVE_ROOT} || mount ${NVME_DEVICE} ${LIVE_ROOT}'
ExecStartPre=/bin/bash -c 'findmnt -no OPTIONS ${LIVE_ROOT} | grep -qw noexec && { echo "${LIVE_ROOT} is mounted noexec"; exit 1; } || true'
ExecStartPre=/bin/mkdir -p ${LIVE_PACK_DIR}
ExecStartPre=/bin/chown -R ${MC_USER}:${MC_GROUP} ${LIVE_PACK_DIR}
ExecStartPre=/bin/bash -c 'if [ ! -L ${SERVER_DIR}/world ] && [ -e ${SERVER_DIR}/world ]; then preserved="${SERVER_DIR}/world.persistent_before_nvme_\$(date +%%Y%%m%%d_%%H%%M%%S)"; mv ${SERVER_DIR}/world "\$preserved"; if [ ! -d ${LIVE_WORLD_DIR} ]; then cp -a "\$preserved" ${LIVE_WORLD_DIR}; fi; fi; ln -sfn ${LIVE_WORLD_DIR} ${SERVER_DIR}/world'
ExecStartPre=/bin/bash -c 'mkdir -p ${LIVE_WORLD_DIR}; if [ -e ${LIVE_WORLD_DIR}/level.dat ]; then echo "existing NVMe world found; skipping restore"; exit 0; fi; latest=\$(find ${BACKUP_DIR} -maxdepth 1 -type f ! -name "*.tmp" ! -name "*.part" ! -name "*.lock" ! -name "*.copying" -printf "%%T@ %%p\n" 2>/dev/null | sort -nr | head -1 | cut -d" " -f2-); if [ -n "\$latest" ]; then tmp="${LIVE_PACK_DIR}/restore_tmp"; rm -rf "\$tmp"; mkdir -p "\$tmp"; case "\$latest" in *.tar.gz|*.tgz) tar -xzf "\$latest" -C "\$tmp" ;; *.zip) unzip -q "\$latest" -d "\$tmp" ;; *) echo "unsupported backup format: \$latest"; exit 1 ;; esac; rm -rf ${LIVE_WORLD_DIR:?}/..?* ${LIVE_WORLD_DIR:?}/.[!.]* ${LIVE_WORLD_DIR:?}/*; if [ -d "\$tmp/world" ]; then cp -a "\$tmp/world/." ${LIVE_WORLD_DIR}/; else cp -a "\$tmp/." ${LIVE_WORLD_DIR}/; fi; rm -rf "\$tmp"; else echo "no backup found and no seed world exists"; exit 1; fi'
ExecStartPre=/bin/chown -R ${MC_USER}:${MC_GROUP} ${LIVE_PACK_DIR}
ExecStartPre=/bin/chmod +x ${SERVER_DIR}/run.sh
ExecStartPre=/bin/bash -c '/usr/bin/tmux kill-session -t mc_console 2>/dev/null || true'

ExecStart=/bin/bash -c '/usr/bin/tmux new-session -d -s mc_console "cd ${SERVER_DIR} && ./run.sh"; while /usr/bin/tmux has-session -t mc_console 2>/dev/null; do sleep 5; done'

ExecStop=/bin/bash -c '/usr/bin/tmux has-session -t mc_console 2>/dev/null && /usr/bin/tmux send-keys -t mc_console "save-all" ENTER || true'
ExecStop=/bin/sleep 5
ExecStop=/bin/bash -c '/usr/bin/tmux has-session -t mc_console 2>/dev/null && /usr/bin/tmux send-keys -t mc_console "stop" ENTER || true'
ExecStop=/bin/bash -c 'for i in {1..60}; do /usr/bin/tmux has-session -t mc_console 2>/dev/null || exit 0; sleep 2; done; exit 1'

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable mc-startup.service

echo "Registration complete."
echo "Start now with: sudo systemctl start mc-startup.service"
echo "Watch logs with: sudo journalctl -u mc-startup.service -f"
