#!/usr/bin/env bash
# Sauvegarde hebdomadaire anonymisée de la plateforme Homelab vers le cloud via rclone.
# Prérequis : /etc/homelab-ops.env (contenant WEBHOOK_URL, USERNAME, REMOTE_DIR) et rclone configuré.
set -euo pipefail
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

ENV_FILE="${ENV_FILE:-/etc/homelab-ops.env}"
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

: "${WEBHOOK_URL:?WEBHOOK_URL manquant dans ${ENV_FILE}}"
REMOTE_DIR="${REMOTE_DIR:-cloud:Backups_Homelab}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"
LOCK_FILE="/run/backup.lock"
BACKUP_TMP="/tmp/homelab_backups"
PROGRESS_FILE="/run/backup_progress.json"
TIMESTAMP="$(date '+%Y-%m-%d_%H-%M')"
ARCHIVE_NAME="homelab_backup_${TIMESTAMP}.tar.gz"
ARCHIVE_PATH="${BACKUP_TMP}/${ARCHIVE_NAME}"
START_TS="$(date +%s)"

write_progress() {
  local step="$1" total="$2" label="$3" status="${4:-running}" detail="${5:-}"
  local elapsed=$(( $(date +%s) - START_TS ))
  jq -n \
    --argjson step "$step" \
    --argjson total "$total" \
    --arg title "$label" \
    --arg status "$status" \
    --arg detail "$detail" \
    --arg archive "$ARCHIVE_NAME" \
    --argjson elapsed "$elapsed" \
    '{"step": $step, "total": $total, "label": $title, "status": $status, "detail": $detail, "archive": $archive, "elapsed": $elapsed}' \
    > "${PROGRESS_FILE}.tmp" && mv "${PROGRESS_FILE}.tmp" "$PROGRESS_FILE"
}

send_discord() {
  local title="$1" desc="$2" color="$3"
  local username="${USERNAME:-Homelab Ops}"
  local payload
  payload="$(jq -n \
    --arg username "$username" \
    --arg title "$title" \
    --arg desc "$desc" \
    --argjson color "$color" \
    '{username: $username, flags: 4096, embeds: [{title: $title, description: $desc, color: $color}]}'
  )"
  curl -fsS -H "Content-Type: application/json" \
       -X POST "$WEBHOOK_URL" \
       -d "$payload" >/dev/null || true
}

# Services applicatifs arrêtés proprement le temps du tar (VPN, DNS et CrowdSec restent actifs)
EXPECTED_CONTAINERS=(jellyfin homepage npm dex)

cleanup() {
  docker start "${EXPECTED_CONTAINERS[@]}" >/dev/null 2>&1 || true
  rm -f "$LOCK_FILE" "${PROGRESS_FILE}.tmp"
  systemctl start docker-events-discord.service >/dev/null 2>&1 || true
  rm -rf "$BACKUP_TMP"
}
trap cleanup EXIT

# 1. Mode maintenance
write_progress 1 5 "Arrêt des conteneurs Docker" "running" "Mise en pause de la surveillance et arrêt propre des services..."
touch "$LOCK_FILE"
systemctl stop docker-events-discord.service >/dev/null 2>&1 || true

# 2. Arrêt propre des services applicatifs
docker stop -t 30 "${EXPECTED_CONTAINERS[@]}" >/dev/null 2>&1 || true

# 3. Création de l'archive (hors caches, TSDB, bases SQLite à chaud et données régénérables)
write_progress 2 5 "Compression de l'archive (.tar.gz)" "running" "Archivage des configurations, scripts et fichiers système..."
mkdir -p "$BACKUP_TMP"
crontab -l > "${BACKUP_TMP}/root_crontab.txt" 2>/dev/null || true

