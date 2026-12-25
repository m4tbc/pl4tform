# pl4tform — Homelab DevOps Platform (Raspberry Pi 5 ARM64)

Architecture **Cloud / DevOps / SRE** auto-hébergée sur **Raspberry Pi 5 (8 Go RAM, ARM64, Debian 12 Bookworm headless)** : exposition réseau minimale, accès d'administration zéro-trust via **WireGuard + Split-Horizon DNS**, défense active **CrowdSec + `nftables`**, observabilité légère (**VictoriaMetrics + Grafana + Alertmanager**) et **PRA/DRP automatisé** vers le cloud.

> Ce dépôt est une version **entièrement anonymisée** d'une plateforme de production personnelle (domaine générique `homelab.example.com`, aucun secret, aucune donnée runtime).

---

## Contexte matériel & contraintes d'exploitation

| Composant | Spécification / Réglage |
|---|---|
| **Hôte** | Raspberry Pi 5 Model B (Quad-core Cortex-A76 ARM64, 8 Go RAM) |
| **OS** | Debian 12 (Bookworm) headless (`multi-user.target`, interface graphique désactivée) |
| **Stockage système** | Partition `/` `ext4` (stockage exclusif pour Docker, TSDB et logs) |
| **Tuning noyau** | `vm.swappiness=10` (`/etc/sysctl.d/99-homelab-swap.conf`), `cgroup_enable=memory cgroup_memory=1` (`/boot/firmware/cmdline.txt`) |
| **Gouvernance conteneurs** | `mem_limit`, `cpus`, `healthcheck`, `restart: unless-stopped`, rotation de logs (`10m` × 3) sur chaque service |

---

## Choix d'architecture clés

### 1. VictoriaMetrics single-node plutôt que Prometheus
- **Empreinte RAM divisée par 3 à 4** sur ARM64 (~80–150 Mo réels vs 400–800 Mo sur Prometheus à cardinalité équivalente), laissant une large marge sur 8 Go de RAM.
- **Compression TSDB élevée** permettant **90 jours de rétention** (`-retentionPeriod=90d`) avec un scrape à `60s` sans exploser la partition système.
- **Compatibilité PromQL** native avec Grafana et évaluation des règles d'alerte confiée au compagnon léger **`vmalert`** (`mem_limit: 64m`).

### 2. Accès d'administration via WireGuard (`wg-easy`) + Split-Horizon DNS (`dnsmasq`)
- **Surface WAN minimale :** seuls `80/tcp`, `443/tcp` (reverse proxy) et `51820/udp` (WireGuard) sont exposés sur la box ; **aucun port SSH ni console d'admin ouvert sur Internet**.
- **Split tunneling WireGuard** (`10.8.0.0/24, 192.168.1.0/24`) : le trafic Internet mobile/client sort directement par la connexion locale, seuls les flux vers le LAN et le VPN empruntent le tunnel.
- **Split-horizon DNS (`dnsmasq` bindé strictement sur `192.168.1.100:53`) :** les sous-domaines d'admin (`monit`, `proxy`, `ssh` `.homelab.example.com`) résolvent vers `192.168.1.100` (avec `NODATA` IPv6 pour éviter tout contournement 4G/5G), tandis que les services publics continuent de résoudre via les DNS publics (`1.1.1.1` / `9.9.9.9`).

### 3. Défense en profondeur (Defense in Depth)
- **CrowdSec (conteneur Debian avec `journalctl` + logs NPM `:ro`)** + **bouncer hôte `crowdsec-firewall-bouncer-nftables`** branché sur les chaînes `input` (SSH/hôte) **et** `forward` (trafic DNAT vers les conteneurs Docker).
- **Whitelist stricte** (`192.168.1.0/24`, `10.8.0.0/24`, `172.16.0.0/12`) pour prévenir tout auto-bannissement.
- **Injection de secrets en mémoire :** le webhook Discord d'Alertmanager est injecté depuis `.env` vers `/tmp/discord_webhook_url` (`chmod 600`) au démarrage et lu via `webhook_url_file` — jamais stocké en clair dans `alertmanager.yml`.

