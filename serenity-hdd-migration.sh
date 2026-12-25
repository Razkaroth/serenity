#!/usr/bin/env bash
#
# serenity-hdd-migration.sh
#
# One-shot migration for the 1 TB USB HDD:
#   - format the empty ext4 drive as BTRFS
#   - create @media and @archive subvolumes
#   - move /data/media to @media (nixarr state stays on the SSD)
#   - mount @archive at /home/archive and symlink $HOME/archive -> /home/archive
#   - archive ~/Downloads, ~/Documents, and the 14 GB sqlite
#   - remove NeuTTS and Habitica runtime state
#   - prune rootful Docker and clean caches/trash (VM deletion disabled)
#   - run ./rebuild.sh so the new NixOS config is applied
#
# Usage:
#   ./serenity-hdd-migration.sh --dry-run     # print the plan, change nothing
#   ./serenity-hdd-migration.sh               # interactive; asks for confirmation
#   ./serenity-hdd-migration.sh --yes         # skip the mkfs prompt
#
# --yes only skips the confirmation prompt; it still needs an interactive
# terminal for the initial sudo password.
#
# The script must be run as raz, not root. It uses sudo selectively.
#
set -Eeuo pipefail

DRY_RUN=false
ASSUME_YES=false

usage() {
  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    -n|--dry-run) DRY_RUN=true ;;
    -y|--yes)     ASSUME_YES=true ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

DEV="/dev/disk/by-id/ata-ST1000LM035-1RK172_WKPLZDCR-part1"
DATA_NIX="$REPO_DIR/serenity/system/data-drive.nix"
ROOT_UUID="8a73874d-a988-47d3-a17c-aaa8d6fc3092"

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

step() {
  printf '\n==> %s\n' "$*"
}

info() {
  printf '    %s\n' "$*"
}

die() {
  printf '\nERROR: %s\n' "$*" >&2
  recovery
  exit 1
}

run() {
  if $DRY_RUN; then
    printf '    [dry] %s\n' "$*"
  else
    printf '    [run] %s\n' "$*"
    "$@"
  fi
}

run_shell() {
  local cmd="$1"
  if $DRY_RUN; then
    printf '    [dry] %s\n' "$cmd"
  else
    printf '    [run] %s\n' "$cmd"
    bash -c "$cmd"
  fi
}

