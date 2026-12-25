#!/usr/bin/env bash
# Sondes hardware indépendantes pour Raspberry Pi 5 (température, ventilateur PWM, RAM, throttling).
# Modes : surveillance continue (cron */5 min, alerte sur changement d'état) ou récap hebdomadaire (SUMMARY_ONLY=1).
set -euo pipefail

ENV_FILE="${ENV_FILE:-/etc/homelab-ops.env}"
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

: "${WEBHOOK_URL:?WEBHOOK_URL manquant dans ${ENV_FILE}}"
USERNAME="${USERNAME:-Homelab Ops}"
STATE_FILE="/var/tmp/healthwatch_state"
SUMMARY_ONLY="${SUMMARY_ONLY:-0}"

# Seuils alignés sur l'usage réel Pi 5
TEMP_CRIT=82        # °C
RAM_CRIT=90         # %
CPU_CRIT=85         # % (indicateur visuel uniquement, exclu des alertes automatiques)
FAN_HIGH_RPM=7000   # RPM

send_discord() {
  local title="$1" desc="$2" color="$3" flags="${4:-0}"
  local payload
  payload="$(jq -n \
    --arg username "$USERNAME" \
    --arg title "$title" \
    --arg desc "$desc" \
    --argjson color "$color" \
    --argjson flags "$flags" \
    '{username: $username, flags: $flags, embeds: [{title: $title, description: $desc, color: $color}]}'
  )"
  curl -fsS -H "Content-Type: application/json" \
       -X POST "$WEBHOOK_URL" \
       -d "$payload" >/dev/null
}

make_bar() {
  local pct="$1" width=16
  local filled=$(( pct * width / 100 ))
  (( filled > width )) && filled=$width
  (( filled < 0 )) && filled=0
  local empty=$(( width - filled ))
  printf "[%s%s]" "$(printf '%*s' "$filled" '' | tr ' ' '#')" "$(printf '%*s' "$empty" '' | tr ' ' '-')"
}

# --- Lecture des sondes matérielles ---
raw_temp=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo 0)
temp_c=$(( raw_temp / 1000 ))
temp_dec=$(( (raw_temp % 1000) / 100 ))
temp_pct=$(( (temp_c - 35) * 100 / 50 ))
(( temp_pct < 0 )) && temp_pct=0
(( temp_pct > 100 )) && temp_pct=100

fan_rpm=$(cat /sys/devices/platform/cooling_fan/hwmon/hwmon*/fan1_input 2>/dev/null | head -n1 || echo "0")
if [[ "$fan_rpm" =~ ^[0-9]+$ ]]; then
  fan_pct=$(( fan_rpm * 100 / 8000 ))
  (( fan_pct > 100 )) && fan_pct=100
else
  fan_pct=0
fi

throttled_raw=$(vcgencmd get_throttled 2>/dev/null | cut -d'=' -f2 || echo "0x0")

read -r ram_total ram_avail <<< "$(awk '/MemTotal/ {t=$2} /MemAvailable/ {a=$2} END {print int(t/1024), int(a/1024)}' /proc/meminfo)"
ram_used=$(( ram_total - ram_avail ))
ram_pct=$(( ram_used * 100 / ram_total ))

read -r load1 _ < /proc/loadavg
cpu_pct=$(awk -v l="$load1" 'BEGIN { p = int((l / 4.0) * 100); if (p > 100) p = 100; print p }')

# --- Évaluation des alertes ---
alerts=()
if (( temp_c >= TEMP_CRIT )); then
  alerts+=("🌡️ **Température critique** : ${temp_c}.${temp_dec}°C (seuil ${TEMP_CRIT}°C)")
fi
if [[ "$fan_rpm" =~ ^[0-9]+$ ]] && (( fan_rpm == 0 && temp_c >= 65 )); then
  alerts+=("🌀 **Ventilateur à l'arrêt** : 0 RPM alors que le SoC est à ${temp_c}°C")
