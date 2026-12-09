# NetBird AWS Infrastructure Maintenance Guide

This document describes operational and maintenance procedures for the self-hosted NetBird VPN stack on AWS deployed via CloudFormation (`netbird-aws-cfn.yaml`).

---

## 1. Architecture Overview

* **Compute**: AWS Graviton (`t4g.small` ARM64, Ubuntu 24.04 LTS).
* **Network**: Dedicated Elastic IP attached directly to the instance, mapped to Route 53 A-record (`netbird.<domain>`).
* **Ingress Ports**:
  * TCP 80: HTTP redirect and Let's Encrypt ACME verification.
  * TCP 443: HTTPS (Dashboard UI, REST API, gRPC HTTP/2, WebSocket relay).
  * UDP 3478: STUN NAT discovery.
  * UDP 49152–65535: Coturn TURN relay port range.
  * UDP 51820: Direct WireGuard peer traffic for the host's exit node client.
  * Port 22: Closed. All shell access is managed via AWS Systems Manager (SSM).
* **Exit Node & Hardening**:
  * Native Linux `netbird` client (`pkgs.netbird.io` apt repo, kernel WireGuard) enrolled as peer `toaster-town` in group `pi-fleet-exit`.
  * Runs with `--block-lan-access --disable-dns --disable-client-routes` (drops forwarded traffic to VPC `172.31.0.0/20` and Docker bridges `172.30.0.0/24`, `172.17.0.0/16`; leaves host DNS untouched).
  * EC2 Instance Metadata Service enforces `HttpTokens: required` and `HttpPutResponseHopLimit: 1` so forwarded exit-node packets cannot reach `169.254.169.254`.
  * `SourceDestCheck` is disabled on the instance via `aws ec2 modify-instance-attribute --instance-id <ID> --source-dest-check Value=false`. It cannot be declared in the CloudFormation template: `AWS::EC2::Instance` has no such property (`DisableSourceDestCheck` exists only on Launch Templates/ASGs and fails template validation), and any future instance replacement must re-apply it. With `masquerade: true` on the exit route, exit traffic still functions even if the attribute reverts to `true` (return packets then address the instance itself).
  * Exit node route (`toaster-town-exit`, `0.0.0.0/0`, `masquerade: true`, `skip_auto_apply: true`) is managed declaratively via Terraform (`infrastructure_files/terraform/`). DNS filtering is deliberately **not** a nameserver push — a push filters every mesh peer regardless of exit-node selection; instead the exit node host hijacks peer port-53 egress to Pi-hole (see §4.3).
  * Pi-hole v6 + dnsproxy DoH sidecar run as a Docker Compose override on the host, seeded and maintained by the `NetBirdDnsConvergeDocument` SSM document. The same document installs the port-53 DNAT hijack (`inet netbird_dns_hijack` nft table via `/usr/local/sbin/netbird-dns-hijack-apply` + `netbird-dns-hijack.service` systemd unit).
* **Storage & Persistence**:
  * Root Volume: 20 GB gp3 (`DeleteOnTermination: false`).
  * Data Volume (`NetBirdDataVolume`): Dedicated 20 GB gp3 persistent volume mounted to `/mnt/netbird-data` (`LABEL=netbird-data` in `/etc/fstab`, `DeletionPolicy: Retain`).
  * SQLite DB (`store.db`, `idp.db`, `events.db`, `access_logs.db`) and Let's Encrypt certificates (`acme.json`) live on the persistent data volume and are bind-mounted into Docker containers.
* **Auto-Healing**:
  * CloudWatch Alarm (`NetBirdRecoveryAlarm` on `StatusCheckFailed_System`) triggers `arn:aws:automate:<region>:ec2:recover` if underlying host hardware degrades.

---

## 2. Administration & Access

Admin access is conducted via AWS SSM Session Manager (no open SSH port or bastion needed).

### Connect to Instance Shell
```bash
aws ssm start-session --target <INSTANCE_ID>
```

Switch to root or ubuntu user:
```bash
sudo su - ubuntu
```

---

## 3. Service Management (Docker Compose)

All NetBird services run via Docker Compose in `/home/ubuntu/netbird/infrastructure_files`.

### Inspect Container Status
```bash
cd /home/ubuntu/netbird/infrastructure_files
docker compose ps
```

Expected containers:
* `netbird-dashboard`
* `netbird-traefik`
* `netbird-server`

### View Logs
```bash
# All services
docker compose logs -f --tail=100

# Specific service
docker compose logs -f netbird-server
docker compose logs -f netbird-traefik
```

### Restart Services
```bash
cd /home/ubuntu/netbird/infrastructure_files
docker compose restart
```

---

## 4. Upgrading NetBird (Server & Exit Node Client)

