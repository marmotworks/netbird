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
  * Exit node route (`toaster-town-exit`, `0.0.0.0/0`, `masquerade: true`, `skip_auto_apply: true`) and the ad/malware-blocking DNS nameserver group (Pi-hole on `100.65.138.149:5353`, see §4.3) are managed declaratively via Terraform (`infrastructure_files/terraform/`).
  * Pi-hole v6 + dnsproxy DoH sidecar run as a Docker Compose override on the host, seeded and maintained by the `NetBirdDnsConvergeDocument` SSM document.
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

Peers in the DNS distribution group get a pushed nameserver pointing at the host's Pi-hole resolver, so
exit-node (and plain mesh) traffic is filtered for ads, trackers, and malware:

```
peers --(NetBird DNS push)--> 100.65.138.149:5353 --> Pi-hole v6 (gravity: Hagezi Multi PRO + StevenBlack)
                                                        |
                                                        +--> dnsproxy :5053 --DoH--> security.cloudflare-dns.com (1.1.1.2/1.0.0.2 malware)
                                                        +--> 1.1.1.2 / 1.0.0.2 plain fallback
```

- **Port 5353, not 53**: the host NetBird client's embedded resolver owns overlay port 53; Pi-hole is
  published on the overlay IP at 5353 (DNS) and 8080 (web UI) only — never on the public interface.
- **Gravity lists**: HaGeZi Multi PRO (`adblock/pro.txt`) + StevenBlack unified, seeded idempotently by
  the DNS converge document; refreshed daily by `/etc/cron.daily/netbird-pihole-gravity` (plus the
  container's built-in weekly cron). Note: Pi-hole v6 gravity silently drops adlist URLs containing `@`
  (jsdelivr `@latest` links) — the template uses raw GitHub URLs for this reason.
- **Web UI**: `http://100.65.138.149:8080/admin` (mesh peers only). The admin password is a
  self-provisioned SSM `SecureString` at `/netbird/toaster-town/pihole-password`; retrieve it with
  `aws ssm get-parameter --name /netbird/toaster-town/pihole-password --with-decryption`.
- **Unblock a broken site**: add it to the allowlist in the web UI (or
  `docker exec netbird-pihole pihole allowlist add <domain>`), no redeploy needed.
- **Force a list refresh**: `docker exec netbird-pihole pihole -g`.
- **Re-converge** (recreate/repair the resolver): run the stack's DNS document:

```bash
DOC_NAME=$(aws cloudformation describe-stack-resources \
  --stack-name netbird-server \
  --query "StackResources[?LogicalResourceId=='NetBirdDnsConvergeDocument'].PhysicalResourceId" \
  --output text)
aws ssm send-command --instance-ids <INSTANCE_ID> --document-name "$DOC_NAME"
```

### Verifying the resolver

```bash
# From a mesh peer: blocked domain returns 0.0.0.0, allowed domain returns an IP
dig +short doubleclick.net        # 0.0.0.0
dig +short example.com            # resolves

# Direct against the resolver (mesh peer or host)
dig -p 5353 @100.65.138.149 doubleclick.net +short   # 0.0.0.0

# The public interface must NOT answer DNS
dig +time=3 +tries=1 @<PUBLIC_IP> example.com +short # times out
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