elif [[ "$fan_rpm" =~ ^[0-9]+$ ]] && (( fan_rpm > FAN_HIGH_RPM )); then
  alerts+=("🌀 **Ventilateur à régime élevé** : ${fan_rpm} RPM (> ${FAN_HIGH_RPM} RPM)")
fi
if (( ram_pct >= RAM_CRIT )); then
  alerts+=("🧠 **RAM saturée** : ${ram_pct}% (${ram_used} Mo / ${ram_total} Mo)")
fi
if [[ "$throttled_raw" != "0x0" ]]; then
  alerts+=("⚡ **Alerte alimentation / bridage** : \`${throttled_raw}\`")
fi

# --- Mode Récapitulatif Hebdomadaire ---
if [[ "$SUMMARY_ONLY" == "1" ]]; then
  when="$(LC_ALL=C date '+%A %d %B %Y %H:%M')"
  uptime_str="$(uptime -p | sed 's/^up //')"
  temp_warn=""; (( temp_c >= 75 )) && temp_warn=" ⚠️"; (( temp_c >= TEMP_CRIT )) && temp_warn=" 🔥"
  fan_warn="";  [[ "$fan_rpm" =~ ^[0-9]+$ ]] && (( (fan_rpm == 0 && temp_c >= 65) || fan_rpm > FAN_HIGH_RPM )) && fan_warn=" 🔥"
  cpu_warn="";  (( cpu_pct >= 70 )) && cpu_warn=" ⚠️"; (( cpu_pct >= CPU_CRIT )) && cpu_warn=" 🔥"
  ram_warn="";  (( ram_pct >= 75 )) && ram_warn=" ⚠️"; (( ram_pct >= RAM_CRIT )) && ram_warn=" 🔥"
  pwr_text="OK"; [[ "$throttled_raw" != "0x0" ]] && pwr_text="Anomalie (${throttled_raw}) ⚠️"

  status_icon="✅"; color=3066993
  if (( ${#alerts[@]} > 0 )); then status_icon="⚠️"; color=15105570; fi

  desc="• 🌡️ **Température :** $(make_bar "$temp_pct") \`${temp_c}.${temp_dec}°C\`${temp_warn}
• 🌀 **Ventilateur :** $(make_bar "$fan_pct") \`${fan_rpm} RPM\`${fan_warn}
• ⚙️ **CPU :** $(make_bar "$cpu_pct") \`${cpu_pct}%\`${cpu_warn}
• 🧠 **RAM :** $(make_bar "$ram_pct") \`${ram_pct}%\`${ram_warn}
• ⚡ **Alimentation / Throttling :** \`${pwr_text}\` • **Uptime :** \`${uptime_str}\`"

  send_discord "${status_icon} Santé Hardware hebdomadaire (${when})" "$desc" "$color" 4096
  exit 0
fi

# --- Mode Surveillance Continue ---
prev_state="OK"
[[ -f "$STATE_FILE" ]] && prev_state="$(cat "$STATE_FILE")"

if (( ${#alerts[@]} > 0 )); then
  curr_state="ALERT:$(IFS='|'; echo "${alerts[*]}")"
  if [[ "$curr_state" != "$prev_state" ]]; then
    echo "$curr_state" > "$STATE_FILE"
    desc="$(printf "• %s\n" "${alerts[@]}")
• **État actuel :** \`${temp_c}.${temp_dec}°C\` | \`${fan_rpm} RPM\` | CPU \`${cpu_pct}%\` | RAM \`${ram_pct}%\`"
    send_discord "🚨 Alerte Santé Hardware — Homelab" "$desc" 15158332 0
  fi
else
  if [[ "$prev_state" != "OK" ]]; then
    echo "OK" > "$STATE_FILE"
    desc="Tous les paramètres matériels sont revenus à la normale :
• **Température :** \`${temp_c}.${temp_dec}°C\` (\`${fan_rpm} RPM\`)
• **CPU :** \`${cpu_pct}%\` | **RAM :** \`${ram_pct}%\` | **Alimentation / Throttling :** \`OK\`"
    send_discord "✅ Retour à la normale — Santé Hardware" "$desc" 3066993 4096
  fi
fi
