# NetBird AWS Infrastructure Maintenance Guide

Operational and maintenance runbook for the self-hosted NetBird VPN stack on AWS deployed via CloudFormation (`netbird-aws-cfn.yaml`).

---

## 1. Architecture Overview

* **Compute**: AWS Graviton (`t4g.small` ARM64, Ubuntu 24.04 LTS).
* **Network**: Dedicated Elastic IP attached to the instance, mapped to Route 53 A-record (`netbird.<domain>`).
* **Ingress Ports**:
  * TCP 80: HTTP redirect and Let's Encrypt ACME verification.
  * TCP 443: HTTPS (Dashboard UI, REST API, gRPC HTTP/2, WebSocket relay).
  * UDP 3478: STUN NAT discovery.
  * UDP 49152–65535: Coturn TURN relay port range.
  * UDP 51820: Direct WireGuard peer traffic for the host's exit-node client.
  * Port 22: Closed. All shell access uses AWS Systems Manager (SSM).
* **Exit Node & Hardening**:
  * Native Linux `netbird` client (`pkgs.netbird.io` apt repo, kernel WireGuard) enrolled as peer `toaster-town` in group `pi-fleet-exit`.
  * Runs with `--block-lan-access --disable-dns --disable-client-routes` (blocks forwarded traffic to VPC `172.31.0.0/20` and Docker bridges; leaves host `systemd-resolved` untouched).
  * EC2 Instance Metadata Service enforces `HttpTokens: required` and `HttpPutResponseHopLimit: 1` so forwarded exit-node packets cannot reach `169.254.169.254`.
  * `SourceDestCheck` is disabled out-of-band via `aws ec2 modify-instance-attribute --instance-id <ID> --source-dest-check Value=false` (`AWS::EC2::Instance` in CloudFormation does not expose this property; re-apply after any future instance replacement. With `masquerade: true`, exit traffic still functions even if reverted).
  * Exit-node route (`toaster-town-exit`, `0.0.0.0/0`, `masquerade: true`, `skip_auto_apply: true`, peer group `pi-fleet-exit`, distribution group `All`) and primary nameserver group (`Default Public DNS`: `1.1.1.1`, `1.0.0.1`, distribution group `All`) live in the NetBird control plane.
* **Exit-Node Ad/Malware-Blocking DNS (AdGuard Home)**:
  * Single `adguard/adguardhome` container (pinned tag in `NetBirdHostConvergeDocument`), published strictly on the host's NetBird overlay IP (`5353` DNS, `8080` Web UI) via `docker-compose.override.yml`.
  * `nftables` hijack (`inet netbird_dns_hijack`) intercepts peer port-53 traffic arriving on `wt0` (IPv4 DNAT → `<overlay>:5353`; IPv6 port-53 rejected so dual-stack clients fall back cleanly to filtered IPv4 DNS).
* **Storage & Persistence**:
  * Root Volume: 20 GB gp3 (`DeleteOnTermination: false`).
  * Data Volume (`NetBirdDataVolume`): Dedicated 20 GB gp3 persistent volume mounted at `/mnt/netbird-data` (`LABEL=netbird-data` in `/etc/fstab`, `DeletionPolicy: Retain`).
  * Holds NetBird SQLite databases (`/mnt/netbird-data/data/`), Let's Encrypt certs (`/mnt/netbird-data/letsencrypt/`), SQLite backups (`/mnt/netbird-data/backups/`), and AdGuard Home state (`/mnt/netbird-data/adguard/{conf,work}`).
* **Auto-Healing**:
  * CloudWatch Alarm (`NetBirdRecoveryAlarm` on `StatusCheckFailed_System`) triggers `arn:aws:automate:<region>:ec2:recover` on underlying host hardware failure.

---

## 2. Administration & Access

Admin access uses AWS SSM Session Manager (no SSH port or bastion):

```bash
aws ssm start-session --target <INSTANCE_ID>
```

Switch to `ubuntu` if needed:

```bash
sudo su - ubuntu
```

---

## 3. Service Management (Docker Compose)

All services run via Docker Compose in `/home/ubuntu/netbird/infrastructure_files` (`docker-compose.yml` merged with `docker-compose.override.yml`).

### Expected Containers

```bash
cd /home/ubuntu/netbird/infrastructure_files
docker compose ps
```