Use the CloudFormation-managed SSM Command Document (`ConvergeDocumentName` stack output) to idempotently update both the NetBird Docker server containers and the native `netbird` exit-node client:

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

This runs `/var/log/netbird-converge.log` on the host, pulling updated `netbird-server` / `dashboard` images, upgrading the `netbird` apt package, reconciling exit-node sysctl parameters, and verifying client enrollment (`--block-lan-access --disable-dns --disable-client-routes`).

---

## 4.1 Using the Exit Node from Client Devices

The `toaster-town-exit` route is configured with `skip_auto_apply = true` so clients opt in explicitly:

```bash
# List available exit nodes / networks
netbird networks list

# Route internet egress through toaster.town (AWS us-east-1)
netbird networks select toaster-town-exit

# Stop using the exit node
netbird networks deselect toaster-town-exit
```

---

## 4.2 Control-Plane Configuration as Code (Terraform)

NetBird exit-node routing, setup key provisioning (stored as SSM Parameter Store `SecureString` `/netbird/toaster-town/setup-key`), and exit-node public DNS live in `infrastructure_files/terraform/`:

```bash
cd infrastructure_files/terraform
export NB_PAT="<netbird-admin-pat>"   # never commit tokens
terraform init
terraform plan
terraform apply
```

---

## 4.3 Ad/Malware-Blocking DNS Resolver (Pi-hole)

Filtering follows **exit-node usage**: while a peer's traffic traverses the exit-node route, its port-53
egress arriving on the host's `wt0` interface is DNAT'd to the local Pi-hole resolver. A peer that is not
using the exit node never reaches the resolver and keeps its ordinary DNS.

```
peer (exit node selected)                       host: netbird.toaster.town
  dig doubleclick.net ──► tunnel (0.0.0.0/0) ──► wt0 ─ DNAT :53 ─► 100.65.138.149:5353 ─► Pi-hole v6
peer (exit node NOT selected) ──► physical NIC ─► ordinary resolver (unfiltered)          (gravity: Hagezi Multi PRO + StevenBlack)
                                                                                             |
                                                                    +-- dnsproxy :5053 --DoH--> security.cloudflare-dns.com (1.1.1.2/1.0.0.2 malware)
                                                                    +-- 1.1.1.2 / 1.0.0.2 plain fallback
```

- **Hijack**: `nft add rule inet netbird_dns_hijack prerouting iifname "wt0" ... dport 53 dnat ip to <overlay>:5353`,
  applied idempotently by `/usr/local/sbin/netbird-dns-hijack-apply` (flush-then-add) and re-applied at boot
  by `netbird-dns-hijack.service`. Inspect with `nft list table inet netbird_dns_hijack`.
- **Port 5353, not 53**: the host NetBird client's embedded resolver owns overlay port 53; Pi-hole is
  published on the overlay IP at 5353 (DNS) and 8080 (web UI) only — never on the public interface.