### 4. Observabilité & Alerting actionnable
- **Collecteurs :** `node_exporter` (CPU, RAM, swap, disque `/`, température CPU, ventilateur PWM RPM), `cAdvisor` (filtré, sans scan disque/exFAT), `blackbox_exporter` (probes HTTP/TCP), `mtail` (RPM HTTP par sous-domaine et répartition `2xx`/`3xx`/`401`/`403`/`404`/`5xx` depuis les logs NPM en `:ro`).
- **23 règles `vmalert` exigeantes** couvrant supervision, hardware Pi 5 (température `>= 82°C`/`85°C`, ventilateur `0 RPM` ou `> 7000 RPM`), disponibilité/latence services, trafic HTTP `mtail`, et sécurité CrowdSec (y compris détection de panne du bouncer `nftables`).
- **Template Discord Go natif** : alertes `FIRING` / `RESOLVED` structurées avec contexte, diagnostic et **commandes exactes de remédiation** (`action`).

### 5. Stack applicative Média & P2P (`stacks/media/`)
Stack dédiée à l'**auto-hébergement de médias personnels** et au **téléchargement P2P de contenus libres de droit** (ex. ISO Linux, datasets open source), conçue avec une approche SRE :
- **Composants :** `Jellyfin` (serveur média avec accélération matérielle V4L2/DRI sur Pi 5), `Seerr` (portail de requêtes), `qBittorrent` (client P2P), `Prowlarr` (gestionnaire d'indexeurs) et `FlareSolverr` (résolution HTTP interne).
- **Maîtrise mémoire & ressources :** chaque service est borné (`mem_limit`, `cpus`, rotation des logs `10m` × 3) afin d'empêcher les caches P2P ou un pic de transcodage de saturer les 8 Go de RAM ou de pousser la supervision dans le swap (`vm.swappiness=10`).
- **Isolation réseau & exposition sélective :** seuls `Jellyfin` (`media.homelab.example.com`) et `Seerr` (`requests.homelab.example.com`) sont exposés en HTTPS via Nginx Proxy Manager ; `qBittorrent` et `Prowlarr` sont restreints au LAN/WireGuard (bind local + split-horizon DNS), `FlareSolverr` n'expose aucun port sur l'hôte (interne à `docker_default`), et la topologie reste prête pour isoler ultérieurement le trafic sortant P2P via un conteneur **Gluetun**.

### 6. Sauvegarde & PRA/DRP
- Archivage hebdomadaire automatisé (`cron` + `tar` + `rclone` vers stockage cloud, rétention 5 archives) incluant les configs Docker, scripts `/usr/local/bin` et fichiers système critiques (`/boot/firmware/cmdline.txt`, `/etc/sysctl.d/99-homelab-swap.conf`, config bouncer CrowdSec), tout en excluant les bases à chaud et données régénérables (TSDB, SQLite CrowdSec, caches).

---

## Arborescence du dépôt

```text
pl4tform/
├── README.md
├── .gitignore
├── docs/
│   ├── architecture.md          # Schéma Mermaid & flux réseau
│   ├── security.md              # Modèle de sécurité & durcissement
│   └── backup-drp.md            # Stratégie de sauvegarde & procédure PRA
├── stacks/
│   ├── reverse-proxy/           # Nginx Proxy Manager (exposition HTTPS + Access Lists)
│   ├── media/                   # Jellyfin, Seerr, qBittorrent, Prowlarr, FlareSolverr (médias perso & P2P libre)
│   ├── vpn/                     # WireGuard (wg-easy, split tunneling)
│   ├── dns/                     # dnsmasq (split-horizon DNS local)
│   ├── web-terminal/            # Wetty (terminal SSH web par clé Ed25519)
│   └── monitoring/              # VictoriaMetrics, vmalert, Alertmanager, Grafana, CrowdSec, mtail, exporters
└── scripts/
    ├── backup_platform.sh       # Sauvegarde automatisée + rétention cloud + notif Discord
    └── healthwatch_discord.sh   # Sondes hardware indépendantes (température, fan, throttling)
```

---

## Documentation détaillée

- [Architecture & flux réseau](docs/architecture.md)
- [Sécurité & durcissement](docs/security.md)
- [Sauvegarde & Plan de Reprise d'Activité (PRA/DRP)](docs/backup-drp.md)
