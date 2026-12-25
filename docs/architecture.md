# Architecture de la Plateforme Homelab

## Vue d'ensemble des flux réseau

```mermaid
flowchart TB
    INET["Internet / Clients WAN (4G/5G, Externe)"]

    subgraph BOX["Routeur / Box Internet (NAT Minimal)"]
        NAT_HTTP["NAT TCP 80 / 443"]
        NAT_WG["NAT UDP 51820"]
    end

    subgraph RPI["Raspberry Pi 5 — 192.168.1.100 (Debian 12 Headless, nftables)"]
        NFT["nftables + CrowdSec Bouncer (hooks: input & forward)"]

        subgraph EDGE["Couche Edge & Accès"]
            NPM["Nginx Proxy Manager (docker_default, 80/443, Admin :81)"]
            WG["WireGuard wg-easy (wireguard_net 172.25.0.0/24, tunnel 10.8.0.0/24)"]
            DNS["dnsmasq Split-Horizon (dnsmasq_net 172.26.0.0/24, 192.168.1.100:53)"]
        end

        subgraph PUB["Zone Services Publics (HTTPS via NPM)"]
            MEDIA["Jellyfin Media Server (media.homelab.example.com)"]
            SEERR["Seerr Requests (requests.homelab.example.com)"]
            PORTAL["Portal / Homepage (portal.homelab.example.com)"]
            AUTH["OIDC / Dex (auth.homelab.example.com)"]
        end

        subgraph PRIV["Zone Admin & P2P — LAN 192.168.1.0/24 & VPN 10.8.0.0/24 Uniquement"]
            GRAFANA["Grafana (monit.homelab.example.com)"]
            NPM_ADM["NPM Admin (proxy.homelab.example.com)"]
            WETTY["Wetty Web Terminal (ssh.homelab.example.com)"]
            QBIT["qBittorrent P2P (dl.homelab.example.com)"]
            PROW["Prowlarr Indexers (prowlarr.homelab.example.com)"]
            SSH["OpenSSH Host (:2222, Ed25519)"]
            WG_UI["wg-easy WebUI (192.168.1.100:51821)"]
        end

        subgraph INT["Services Strictement Internes (0 port hôte)"]
            FLARE["FlareSolverr (docker_default interne)"]
        end

        subgraph OBS["Observabilité & Défense Active (monitoring_net 172.20.0.0/16)"]
            VM["VictoriaMetrics TSDB (90j, scrape 60s)"]
            VMALERT["vmalert (23 règles, 60s)"]
            AM["Alertmanager (Go template -> Discord)"]
            CS["CrowdSec LAPI + Parsers (NPM logs :ro + journald SSH :ro)"]
            EXP["node_exporter / cAdvisor / blackbox_exporter / mtail"]
        end

        subgraph DRP["Automatisation & Sauvegarde (cron root)"]
            BKP["backup_platform.sh (tar + exclusions + rclone)"]
            HW["healthwatch_discord.sh (temp/fan/throttling)"]
        end
    end

    CLOUD["Stockage Cloud (rclone, rétention 5 archives)"]
    DISCORD["Discord Webhooks (Alertes & Rapports)"]

    INET --> NAT_HTTP --> NFT --> NPM
    INET --> NAT_WG --> NFT --> WG

    WG -->|"Split-horizon DNS (53/UDP+TCP)"| DNS
    WG -->|"Split tunneling (10.8.0.0/24, 192.168.1.0/24)"| PRIV

    NPM --> PUB
    NPM -->|"Access List LAN/VPN uniquement"| PRIV
    PROW -->|"docker_default interne"| FLARE

    CS -->|"Décisions ban (127.0.0.1:8085)"| NFT
    EXP --> VM
    CS -->|"Metrics :6060"| VM
    VM --> VMALERT --> AM --> DISCORD
    VM --> GRAFANA

    BKP --> CLOUD
    BKP --> DISCORD
    HW --> DISCORD
```

---

## Segmentation des réseaux Docker

Chaque stack dispose de son propre réseau bridge afin d'isoler les flux et d'éviter tout conflit d'adressage :

| Réseau / Plage | Sous-réseau | Rôle |
|---|---|---|
| LAN hôte (`eth0`) | `192.168.1.0/24` | Réseau local (hôte Pi 5 : `192.168.1.100`) |
| Tunnel WireGuard (`wg0`) | `10.8.0.0/24` | Clients VPN entrants (PC, mobile, tablette) |
| `docker_default` | `172.19.0.0/16` | Reverse proxy NPM, Seerr, qBittorrent, Prowlarr, FlareSolverr (interne) et Dex OIDC |
| `host` (réseau hôte) | `192.168.1.100` | Jellyfin (découverte DLNA/LAN + décodage matériel Pi 5) et OpenSSH |
| `monitoring_net` | `172.20.0.0/16` | Stack complète VictoriaMetrics, Alertmanager, Grafana, CrowdSec, exporters |
| `wireguard_net` | `172.25.0.0/24` | Conteneur `wg-easy` isolé (prêt pour extension VPN sortant ultérieure) |
| `dnsmasq_net` | `172.26.0.0/24` | Résolveur split-horizon `dnsmasq` |

---

## Budget mémoire & discipline conteneurs

Sur un Raspberry Pi 5 (8 Go RAM, `vm.swappiness=10`), chaque service déclare un plafond explicite (`mem_limit`), un quota `cpus`, un `healthcheck` et une rotation de logs JSON (`max-size: 10m`, `max-file: 3`) :

| Service | `mem_limit` | RAM réelle typique | Rôle |
|---|---:|---:|---|
| `victoriametrics` | 512m | 80–150 Mo | TSDB 90 jours |
| `grafana` | 384m | 100–160 Mo | Dashboards provisionnés |
| `cadvisor` | 256m | 50–80 Mo | Métriques conteneurs filtrées |
| `crowdsec` | 256m | 80–130 Mo | IDS logs NPM + SSH `journald` |
| `alertmanager` | 128m | 20–30 Mo | Routage/déduplication Discord |
| `wg-easy` | 128m | 25–40 Mo | Serveur WireGuard + WebUI locale |
| `vmalert` / `node_exporter` / `blackbox` / `mtail` | 64m chacun | 10–25 Mo chacun | Évaluation règles & sondes |
| `dnsmasq` | 32m | ~5 Mo | Split-horizon DNS |
| `jellyfin` | 2048m | 300–600 Mo | Serveur média (accélération V4L2/DRI) |
| `qbittorrent` | 1536m | 200–900 Mo | Client P2P (ISO Linux / datasets open source) |
| `seerr` / `flaresolverr` | 512m chacun | 100–250 Mo | Demandes média / solveur HTTP interne |
| `prowlarr` | 384m | 100–180 Mo | Gestionnaire d'indexeurs (LAN/VPN only) |
