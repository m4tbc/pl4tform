# Stratégie de Sauvegarde & PRA / DRP

## 1. Principes & planification

- **Fréquence :** sauvegarde complète automatisée chaque lundi à `04h00` via `crontab` root (`0 4 * * 1 /usr/local/bin/backup_platform.sh >> /var/log/backup_platform.log 2>&1`).
- **Mécanisme :**
  1. Pose d'un verrou `/run/backup.lock` et mise en pause de la surveillance d'événements Docker pour éviter les faux positifs Discord.
  2. Arrêt propre (`docker stop -t 30`) des services applicatifs à base de données afin de garantir la cohérence des fichiers (les services d'infrastructure VPN `wg-easy`, DNS `dnsmasq` et pare-feu `monitoring-crowdsec` restent actifs).
  3. Création d'une archive compressée `tar -czf` dans `/tmp/homelab_backups/`.
  4. Redémarrage immédiat des conteneurs et vérification de l'état `Running` (alerte Discord si un service ne repart pas).
  5. Transfert chiffré vers le stockage cloud via **`rclone copy`** et application d'une **rétention glissante de 5 archives**.
  6. Notification Discord de fin avec taille de l'archive et durée.

---

## 2. Périmètre sauvegardé vs exclusions justifiées

### Inclus dans l'archive
- **Stacks & configs Docker :** `/home/admin/docker/` (compose files, `.env`, configs NPM + certificats Let's Encrypt, configs `wireguard/config/wg0.*`, `dnsmasq.conf`, provisioning Grafana, règles `alerts.yml` / `scrape.yml`, configs/whitelists/credentials CrowdSec, programme `mtail`).
- **Scripts d'exploitation :** `/usr/local/bin/` + export de la `crontab` root.
- **Fichiers système critiques hors `~/docker` :**
  - `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml` (config `nftables` + clé API du bouncer)
  - `/etc/sysctl.d/99-homelab-swap.conf` (`vm.swappiness=10`)
  - `/boot/firmware/cmdline.txt` (`cgroup_enable=memory cgroup_memory=1`)
  - `/etc/fstab`, `/etc/ssh`, `/home/admin/.ssh`, `/etc/homelab-ops.env`, `/root/.config/rclone/rclone.conf`, unités systemd personnalisées.

### Exclusions volontaires (pour maîtriser taille & intégrité)
| Chemin exclu | Justification |
|---|---|
| `monitoring/data/victoriametrics/*` | Séries temporelles TSDB volumineuses et non critiques pour un PRA applicatif |
| `monitoring/data/grafana/*` | Dashboards et datasources 100 % provisionnés par fichiers dans `grafana/provisioning/` |
| `monitoring/data/crowdsec/*` | Base SQLite ouverte en écriture à chaud (blocklists CAPI régénérées automatiquement au démarrage) |
| `monitoring/data/alertmanager/*` | État transitoire des silences/notifications |
| `npm/data/logs/*`, `*/cache/*`, `*/transcodes/*`, `*/metadata/*` | Journaux et caches régénérables |
| `*/*.bak`, binaires statiques lourds | Fichiers temporaires inutiles dans les archives cloud |

---

## 3. Objectifs & Procédure de Restauration (PRA / DRP)

- **RPO cible :** 7 jours (hebdomadaire, déclenchable manuellement avant toute opération majeure).
- **RTO cible :** ~30–45 minutes sur un Raspberry Pi 5 fraîchement flashé.

### Étapes de restauration bare-metal
1. **Installer Raspberry Pi OS 64-bit Lite (Debian 12)**, activer SSH par clé Ed25519 et installer `docker`, `docker-compose`, `rclone`, `jq`, `curl`.
2. **Récupérer la dernière archive** depuis le stockage cloud :
   ```bash
   rclone copy cloud:Backups_Homelab/homelab_backup_YYYY-MM-DD_HH-MM.tar.gz /tmp/
   ```
3. **Extraire l'archive et restaurer la configuration système :**
   ```bash
   sudo tar -xzf /tmp/homelab_backup_YYYY-MM-DD_HH-MM.tar.gz -C /tmp/restore
   sudo cp -a /tmp/restore/home/admin/docker /home/admin/
   sudo cp -a /tmp/restore/usr/local/bin/* /usr/local/bin/
   sudo cp /tmp/restore/etc/sysctl.d/99-homelab-swap.conf /etc/sysctl.d/
   sudo cp /tmp/restore/boot/firmware/cmdline.txt /boot/firmware/cmdline.txt
   sudo crontab /tmp/restore/tmp/homelab_backups/root_crontab.txt
   sudo reboot
   ```
4. **Relancer les stacks Docker :**
   ```bash
   cd /home/admin/docker && docker-compose up -d
   cd /home/admin/docker/monitoring && docker-compose up -d
   cd /home/admin/docker/wireguard && docker-compose up -d
   cd /home/admin/docker/dnsmasq && docker-compose up -d
   ```
5. **Réinstaller le bouncer firewall CrowdSec** (`crowdsec-firewall-bouncer-nftables`), restaurer `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml` (`chmod 600`), puis vérifier `sudo nft list table ip crowdsec` et `docker exec monitoring-crowdsec cscli bouncers list`.
6. **Valider :** vérifier les targets VictoriaMetrics (`up == 1`), Grafana, le tunnel WireGuard et les sondes Blackbox.