* `netbird-server`
* `netbird-dashboard`
* `netbird-traefik`
* `netbird-adguardhome`

### View Logs / Restart

```bash
docker compose logs -f --tail=100
docker compose logs -f netbird-server
docker compose logs -f netbird-adguardhome
docker compose restart
```

---

## 4. Converging & Upgrading Host Services

A single CloudFormation-managed SSM Command Document (`ConvergeDocumentName` stack output) idempotently updates the NetBird server containers, upgrades the native `netbird` apt client, reconciles exit-node sysctls and client flags, deploys/updates AdGuard Home, and applies the `nftables` DNS hijack:

```bash
DOC_NAME=$(aws cloudformation describe-stacks \
  --stack-name netbird-server \
  --query "Stacks[0].Outputs[?OutputKey=='ConvergeDocumentName'].OutputValue" \
  --output text)

INSTANCE_ID=$(aws cloudformation describe-stacks \
  --stack-name netbird-server \
  --query "Stacks[0].Outputs[?OutputKey=='InstanceId'].OutputValue" \
  --output text)

aws ssm send-command \
  --instance-ids "$INSTANCE_ID" \
  --document-name "$DOC_NAME"
```

Logs write to `/var/log/netbird-converge.log`. To bump the pinned AdGuard Home tag, update `AdGuardImageTag` default in `netbird-aws-cfn.yaml` (or pass `--parameters AdGuardImageTag=vX.Y.Z`) and run the document.

---

## 4.1 Using the Exit Node from Client Devices

The `toaster-town-exit` route uses `skip_auto_apply = true`, so peers opt in explicitly:

```bash
# List available networks / exit nodes
netbird networks list

# Route internet egress and DNS through toaster.town (AWS us-east-1)
netbird networks select toaster-town-exit

# Return to direct internet egress and unfiltered DNS
netbird networks deselect toaster-town-exit
```

---

## 4.2 Exit-Node DNS Filtering (AdGuard Home)

Filtering follows **exit-node selection** automatically — including for peers on home/hotel Wi-Fi whose local DHCP server hands out an on-link router:

```text
NetBird pushes primary DNS 1.1.1.1 / 1.0.0.1 to group "All" (ignored by --disable-dns peers).

Exit node OFF:
  peer ──► 1.1.1.1 over physical NIC (direct, unfiltered) ──► doubleclick.net & google.com resolve

Exit node ON (0.0.0.0/0, ::/0 via toaster.town):
  peer ──► 1.1.1.1 over wt0 ──► nftables DNAT :53 ──► 100.65.138.149:5353 (AdGuard Home)
                                                          ├─ blocked (AdGuard DNS + HaGeZi Multi PRO) ──► NXDOMAIN
                                                          ├─ upstream DoH ──► https://security.cloudflare-dns.com/dns-query
                                                          └─ fallback (only if DoH fails) ──► 1.1.1.2 / 1.0.0.2
```

* **Port 5353, not 53**: the host NetBird client's embedded resolver owns overlay port 53; AdGuard Home binds strictly to `<overlay>:5353` (DNS) and `<overlay>:8080` (Web UI) and is unreachable on the public IP.
* **Hijack unit**: `/usr/local/sbin/netbird-dns-hijack-apply` (re-applied at boot by `netbird-dns-hijack.service`) creates `table inet netbird_dns_hijack` with IPv4 DNAT to `<overlay>:5353` and IPv6 `wt0` port-53 `reject` so dual-stack peers fall back immediately to filtered IPv4 DNS. Inspect with `nft list table inet netbird_dns_hijack`.
* **Blocking & lists**: `blocking_mode: nxdomain` so blocked domains are genuinely unresolvable. Filter lists (`AdGuard DNS filter` + `HaGeZi Multi PRO`) auto-update every 24 hours natively inside AdGuard Home.
* **Config persistence**: `/mnt/netbird-data/adguard/conf/AdGuardHome.yaml` (`0600`) is bootstrapped once on first run so Web UI allowlists and edits survive subsequent converge runs.
* **Encrypted DNS limitation**: clients using their own browser/OS DoH/DoT (TCP 443/853) bypass port-53 interception; peers not using the exit node are intentionally unfiltered.

### AdGuard Home Web UI & Admin Password