confirm_destructive() {
  local message="$1"
  if $DRY_RUN || $ASSUME_YES; then
    return 0
  fi
  printf '\n%s\nType YES to continue: ' "$message"
  local answer
  read -r answer
  [[ "$answer" == "YES" ]] || die "Aborted by user."
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

mountpoint_is() {
  mountpoint -q "$1" 2>/dev/null
}

find_btrfs_progs() {
  local p
  if command -v mkfs.btrfs >/dev/null 2>&1 && command -v btrfs >/dev/null 2>&1; then
    p="$(dirname "$(dirname "$(command -v mkfs.btrfs)")")"
    if [[ -x "$p/bin/btrfs" ]]; then
      printf '%s\n' "$p"
      return 0
    fi
  fi
  p="$(nix-store -qR /run/current-system 2>/dev/null \
    | grep '/btrfs-progs-[0-9]' \
    | grep -v '\.drv$' \
    | head -n1 || true)"
  if [[ -n "$p" && -x "$p/bin/mkfs.btrfs" && -x "$p/bin/btrfs" ]]; then
    printf '%s\n' "$p"
    return 0
  fi
  p="$(ls -d /nix/store/*-btrfs-progs-[0-9]* 2>/dev/null \
    | grep -v '\.drv$' \
    | head -n1 || true)"
  if [[ -n "$p" && -x "$p/bin/mkfs.btrfs" && -x "$p/bin/btrfs" ]]; then
    printf '%s\n' "$p"
    return 0
  fi
  p="$(nix build --no-link --print-out-paths nixpkgs#btrfs-progs 2>/dev/null \
    | tail -n1 || true)"
  if [[ -n "$p" && -x "$p/bin/mkfs.btrfs" && -x "$p/bin/btrfs" ]]; then
    printf '%s\n' "$p"
    return 0
  fi
  return 1
}

strip_neutts_tts() {
  local python="$1"
  shift
  local file
  for file in "$@"; do
    if $DRY_RUN; then
      info "[dry] strip neutts/provider keys from $file"
    else
      printf '    [run] strip neutts/provider keys from %s\n' "$file"
      sudo "$python" - "$file" <<'PY'
import re
import sys
import pathlib

p = pathlib.Path(sys.argv[1])
lines = p.read_text().splitlines(True)
out = []
in_tts = False
skip_indent = None
for line in lines:
    if re.match(r'^tts:\s*(#.*)?$', line):
        in_tts = True
        skip_indent = None
        out.append(line)
        continue
    if in_tts:
        if re.match(r'^\S', line):
            in_tts = False
            skip_indent = None
            out.append(line)
            continue
        stripped = line.strip()
        indent = len(line) - len(line.lstrip(' '))
        if skip_indent is not None:
            if stripped and indent > skip_indent:
                continue
            skip_indent = None
        m = re.match(r'^\s+([A-Za-z0-9_-]+):', line)
        if indent == 2 and m and m.group(1) in {'neutts', 'providers', 'provider'}:
            skip_indent = indent
            continue
        out.append(line)
    else:
        out.append(line)
p.write_text(''.join(out))
PY
    fi
  done
}

recovery() {
  if [[ -e /data/media.old || -e /data/.state ]]; then
    cat >&2 <<'EOF'

Partial migration state detected. Do not reboot blindly.

  /data/media.old = old media tree (if present)
  /data/.state    = nixarr state moved to the SSD (if present)

Inspect, then either resume or roll back. Rollback example:

  sudo umount /data/media /home/archive 2>/dev/null || true
  sudo rm -rf /data/media
  sudo mv /data/media.old /data/media           # if present
  sudo mv /data/.state /data/media/.state        # if present
  # revert serenity/system/nixarr.nix and data-drive.nix, then rebuild
  sudo systemctl start cron.service                    # if it was stopped
EOF
  fi
}

# ---------------------------------------------------------------------------
# logging
# ---------------------------------------------------------------------------

if ! $DRY_RUN; then
  LOG="$HOME/serenity-hdd-migration-$(date +%Y%m%d-%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
else
  LOG=""
fi

SUDO_KEEPALIVE_PID=""
cleanup() {
  if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'printf "\nERROR: command failed at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2; recovery' ERR

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------

step "Preflight checks"

[[ $EUID -ne 0 ]] || die "Run this script as raz, not root."
[[ -n "${HOME:-}" ]] || die "HOME is not set."
[[ -d "$REPO_DIR/.git" ]] || die "$REPO_DIR is not a git repository."
[[ -f "$DATA_NIX" ]] || die "Missing $DATA_NIX"
[[ -b "$DEV" ]] || die "HDD not found at $DEV"
DEV_REAL="$(readlink -f "$DEV")"
[[ -b "$DEV_REAL" ]] || die "HDD not found at $DEV_REAL"

require_cmd rsync
require_cmd lsblk
require_cmd mountpoint
require_cmd git
require_cmd sudo
require_cmd blkid
require_cmd tune2fs
require_cmd chattr
require_cmd nix
require_cmd nix-store
require_cmd python3
require_cmd pgrep
require_cmd udevadm

BTRFS_PROGS="$(find_btrfs_progs)" \
  || die "btrfs-progs not found (tried PATH, system closure, and nix build)."
MKFS_BTRFS="$BTRFS_PROGS/bin/mkfs.btrfs"
BTRFS="$BTRFS_PROGS/bin/btrfs"

grep -q 'data-drive.nix' "$REPO_DIR/serenity/system/default.nix" \
  || die "data-drive.nix is not imported by serenity/system/default.nix"

grep -q 'stateDir = "/data/.state/nixarr"' "$REPO_DIR/serenity/system/nixarr.nix" \
  || die "nixarr.stateDir is not /data/.state/nixarr"

if grep -rqi 'neutts' "$REPO_DIR/serenity/system"; then
  die "NeuTTS references still exist under serenity/system."
fi

if [[ -e /data/media.old ]]; then
  die "/data/media.old already exists. Resolve the previous migration first."
fi

if [[ -e /data/.state ]]; then
  die "/data/.state already exists. Resolve the previous migration first."
fi

if findmnt -n -o FSTYPE /data/media 2>/dev/null | grep -qx 'btrfs'; then
  die "/data/media is already a BTRFS mount. Migration appears complete."
fi

[[ -d /data/media/.state/nixarr ]] \
  || die "Missing /data/media/.state/nixarr; refusing to continue."

CONFIG_UUID="$(sed -n 's/^[[:space:]]*hddUuid = "\(.*\)";/\1/p' "$DATA_NIX" | sed -n '1p')"
[[ -n "$CONFIG_UUID" ]] || die "Could not read hddUuid from $DATA_NIX."

if $DRY_RUN; then
  if [[ "$CONFIG_UUID" != "REPLACE_WITH_BTRFS_UUID" ]]; then
    FSTYPE="btrfs (from data-drive.nix; live run probes with blkid)"
  else
    FSTYPE="$(lsblk -no FSTYPE "$DEV" | sed -n '1p' | tr -d '[:space:]')"
  fi
else
  # probe the device directly; lsblk can be stale right after mkfs
  FSTYPE="$(sudo blkid -p -s TYPE -o value "$DEV" | tr -d '[:space:]')"
fi
[[ -n "$FSTYPE" ]] || die "Could not determine filesystem type on $DEV."

info "Repo:            $REPO_DIR"
info "HDD device:      $DEV"
info "btrfs-progs:     $BTRFS_PROGS"
info "Config UUID:     $CONFIG_UUID"
info "Current FS:      $FSTYPE"
info "Log:             ${LOG:-<dry-run: stdout only>}"
info "Root reserved:   will be reduced from 5% to 1%"
info "Archive mount:   /home/archive"
info "Archive symlink: $HOME/archive -> /home/archive"

if $DRY_RUN; then
  info "Mode:            DRY RUN (no commands will be executed)"
else
  info "Mode:            LIVE"
  info "Requesting sudo credentials..."
  sudo -v
  ( while true; do sudo -n true 2>/dev/null; sleep 60; done ) &
  SUDO_KEEPALIVE_PID=$!
fi

# ---------------------------------------------------------------------------
# phase 0 - reclaim space on the SSD
# ---------------------------------------------------------------------------

step "Phase 0.1 - reduce root ext4 reserved blocks (5% -> 1%)"
run sudo tune2fs -m 1 "/dev/disk/by-uuid/${ROOT_UUID}" || info "tune2fs failed; continuing"

step "Phase 0.2 - empty Trash"
run_shell "ls -lhR \"$HOME/.local/share/Trash/files\" > \"$HOME/trash-manifest-$(date +%F).txt\" 2>/dev/null || true"
run_shell "rm -rf \"$HOME/.local/share/Trash/files\"/* \"$HOME/.local/share/Trash/info\"/*" || true

step "Phase 0.3 - clean caches"
if command -v uv >/dev/null 2>&1; then
  run uv cache clean || run rm -rf "$HOME/.cache/uv"
else
  run rm -rf "$HOME/.cache/uv"
fi

run rm -rf "$HOME/.cache/.bun"

if command -v bun >/dev/null 2>&1; then
  run bun pm cache rm || run rm -rf "$HOME/.bun/install/cache"
else
  run rm -rf "$HOME/.bun/install/cache"
fi

if command -v npm >/dev/null 2>&1; then
  run npm cache clean --force || run rm -rf "$HOME/.npm"
else
  run rm -rf "$HOME/.npm"
fi

run rm -rf "$HOME/.cache/yarn"

run rm -rf \
  "$HOME/.cache/nix/tarball-cache" \
  "$HOME/.cache/typescript" \
  "$HOME/.cache/cursor-compile-cache" \
  "$HOME/.cache/ms-playwright" \
  "$HOME/.cache/puppeteer" \
  "$HOME/.cache/Cypress"

# ---------------------------------------------------------------------------
# phase 1 - BTRFS format and subvolumes
# ---------------------------------------------------------------------------

step "Phase 1.1 - verify the HDD is safe to format"

if [[ "$CONFIG_UUID" != "REPLACE_WITH_BTRFS_UUID" ]]; then
  if $DRY_RUN; then
    info "[dry] verify BTRFS type and UUID $CONFIG_UUID on $DEV"
  else
    DETECTED_TYPE="$(sudo blkid -p -s TYPE -o value "$DEV" | tr -d '[:space:]')"
    DETECTED_UUID="$(sudo blkid -p -s UUID -o value "$DEV" | tr -d '[:space:]')"
    [[ "$DETECTED_TYPE" == "btrfs" ]] \
      || die "$DEV is $DETECTED_TYPE, expected btrfs (config UUID $CONFIG_UUID)."
    [[ "$DETECTED_UUID" == "$CONFIG_UUID" ]] \
      || die "$DEV UUID $DETECTED_UUID does not match data-drive.nix $CONFIG_UUID."
    info "BTRFS UUID matches data-drive.nix."
  fi
elif [[ "$FSTYPE" == "ext4" ]]; then
  if $DRY_RUN; then
    info "[dry] mount -o ro $DEV /mnt/data-check; inspect as root, allowing only an empty lost+found directory; abort on inspection errors; unmount"
  else
    sudo mkdir -p /mnt/data-check
    sudo mount -o ro "$DEV" /mnt/data-check
    # Ignore only the lost+found directory itself, not recovered files inside it.
    # Inspection errors must never be interpreted as an empty filesystem.
    if ! CONTENTS="$(sudo find /mnt/data-check -mindepth 1 \
        ! \( -path /mnt/data-check/lost+found -type d \) -print -quit)"; then
      sudo umount /mnt/data-check
      die "Could not inspect the HDD contents; refusing to format it."
    fi
    sudo umount /mnt/data-check
    if [[ -n "$CONTENTS" ]]; then
      die "HDD is not empty. Found: $CONTENTS"
    fi
    info "HDD is empty."
  fi
elif [[ "$FSTYPE" == "btrfs" ]]; then
  info "HDD is already BTRFS; mkfs will be skipped."
else
  die "Unexpected filesystem '$FSTYPE' on $DEV; refusing to touch it."
fi

step "Phase 1.2 - format as BTRFS"
if [[ "$CONFIG_UUID" != "REPLACE_WITH_BTRFS_UUID" ]]; then
  info "Skipping mkfs.btrfs; data-drive.nix already has UUID $CONFIG_UUID."
elif [[ "$FSTYPE" == "ext4" ]]; then
  confirm_destructive "This will ERASE $DEV and create a new BTRFS filesystem."
  run sudo "$MKFS_BTRFS" -L DATA -f "$DEV"
elif [[ "$FSTYPE" == "btrfs" ]]; then
  info "Drive is already BTRFS; skipping mkfs."
else
  die "Unexpected filesystem '$FSTYPE' on $DEV; refusing to format it."
fi

if $DRY_RUN; then
  if [[ "$CONFIG_UUID" != "REPLACE_WITH_BTRFS_UUID" ]]; then
    HDD_UUID="$CONFIG_UUID"
    info "[dry] HDD UUID already configured: $HDD_UUID"
  else
    HDD_UUID="<new-btrfs-uuid>"
    info "[dry] HDD_UUID=\$(sudo blkid -p -s UUID -o value $DEV)"
  fi
else
  HDD_UUID="$(sudo blkid -p -s UUID -o value "$DEV" | tr -d '[:space:]')"
  [[ -n "$HDD_UUID" ]] || die "Could not read the BTRFS UUID."
  info "BTRFS UUID: $HDD_UUID"
fi

step "Phase 1.2b - refresh udev and verify the UUID symlink"
run sudo udevadm trigger --name-match="$DEV_REAL"
run sudo udevadm settle
if ! $DRY_RUN; then
  [[ -e "/dev/disk/by-uuid/$HDD_UUID" ]] \
    || die "Missing /dev/disk/by-uuid/$HDD_UUID after udev trigger."
  info "UUID symlink present: /dev/disk/by-uuid/$HDD_UUID"
fi

step "Phase 1.3 - create subvolumes"
run sudo mkdir -p /mnt/data-hdd

if mountpoint_is /mnt/data-hdd; then
  info "/mnt/data-hdd is already mounted."
else
  # compression on the temporary top-level mount so the initial 175 GB
  # media copy is written compressed, not just future writes.
  run sudo mount -o compress=zstd:1 "$DEV" /mnt/data-hdd
fi

if ! $DRY_RUN; then
  MOUNTED_SRC="$(findmnt -no SOURCE /mnt/data-hdd 2>/dev/null || true)"
  if [[ -n "$MOUNTED_SRC" && "$(readlink -f "$MOUNTED_SRC")" != "$(readlink -f "$DEV")" ]]; then
    die "/mnt/data-hdd is mounted from $MOUNTED_SRC, not $DEV."
  fi
fi

if $DRY_RUN; then
  info "[dry] sudo $BTRFS subvolume create /mnt/data-hdd/@media   (if missing)"
  info "[dry] sudo $BTRFS subvolume create /mnt/data-hdd/@archive (if missing)"
else
  for sv in @media @archive; do
    if sudo "$BTRFS" subvolume show "/mnt/data-hdd/$sv" >/dev/null 2>&1; then
      info "Subvolume $sv already exists."
    else
      run sudo "$BTRFS" subvolume create "/mnt/data-hdd/$sv"
    fi
  done
fi

run sudo chown root:media /mnt/data-hdd/@media
run sudo chmod 2775 /mnt/data-hdd/@media
run sudo chown raz:users /mnt/data-hdd/@archive
run sudo chmod 755 /mnt/data-hdd/@archive

# Must be set before rsync so new torrent files inherit nodatacow.
run sudo mkdir -p /mnt/data-hdd/@media/torrents
run sudo chattr +C /mnt/data-hdd/@media/torrents

step "Phase 1.4 - write the new BTRFS UUID into data-drive.nix"
if $DRY_RUN; then
  if grep -q 'REPLACE_WITH_BTRFS_UUID' "$DATA_NIX"; then
    info "[dry] replace REPLACE_WITH_BTRFS_UUID with $HDD_UUID in $DATA_NIX"
  else
    info "[dry] $DATA_NIX already has a UUID; live run will verify it matches"
  fi
else
  if grep -q 'REPLACE_WITH_BTRFS_UUID' "$DATA_NIX"; then
    sed -i "s|REPLACE_WITH_BTRFS_UUID|$HDD_UUID|" "$DATA_NIX"
  elif ! grep -q "$HDD_UUID" "$DATA_NIX"; then
    die "$DATA_NIX does not contain the current BTRFS UUID."
  fi
fi

step "Phase 1.5 - validate the new configuration before moving data"
run git add -A serenity/system
if $DRY_RUN; then
  info "[dry] nix build --no-link .#nixosConfigurations.serenity.config.system.build.toplevel"
else
  nix build --no-link .#nixosConfigurations.serenity.config.system.build.toplevel
fi

# ---------------------------------------------------------------------------
# phase 2 - migrate media
# ---------------------------------------------------------------------------

step "Phase 2.1 - pre-copy media while services are running"
run sudo rsync -aHAX --numeric-ids --info=progress2 --exclude='/.state' \
  /data/media/ /mnt/data-hdd/@media/

step "Phase 2.2 - stop cron and nixarr services"
run sudo systemctl stop cron.service
run sudo systemctl stop jellyfin sonarr radarr lidarr prowlarr transmission

step "Phase 2.3 - final media sync"
run sudo rsync -aHAX --numeric-ids --delete --exclude='/.state' \
  /data/media/ /mnt/data-hdd/@media/

step "Phase 2.4 - verify media sync"
if $DRY_RUN; then
  info "[dry] rsync --checksum --dry-run --itemize-changes verification of /data/media -> /mnt/data-hdd/@media"
else
  if ! sudo rsync -aHAX --numeric-ids --delete --exclude='/.state' \
      --checksum --dry-run --itemize-changes \
      /data/media/ /mnt/data-hdd/@media/ > /tmp/serenity-rsync-verify.log; then
    die "rsync verification run failed (see /tmp/serenity-rsync-verify.log)."
  fi
  if [[ -s /tmp/serenity-rsync-verify.log ]]; then
    cat /tmp/serenity-rsync-verify.log
    die "rsync verification found differences."
  fi
  SRC_FILES="$(sudo find /data/media -type f ! -path '/data/media/.state/*' | wc -l)"
  DST_FILES="$(sudo find /mnt/data-hdd/@media -type f | wc -l)"
  if [[ "$SRC_FILES" != "$DST_FILES" ]]; then
    die "file count mismatch: source $SRC_FILES, destination $DST_FILES."
  fi
  info "rsync checksum and metadata verification clean ($SRC_FILES files)."
fi

step "Phase 2.5 - move nixarr state to the SSD"
if [[ -d /data/media/.state ]]; then
  run sudo mv /data/media/.state /data/.state
else
  info "/data/media/.state not present; skipping."
fi

step "Phase 2.6 - move the old media tree aside"
if [[ -d /data/media ]]; then
  run sudo mv /data/media /data/media.old
else
  info "/data/media not present; skipping rename."
fi
run sudo mkdir -p -m 2775 /data/media
run sudo chown root:media /data/media

step "Phase 2.7 - unmount the BTRFS top level"
if mountpoint_is /mnt/data-hdd; then
  run sudo umount /mnt/data-hdd
else
  info "/mnt/data-hdd is not mounted."
fi

step "Phase 2.8 - prepare mountpoints"
run sudo mkdir -p /data/media /home/archive

step "Phase 2.9 - stage repo changes and rebuild"
run git add -A serenity/system
run ./rebuild.sh

step "Phase 2.10 - start the mounts and nixarr services"
run sudo systemctl start data-media.mount
run sudo systemctl start home-archive.mount

if ! $DRY_RUN; then
  mountpoint_is /data/media || die "/data/media did not mount."
  mountpoint_is /home/archive || die "/home/archive did not mount."
fi

run sudo systemctl start jellyfin sonarr radarr lidarr prowlarr transmission
run sudo systemctl start cron.service

# ---------------------------------------------------------------------------
# phase 3 - archive
# ---------------------------------------------------------------------------

step "Phase 3.1 - archive Downloads, Documents, and the sqlite"
if ! $DRY_RUN && ! mountpoint_is /home/archive; then
  die "/home/archive is not mounted; refusing to archive."
fi

run mkdir -p /home/archive/Downloads /home/archive/Documents /home/archive/projects/poplab

run rsync -aHAX --info=progress2 --remove-source-files \
  "$HOME/Downloads/" /home/archive/Downloads/
run rsync -aHAX --info=progress2 --remove-source-files \
  "$HOME/Documents/" /home/archive/Documents/

SQLITE="$HOME/Projects/poplab/egresos_afecciones.sqlite"
if [[ -e "$SQLITE" ]]; then
  if ! $DRY_RUN; then
    if command -v fuser >/dev/null 2>&1; then
      sudo fuser -s "$SQLITE" 2>/dev/null && die "$SQLITE is open; stop the writer first."
    elif pgrep -af 'egresos_afecciones' >/dev/null 2>&1; then
      die "A process appears to reference $SQLITE; stop it first."
    fi
  fi
  run rsync -aHAX --checksum --info=progress2 --remove-source-files \
    "$SQLITE" /home/archive/projects/poplab/
else
  info "$SQLITE not present; skipping."
fi

step "Phase 3.2 - create the ~/archive symlink"
if [[ -e "$HOME/archive" && ! -L "$HOME/archive" ]]; then
  die "$HOME/archive exists and is not a symlink; move it out of the way first."
fi
run ln -sfn /home/archive "$HOME/archive"

# ---------------------------------------------------------------------------
# phase 4 - remove NeuTTS / Habitica runtime state
# ---------------------------------------------------------------------------

step "Phase 4.1 - remove lingering NeuTTS containers"
run_shell 'for c in $(sudo -n /run/current-system/sw/bin/docker ps -aq --filter name=hermes-neutts 2>/dev/null); do sudo -n /run/current-system/sw/bin/docker rm -f "$c"; done'

step "Phase 4.2 - stop Hermes services and strip NeuTTS TTS config"
HERMES_SERVICES=(
  hermes-agent
  hermes-alter-dr-bruce
  hermes-alter-genos
  hermes-alter-jarvis
  hermes-alter-morrison
  hermes-alter-vasilisa
)
run sudo systemctl stop "${HERMES_SERVICES[@]}" || true

PYTHON="$(command -v python3)"
strip_neutts_tts "$PYTHON" \
  /var/lib/hermes/.hermes/config.yaml \
  /var/lib/hermes-dr-bruce/.hermes/config.yaml \
  /var/lib/hermes-genos/.hermes/config.yaml \
  /var/lib/hermes-jarvis/.hermes/config.yaml \
  /var/lib/hermes-morrison/.hermes/config.yaml \
  /var/lib/hermes-vasilisa/.hermes/config.yaml \
  /var/lib/hermes-goku/.hermes/config.yaml \
  /var/lib/hermes-gai-sensei/.hermes/config.yaml

step "Phase 4.3 - remove NeuTTS and Habitica state"
run sudo rm -rf \
  /var/lib/hermes-neutts \
  /var/lib/hermes-neutts-dr-bruce \
  /var/lib/hermes-neutts-genos \
  /var/lib/hermes-neutts-jarvis \
  /var/lib/hermes-neutts-morrison \
  /var/lib/hermes-neutts-vasilisa \
  /var/lib/hermes/.hermes/cache/huggingface \
  /var/lib/habitica \
  /var/lib/habitica-mongodb

run_shell 'sudo rm -rf /var/lib/hermes/neutts /var/lib/hermes/.hermes/skills/voice-update /var/lib/hermes-*/neutts /var/lib/hermes-*/.hermes/skills/voice-update'

step "Phase 4.4 - restart Hermes services and verify cleanup"
run sudo systemctl start "${HERMES_SERVICES[@]}" || true

if ! $DRY_RUN; then
  if sudo grep -rni --include='*.yaml' --include='*.md' neutts /var/lib/hermes* 2>/dev/null | head -n5; then
    info "warning: neutts references remain in Hermes state (see above)."
  else
    info "No neutts references remain in Hermes state."
  fi
fi

# ---------------------------------------------------------------------------
# phase 5 - rootful Docker and system cleanup
# ---------------------------------------------------------------------------

step "Phase 5.1 - prune rootful Docker (rootless Docker is untouched)"
run sudo -n /run/current-system/sw/bin/docker container prune -f
# Dangling images only: this avoids deleting hand-built tagged images that
# have no declarative source (e.g. hermes-mistral-tts, playwright).
run sudo -n /run/current-system/sw/bin/docker image prune -f
run sudo -n /run/current-system/sw/bin/docker image rm -f \
  hermes-neutts:latest habitica:develop mongo:7.0 actualbudget/actual-server:latest || true
run sudo -n /run/current-system/sw/bin/docker network rm habitica || true
run sudo -n /run/current-system/sw/bin/docker builder prune -a -f
run sudo -n /run/current-system/sw/bin/docker system df

step "Phase 5.2 - Manjaro VM deletion disabled (pending manual review)"
# TODO: Review the VM and its disk references before enabling deletion.
# if virsh -c qemu:///system list --all --name 2>/dev/null | grep -qx 'manjaro'; then
#   die "A libvirt domain named manjaro exists; refusing to delete its disk."
# fi
# if $DRY_RUN; then
#   info "[dry] sudo virsh vol-delete --pool default manjaro.qcow2"
# else
#   if ! sudo virsh vol-delete --pool default manjaro.qcow2; then
#     sudo rm -f /var/lib/libvirt/images/manjaro.qcow2
#   fi
# fi

step "Phase 5.3 - vacuum journal"
run sudo journalctl --vacuum-size=500M

# ---------------------------------------------------------------------------
# phase 6 - verification
# ---------------------------------------------------------------------------

step "Phase 6.1 - verification"
if $DRY_RUN; then
  info "[dry] findmnt /data/media /home/archive"
  info "[dry] df -h / /data/media /home/archive"
  info "[dry] sudo -n docker system df"
  info "[dry] systemctl --failed"
else
  findmnt /data/media /home/archive || true
  df -h / /data/media /home/archive || true
  sudo -n /run/current-system/sw/bin/docker system df || true
  systemctl --failed || true
fi

if $DRY_RUN; then
  cat <<EOF

Dry run finished. No changes were made.

In a live run, the old media tree will remain at /data/media.old (~175 GB).
After verifying Jellyfin, Sonarr/Radarr, and Transmission, remove it with:

  sudo rm -rf /data/media.old

Archive entry points:
  /home/archive
  \$HOME/archive -> /home/archive
  sudo mount /mnt/data-hdd   # BTRFS top level, on demand

After a reboot and verification, optional Nix cleanup:
  sudo nix-collect-garbage -d
  sudo nix store optimise

EOF
else
  cat <<EOF

Migration finished.

The old media tree is still at /data/media.old (~175 GB on the SSD).
After verifying Jellyfin, Sonarr/Radarr, and Transmission, remove it with:

  sudo rm -rf /data/media.old

Archive entry points:
  /home/archive
  \$HOME/archive -> /home/archive
  sudo mount /mnt/data-hdd   # BTRFS top level, on demand

After a reboot and verification, optional Nix cleanup:
  sudo nix-collect-garbage -d
  sudo nix store optimise

NeuTTS TTS settings were removed from the Hermes configs. No TTS provider
is selected now; configure one later if needed.

EOF
fi