- **Blocking mode**: `NXDOMAIN` (`dns.blocking.mode NX`), so filtered domains are genuinely unresolvable.
- **Gravity lists**: HaGeZi Multi PRO (`adblock/pro.txt`) + StevenBlack unified, seeded idempotently by
  the DNS converge document; refreshed daily by `/etc/cron.daily/netbird-pihole-gravity` (plus the
  container's built-in weekly cron). Note: Pi-hole v6 gravity silently drops adlist URLs containing `@`
  (jsdelivr `@latest` links) — the template uses raw GitHub URLs for this reason. Coverage note: the two
  seeded lists do **not** block dynamic-DNS domains (zero `no-ip`/`noip` entries in gravity as of 2026-12-09);
  HaGeZi's `native/dyndns.txt` list adds that coverage if wanted.

### Pi-hole Web UI and admin password

- **URL**: `http://100.65.138.149:8080/admin` — reachable only from NetBird mesh peers (the port is bound
  to the overlay IP). Login is password-only (no username).
- **Password retrieval**: the admin password is a self-provisioned SSM Parameter Store `SecureString`,
  generated on the host during the first converge run and never committed or logged:

  ```bash
  aws ssm get-parameter \
    --name /netbird/toaster-town/pihole-password \
    --with-decryption \
    --query Parameter.Value --output text
  ```

- **Password rotation**: set a new value in the SSM parameter and recreate the container so the
  `FTLCONF_webserver_api_password` env takes effect, or change it in place:

  ```bash
  aws ssm put-parameter --name /netbird/toaster-town/pihole-password \
    --type SecureString --value '<new-password>' --overwrite
  docker exec netbird-pihole pihole setpassword '<new-password>'
  ```

- **Unblock a broken site**: add it to the allowlist in the web UI, or
  `docker exec netbird-pihole pihole allowlist add <domain>`; no redeploy needed.
- **Force a list refresh**: `docker exec netbird-pihole pihole -g`.
- **Re-converge** (recreate/repair the resolver, hijack, and cron): run the stack's DNS document:

```bash
DOC_NAME=$(aws cloudformation describe-stack-resources \
  --stack-name netbird-server \
  --query "StackResources[?LogicalResourceId=='NetBirdDnsConvergeDocument'].PhysicalResourceId" \
  --output text)
aws ssm send-command --instance-ids <INSTANCE_ID> --document-name "$DOC_NAME"
```

### Known limitations

- **On-link resolvers bypass the tunnel**: a peer whose system resolver is a directly-reachable device
  (home router `192.168.x.1`, VPC resolver `172.31.0.2`) sends DNS over the physical interface, so those
  queries are neither tunneled nor hijacked. Peers get filtering when their resolver is a tunneled
  destination (public resolver IPs, or the overlay resolver). Verify with
  `route get <resolver-ip>` — interface `utun*` means tunneled, physical NIC means bypassed.
- **Encrypted DNS bypasses**: DoH/DoT clients (port 443/853) are not intercepted; only plaintext port 53 is.
- Peers not using the exit node are intentionally unfiltered.

### Verifying the resolver

```bash
# Exit node ON (netbird networks select toaster-town-exit), tunneled resolver:
dig @1.1.1.1 doubleclick.net    # NXDOMAIN (hijacked to Pi-hole)
dig @1.1.1.1 google.com         # resolves
curl -s https://api.ipify.org   # 98.89.228.251 (egress via exit node)

# Exit node OFF (netbird networks deselect toaster-town-exit):
dig @1.1.1.1 doubleclick.net    # resolves (direct, unfiltered)
dig @1.1.1.1 google.com         # resolves

# Direct against the resolver from a mesh peer or the host:
dig -p 5353 @100.65.138.149 doubleclick.net   # NXDOMAIN

# The public interface must NOT answer DNS:
dig +time=3 +tries=1 @<PUBLIC_IP> example.com # times out
```

---

## 5. OS & Security Patching

Operating system updates (kernel, systemd, libraries) should be installed in-place via SSM rather than replacing the EC2 instance in CloudFormation.

```bash
# Update package repositories and upgrade packages
sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y
sudo apt-get autoremove -y

# Check if a kernel reboot is required
if [ -f /var/run/reboot-required ]; then
  sudo reboot
fi
```

Docker and NetBird services will restart automatically after boot (`restart: unless-stopped`).

---

## 6. Backup & Disaster Recovery

### Automated Backups
A daily cron job runs `/etc/cron.daily/netbird-sqlite-backup` to produce non-blocking SQLite database backups:
* Backup location: `/mnt/netbird-data/backups/`
* Retention: 7 days (older files automatically purged).

### Manual On-Demand Backup
```bash
DATE=$(date +%Y%m%d_%H%M%S)
sudo sqlite3 /mnt/netbird-data/data/store.db ".backup /mnt/netbird-data/backups/manual_store_$DATE.db"
sudo sqlite3 /mnt/netbird-data/data/idp.db ".backup /mnt/netbird-data/backups/manual_idp_$DATE.db"
```

### EBS Snapshots
To snapshot the persistent data volume before maintenance:
```bash
aws ec2 create-snapshot \
  --volume-id <DATA_VOLUME_ID> \
  --description "Pre-maintenance NetBird data volume snapshot"
```

### Disaster Recovery (Re-attaching Data Volume)
Because `NetBirdDataVolume` has `DeletionPolicy: Retain`, the EBS volume survives stack deletion or instance failure:
1. If launching a new instance, attach the existing volume ID as `/dev/xvdf`.
2. Mount the volume:
   ```bash
   mkdir -p /mnt/netbird-data
   mount /dev/disk/by-label/netbird-data /mnt/netbird-data
   ```
3. Start Docker Compose pointing to `/mnt/netbird-data`. All users, keys, and network routes are immediately restored.

---

## 7. CloudFormation Updates

When making changes to `netbird-aws-cfn.yaml`:

1. **Always use Change Sets**:
   ```bash
   aws cloudformation create-change-set \
     --stack-name netbird-server \
     --change-set-name cfn-update \
     --template-body file://netbird-aws-cfn.yaml \
     --capabilities CAPABILITY_IAM \
     --change-set-type UPDATE
   ```
2. **Review the Change Set**:
   ```bash
   aws cloudformation describe-change-set \
     --stack-name netbird-server \
     --change-set-name cfn-update
   ```
   **Verify that `NetBirdInstance` does NOT show `Replacement: True`.** If `ImageId` or `UserData` changed, CloudFormation will attempt instance replacement. Pin `AmiId` to preserve the running host.
3. **Execute**:
   ```bash
   aws cloudformation execute-change-set \
     --stack-name netbird-server \
     --change-set-name cfn-update
   ```
