# Sécurité & Durcissement (Defense in Depth)

La plateforme applique une approche de **défense en profondeur** combinant réduction de surface WAN, authentification forte, détection comportementale et blocage au niveau du pare-feu noyau.

---

## 1. Exposition réseau minimale (Box & Hôte)

- **Seuls ports transférés depuis Internet (NAT box) :**
  - `80/tcp` et `443/tcp` → Nginx Proxy Manager (TLS Let's Encrypt, redirection HTTPS forcée).
  - `51820/udp` → WireGuard (`wg-easy`) pour l'accès d'administration distant.
- **Aucun port d'administration ouvert sur le WAN :** SSH (`2222/tcp`), admin NPM (`81`), Grafana (`3000`), Wetty (`2223`), qBittorrent WebUI (`8080`), Prowlarr (`9696`), `wg-easy` WebUI (`51821`), DNS (`53`) ne sont jamais transférés depuis Internet ; `FlareSolverr` n'expose aucun port sur l'hôte (uniquement interne sur `docker_default`).
- **Bindings locaux stricts :**
  - `wg-easy` WebUI : `192.168.1.100:51821:51821/tcp`
  - `dnsmasq` : `192.168.1.100:53:53/udp` et `192.168.1.100:53:53/tcp`
  - WebUI admin (`npm :81`, `grafana :3000`, `wetty :2223`, `qbittorrent :8080`, `prowlarr :9696`) : bindées sur `192.168.1.100` (LAN + WireGuard uniquement)
  - CrowdSec LAPI : `127.0.0.1:8085:8080/tcp` (loopback hôte uniquement pour le bouncer)
  - VictoriaMetrics, `vmalert`, Alertmanager, exporters, `mtail`, `flaresolverr` : **0 port publié sur l'hôte**.

---

## 2. Séparation Public vs Admin (NPM Access Lists + WireGuard + Split-Horizon DNS)

- **Services publics :** exposés en HTTPS via NPM (`media.homelab.example.com` / Jellyfin, `requests.homelab.example.com` / Seerr, `portal.homelab.example.com` / Homepage, `auth.homelab.example.com` / Dex OIDC).
- **Services d'administration & P2P :**
  - Accessibles uniquement depuis le LAN (`192.168.1.0/24`) ou le tunnel WireGuard (`10.8.0.0/24`).
  - Les Proxy Hosts NPM d'administration (`monit`, `proxy`, `ssh`, `dl`, `prowlarr`) sont protégés par une **Access List NPM** limitant l'accès aux plages privées (ou supprimés du WAN au profit d'un accès direct LAN/VPN).
  - **Split-horizon DNS (`dnsmasq`) :** ces noms résolvent vers `192.168.1.100` (avec réponse `NODATA` en IPv6 `AAAA` pour empêcher les clients mobiles 4G/5G dual-stack de contourner le tunnel VPN).
  - **Évolution réseau (Gluetun) :** le découpage des sous-réseaux Docker permet d'isoler ultérieurement le trafic sortant P2P (`qbittorrent`) dans un conteneur VPN sortant Gluetun sans impacter le VPN entrant WireGuard.

---

## 3. Détection & blocage actif : CrowdSec + Bouncer `nftables`

- **Collecte en lecture seule (`:ro`) :**
  - Logs d'accès NPM (`/var/log/npm/proxy-host-*_access.log`, collection `crowdsecurity/nginx-proxy-manager`).
  - Logs SSH `systemd-journald` (`/var/log/journal`, `/run/log/journal`, image `crowdsecurity/crowdsec:latest-debian`, collections `crowdsecurity/linux` + `crowdsecurity/sshd`).
- **Blocage noyau (`crowdsec-firewall-bouncer-nftables`) :**
  - Installé sur l'hôte, connecté à la LAPI sur `http://127.0.0.1:8085/`.
  - Configuré sur **`nftables_hooks: [input, forward]`** :
    - `input` bloque les attaques visant l'hôte (SSH, services `network_mode: host`).
    - `forward` bloque les attaques visant les conteneurs Docker en bridge (trafic DNAT vers NPM `80/443`).
- **Whitelist anti-lockout (`mywhitelists.yaml`) :**
  - `127.0.0.1`, `::1`, `192.168.1.0/24` (LAN), `10.8.0.0/24` (WireGuard), `172.16.0.0/12` (bridges Docker).
- **Auto-surveillance du bouncer :**
  - La règle `vmalert` **`CrowdSecBouncerInactive`** vérifie en continu `increase(cs_lapi_bouncer_requests_total[5m]) == 0` et alerte immédiatement sur Discord si le bouncer cesse de synchroniser ses règles `nftables`.

---

## 4. Durcissement SSH & gestion des secrets

- **OpenSSH :**
  - Port non standard (`2222/tcp`), authentification par clé **Ed25519** uniquement (`PasswordAuthentication no`, `PermitRootLogin no`), accès restreint au LAN/WireGuard.
  - Wetty (terminal web de secours) authentifié via clé SSH Ed25519 montée en `:ro` (jamais `/etc/shadow`).
- **Secrets :**
  - Aucun secret en clair dans les dépôts Git (`.env` ignorés via `.gitignore`, seuls `.env.example` sont versionnés).
  - Hash bcrypt (`PASSWORD_HASH`) obligatoire pour `wg-easy`.
  - Webhook Discord d'Alertmanager chargé depuis `.env` vers `/tmp/discord_webhook_url` (`chmod 600`) en RAM via `webhook_url_file`.