* **URL**: `http://100.65.138.149:8080` (reachable only from NetBird mesh peers).
* **Username**: `admin`
* **Password retrieval**: self-provisioned on first converge into AWS SSM Parameter Store (`SecureString`). Only its `bcrypt` hash is written to `AdGuardHome.yaml` on disk:

  ```bash
  aws ssm get-parameter \
    --name /netbird/toaster-town/adguard-password \
    --with-decryption \
    --query Parameter.Value --output text
  ```

* **Password rotation**: update the SSM parameter, regenerate the bcrypt hash in `AdGuardHome.yaml` (while stopped) or update via the Web UI, and restart `netbird-adguardhome`.
* **Allowlisting a broken site**: add a custom rule (e.g. `@@||example.com^`) in the Web UI under *Filters → Custom filtering rules* — no redeploy needed.

### Verifying Exit-Node DNS

From a NetBird mesh peer (using ordinary system DNS):

```bash
# Exit node ON:
netbird networks select toaster-town-exit
dig doubleclick.net              # status: NXDOMAIN
dig google.com +short            # resolves
curl -s https://api.ipify.org    # 98.89.228.251

# Exit node OFF:
netbird networks deselect toaster-town-exit
dig doubleclick.net +short       # resolves
dig google.com +short            # resolves

# Public interface must NOT expose DNS or Web UI:
dig +time=2 +tries=1 @98.89.228.251 google.com     # times out
curl -s --max-time 3 http://98.89.228.251:8080/    # times out
```

---

## 5. OS & Security Patching

Apply OS updates in-place via SSM rather than replacing the EC2 instance in CloudFormation:

```bash
sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y
sudo apt-get autoremove -y

if [ -f /var/run/reboot-required ]; then
  sudo reboot
fi
```

Docker containers (`restart: unless-stopped`), `netbird.service`, and `netbird-dns-hijack.service` start automatically on boot.

---

## 6. Backup & Disaster Recovery

### Automated Backups

`/etc/cron.daily/netbird-sqlite-backup` creates daily non-blocking SQLite backups in `/mnt/netbird-data/backups/` with 7-day retention.

### Manual On-Demand Backup

```bash
DATE=$(date +%Y%m%d_%H%M%S)
sudo sqlite3 /mnt/netbird-data/data/store.db ".backup /mnt/netbird-data/backups/manual_store_$DATE.db"
sudo sqlite3 /mnt/netbird-data/data/idp.db ".backup /mnt/netbird-data/backups/manual_idp_$DATE.db"
```

### EBS Snapshots

```bash
aws ec2 create-snapshot \
  --volume-id <DATA_VOLUME_ID> \
  --description "Pre-maintenance NetBird data volume snapshot"
```

### Disaster Recovery (Re-attaching Data Volume)

`NetBirdDataVolume` has `DeletionPolicy: Retain` and survives stack deletion or instance failure:

1. Attach the existing volume as `/dev/xvdf` on the replacement instance and mount `/dev/disk/by-label/netbird-data` at `/mnt/netbird-data`.
2. Re-apply EC2 instance attributes that CloudFormation `AWS::EC2::Instance` cannot declare:
   ```bash
   aws ec2 modify-instance-attribute --instance-id <NEW_ID> --source-dest-check Value=false
   aws ec2 modify-instance-metadata-options --instance-id <NEW_ID> --http-tokens required --http-put-response-hop-limit 1
   ```
3. Run the `ConvergeDocumentName` SSM document to restore containers, exit-node client, AdGuard Home, and the `nftables` DNS hijack.

---

## 7. CloudFormation Updates

Always deploy changes to `netbird-aws-cfn.yaml` via Change Sets:

```bash
aws cloudformation create-change-set \
  --stack-name netbird-server \
  --change-set-name cfn-update \
  --template-body file://netbird-aws-cfn.yaml \
  --capabilities CAPABILITY_IAM \
  --change-set-type UPDATE

aws cloudformation describe-change-set \
  --stack-name netbird-server \
  --change-set-name cfn-update
```

**Verify that `NetBirdInstance` does NOT show `Replacement: True`** (`AmiId` is pinned to prevent accidental replacement), then execute:

```bash
aws cloudformation execute-change-set \
  --stack-name netbird-server \
  --change-set-name cfn-update
```