tar -czf "$ARCHIVE_PATH" \
  --warning=no-file-changed \
  --exclude='/home/admin/docker/*/cache/*' \
  --exclude='/home/admin/docker/*/transcodes/*' \
  --exclude='/home/admin/docker/jellyfin/cache/*' \
  --exclude='/home/admin/docker/jellyfin/config/metadata/*' \
  --exclude='/home/admin/docker/jellyfin/config/transcodes/*' \
  --exclude='/home/admin/docker/jellyfin/config/log/*' \
  --exclude='/home/admin/docker/npm/data/logs/*' \
  --exclude='/home/admin/docker/monitoring/data/victoriametrics/*' \
  --exclude='/home/admin/docker/monitoring/data/grafana/*' \
  --exclude='/home/admin/docker/monitoring/data/alertmanager/*' \
  --exclude='/home/admin/docker/monitoring/data/crowdsec/*' \
  --exclude='/home/admin/docker/monitoring/*/*.bak' \
  /home/admin/docker \
  /usr/local/bin \
  /etc/fstab \
  /etc/ssh \
  /home/admin/.ssh \
  /etc/homelab-ops.env \
  /root/.config/rclone/rclone.conf \
  /etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml \
  /etc/sysctl.d/99-homelab-swap.conf \
  /boot/firmware/cmdline.txt \
  "${BACKUP_TMP}/root_crontab.txt"

ARCHIVE_SIZE="$(du -h "$ARCHIVE_PATH" | cut -f1)"

# 4. Redémarrage immédiat et vérification d'état
write_progress 3 5 "Redémarrage des services Docker" "running" "Archive créée (${ARCHIVE_SIZE}) — relance des services..."
docker start "${EXPECTED_CONTAINERS[@]}" >/dev/null 2>&1 || true
sleep 5

DOWN_AFTER_BACKUP=()
for c in "${EXPECTED_CONTAINERS[@]}"; do
  state="$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo "false")"
  if [[ "$state" != "true" ]]; then
    DOWN_AFTER_BACKUP+=("$c")
  fi
done

rm -f "$LOCK_FILE"
systemctl start docker-events-discord.service >/dev/null 2>&1 || true

if (( ${#DOWN_AFTER_BACKUP[@]} > 0 )); then
  send_discord \
    "⚠️ Service(s) non redémarré(s) après sauvegarde" \
    "Les conteneurs suivants ne sont pas repassés \`Up\` après le backup : \`${DOWN_AFTER_BACKUP[*]}\`." \
    15158332 || true
fi

# 5. Transfert cloud & rétention glissante
write_progress 4 5 "Transfert vers le cloud" "running" "Envoi de ${ARCHIVE_NAME} (${ARCHIVE_SIZE})..."
if rclone copy "$ARCHIVE_PATH" "$REMOTE_DIR/" --stats-one-line; then
  write_progress 5 5 "Application de la rétention" "running" "Conservation des ${KEEP_BACKUPS} dernières archives..."
  mapfile -t OLD_ARCHIVES < <(
    rclone lsf "$REMOTE_DIR/" --files-only --format p 2>/dev/null \
      | grep -E '^homelab_backup_.*\.tar\.gz$' \
      | sort -r \
      | tail -n +$((KEEP_BACKUPS + 1))
  )
  for old_file in "${OLD_ARCHIVES[@]:-}"; do
    [[ -n "$old_file" ]] && rclone deletefile "${REMOTE_DIR}/${old_file}" >/dev/null 2>&1 || true
  done

  DURATION=$(( $(date +%s) - START_TS ))
  printf -v DESC "• **Archive :** \`%s\`\n• **Taille :** \`%s\`\n• **Durée :** \`%ss\`\n• **Destination :** \`%s\`\n• **Rétention :** %s dernières sauvegardes" \
    "$ARCHIVE_NAME" "$ARCHIVE_SIZE" "$DURATION" "$REMOTE_DIR" "$KEEP_BACKUPS"
  write_progress 5 5 "Sauvegarde terminée" "done" "Archive : ${ARCHIVE_NAME} (${ARCHIVE_SIZE}) en ${DURATION}s"
  send_discord "💾 Sauvegarde Homelab terminée" "$DESC" 3066993
else
  send_discord \
    "🛑 Échec de la sauvegarde Homelab" \
    "L'envoi vers \`${REMOTE_DIR}\` a échoué pour \`${ARCHIVE_NAME}\` (${ARCHIVE_SIZE}). Consultez \`/var/log/backup_platform.log\`." \
    15158332
  write_progress 4 5 "Échec du transfert cloud" "error" "Consultez /var/log/backup_platform.log"
  exit 1
fi
