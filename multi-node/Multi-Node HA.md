# UiPath Automation Suite 2.2510.2 → 2.2610.0 (Multi-Node HA) — Step-by-Step Execution Log

- **Server Nodes (Masters):**
  - `as-master1` (RHEL 9.4) — `192.168.6.245` *(Control Plane + etcd + Ceph + Temp Registry + Bundle Disk)*
  - `as-master2` (RHEL 9.4) — `192.168.6.246` *(Control Plane + etcd + Ceph)*
  - `as-master3` (RHEL 9.4) — `192.168.6.247` *(Control Plane + etcd + Ceph)*
- **Agent Nodes (Workers):**
  - `as-worker1` (RHEL 9.4) — `192.168.6.209`
  - `as-worker2` (RHEL 9.4) — `192.168.6.210`
- **Load Balancer & Internal DNS:** `as-lb01` (RHEL 9.4, HAProxy L 4 TCP passthrough + `dnsmasq` for `lab.local`) — `192.168.6.214`
- **SQL Partner:** `as-sql01` (SQL Server 2022+, Mixed Mode SQL Auth, `READ_COMMITTED_SNAPSHOT ON`) — `192.168.6.231`
- **Active Directory / Kerberos KDC:** `as-dc01` (Windows Server 2022 Standard, Forest `corp.lab.local`, Realm `CORP.LAB.LOCAL`) — `192.168.6.248`
- **Suite FQDN:** `as-ha.lab.local` (`*.as-ha.lab.local` → `192.168.6.214`)
- **Automation Suite Version:** Installed `2.2510.2` (RKE 2 `v1.35.0+rke2r1`, Istio `sidecar`) → Upgraded in-place to ** `2.2610.0` ** (RKE 2 `v1.37.2+rke2r1`, Istio `ambient`)
- **Enabled Services:** Platform + Orchestrator only
- **Authentication:** Local Identity + Active Directory Kerberos Windows SSO (`HTTP/as-ha.lab.local@CORP.LAB.LOCAL`, `enable_integrated_sql_auth: false`)

---

## 1. Network, DNS, Load Balancer & SQL Preparation (Phase 0 & Phase 1)

### Step 1.1: Static Networking & Internal DNS (`as-ha.lab.local`)

- **What was done:**
  - Assigned static IPs on `192.168.6.0/24` to all 7 VMs (`as-master1..3`, `as-worker1..2`, `as-lb01`, `as-sql01`).
  - Configured an internal lab DNS server (not `/etc/hosts`) with:
    - `A` record `as-ha.lab.local` → `192.168.6.214`
    - Wildcard `A` record `*.as-ha.lab.local` → `192.168.6.214` (covers `alm`, `monitoring`, `objectstore`, `registry`, `insights`, `apps`)
    - Individual `A` records for all 7 hostnames (`as-master1`, `as-master2`, `as-master3`, `as-worker1`, `as-worker2`, `as-lb01`, `as-sql01`).
  - Verified all 14 DNS records resolve from the Linux nodes.

- **Why:** Pods inside Kubernetes do not read host `/etc/hosts`. All cluster nodes must point strictly to internal DNS (never add `8.8.8.8` directly to `/etc/resolv.conf` on cluster nodes, or CoreDNS will return `NXDOMAIN` for `as-ha.lab.local`; enable upstream forwarding on the DNS server instead).

- **Proof:** The PowerShell capture resolves `as-ha.lab.local` to `192.168.6.214` and shows a successful TCP 1433 check against `127.0.0.1` on the captured machine.

<img src="screenshots/WhatsApp%20Image%202026-12-14%20at%203.17.44%20PM.jpeg" alt="WhatsApp Image 2026-12-14 at 3.17.44 PM" width="700">

### Step 1.2: Load Balancer Setup (`as-lb01` — `192.168.6.214`)

- **What was done:**
  - Installed `haproxy`, enabled SELinux boolean `setsebool -P haproxy_connect_any 1`, and disabled `firewalld`.
  - Configured `/etc/haproxy/haproxy.cfg` in **L 4 TCP passthrough mode** (no TLS termination on LB) with:
    - `443` → all 5 cluster nodes (`master1..3`, `worker1..2`)
    - `6443` (Kube API) → 3 server nodes (`master1..3`)
    - `9345` (RKE 2 supervisor) → 3 server nodes (`master1..3`)
    - `30070` (temporary registry, install-time only) → `as-master1` (`192.168.6.245`)
  - Validated with `haproxy -c -f /etc/haproxy/haproxy.cfg`, enabled and started `haproxy`, and verified TCP reachability (`nc -zv 192.168.6.214 6443` → Connected).

- **Why:** Multi-node RKE 2 HA requires a single L 4 TCP entry point for node joins (`6443` / `9345`), UI/API (`443`), and temporary registry pulls (`30070`) without terminating TLS at the LB.

### Step 1.3: External SQL Server Preparation (`as-sql01` — `192.168.6.231`)

- **What was done:**
  - Configured SQL Server with **Mixed Mode Authentication** (`IsIntegratedSecurityOnly = 0`), server collation `SQL_Latin1_General_CP1_CI_AS`, and static TCP port `1433` open from `192.168.6.0/24`.
  - Created SQL login `uipath_sql` with an alphanumeric-only password and assigned the `dbcreator` role:

```sql
CREATE LOGIN [uipath_sql] WITH PASSWORD = N'<SQL_PASSWORD>', CHECK_POLICY = ON;
ALTER SERVER ROLE [dbcreator] ADD MEMBER [uipath_sql];
GO
```

  - Verified TCP connectivity from `as-master1`: `nc -zv 192.168.6.231 1433` → Connected.

- **Why:** Automation Suite requires `SQL_Latin1_General_CP1_CI_AS` collation, Mixed Mode auth, ODBC Driver 17 compatibility, and `dbcreator` when `sql.create_db: true` is used. Alphanumeric passwords avoid URL-encoding/quoting failures across ADO.NET, JDBC, ODBC, and SQLAlchemy connection string templates.

---

## 2. Linux Node Preparation (Phase 2)

### Step 2.1: Run Automated Node Preparation Script (`/root/prep-node.sh`) on All Nodes

- **What was done:**
  - Because all RHEL 9.4 nodes had active internet access and `dnf` BaseOS/AppStream repos enabled, skipped the offline ISO local repo (§5) and **did not run `dnf update` ** (to keep the OS pinned on supported RHEL 9.4).
  - Deployed `/root/prep-node.sh` across all 6 Linux nodes and ran:
    - Masters: `sudo /root/prep-node.sh as-master1|2|3 server` → `sudo reboot`
    - Workers: `sudo /root/prep-node.sh as-worker1|2 agent` → `sudo reboot`
    - Load Balancer: `sudo /root/prep-node.sh as-lb01 lb` *(no reboot required)*
  - On all 5 cluster nodes, the script performed:
    1. **Lowercase hostname:** Corrected uppercase hostnames (e.g., `AS-master1` → `as-master1`).
    2. **Time sync:** Set timezone `Africa/Cairo`, installed and enabled `chronyd`.
    3. **SELinux:** Kept `Enforcing`.
    4. **Disable swap:** Ran `swapoff -a` and commented out swap entries in `/etc/fstab`.
    5. **Kernel modules & sysctl:** Loaded `br_netfilter`, persisted `/etc/modules-load.d/br_netfilter.conf`, and applied `/etc/sysctl.d/99-uipath.conf`:
       - `net.bridge.bridge-nf-call-iptables = 1`
       - `net.bridge.bridge-nf-call-ip6tables = 1`
       - `net.ipv4.ip_forward = 1`
       - `net.ipv4.conf.all.rp_filter = 0`
    6. **Firewall:** Disabled and stopped `firewalld`.
    7. **Auditd `backlog_wait_time` fix:** Replaced RHEL 9's default `--backlog_wait_time 60000` in `/etc/audit/rules.d/*.rules` with `--backlog_wait_time 0` and loaded via `augenrules --load`:

```bash
sed -i 's/^--*backlog_wait_time.*/--backlog_wait_time 0/' /etc/audit/rules.d/*.rules
grep -q 'backlog_wait_time 0' /etc/audit/rules.d/*.rules || echo "--backlog_wait_time 0" >> /etc/audit/rules.d/audit.rules
augenrules --load
```

    8. **Required RPMs & services:** Installed `podman` (`5.8.5` ≥ `4.0.2`), `conmon` (`2.2.1` ≥ `2.0.24`), `ipcalc`, `iscsi-initiator-utils`, `nfs-utils`, `rpcbind`, `util-linux`, `nmap-ncat`, `openssl`, `httpd-tools`, `gettext`, `zstd`, `bind-utils`, `wget`, `unzip`, `tmux`, `fio`, `sysstat`, and enabled `iscsid`.
    9. **cgroup v2 & limits:** Verified `cgroup2fs` and configured `/etc/security/limits.d/99-uipath.conf` (`nofile 1048576`).

- **Why:** RKE 2 and UiPath `uipathctl prereq` strictly enforce lowercase hostnames, swap off, `cgroup v2`, `firewalld` disabled, `br_netfilter` / `sysctl` keys, `iscsid` active, and `auditd` `backlog_wait_time = 0` (RHEL 9 ships with `60000` already present in `audit.rules`, so appending only if missing does not work).

### Step 2.2: Post-Reboot Verification Gate

- **What was done:** Executed `sudo /root/prep-node.sh check server|agent|lb` on each node after reboot.
- **Result:** All checks passed `[OK]` on all nodes — SELinux `Enforcing`, `chronyd` active, `firewalld` disabled, swap off, `cgroup2fs`, `backlog_wait_time 0`, all `sysctl` keys, `iscsid` active, `podman` / `conmon` versions, and all 14 DNS records.

---

## 3. Passwordless SSH & Temporary Installer Staging (Phase 3)

### Step 3.1: Configure Root SSH Keys from `as-master1`

- **What was done:** Generated an `ed25519` SSH key on `as-master1`, authorized self-SSH on `.245`, distributed it to `.246`, `.247`, `.209`, `.210`, and verified batch SSH:

```bash
ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
for h in 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  ssh-copy-id -o StrictHostKeyChecking=accept-new root@$h
done
for h in 192.168.6.245 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  ssh -o BatchMode=yes root@$h hostname
done
```

- **Why:** Enables consistent, error-free distribution of installer files, `cluster_config.json`, disk formatting, and prereq checks from `as-master1`.

### Step 3.2: Temporary Installer Unpack (Before Disk Mounts)

- **What was done:** Copied the installer zip to `/root/` on all 5 nodes, unpacked it temporarily into `/root/installer`, and ran `chmod -R 755 /root/installer`.
- **Why:** The installer cannot be unpacked into `/opt/UiPathAutomationSuite` before disk formatting because `--cluster-disk-name` mounts a new volume over `/opt/UiPathAutomationSuite` (hiding anything previously inside). `chmod -R 755` is required before running `uipathctl rke2 disk` so internal helper script `configureUiPathDisks.sh` is executable.

---

## 4. Disk Mapping, `udev` Rule, Formatting & `fio` Gate (Phase 4)

### Step 4.1: Audited Actual Block Device Names (`lsblk`)

- **What was done:** Inspected `lsblk -d -o NAME,SIZE,ROTA` on all 5 nodes before formatting and mapped the real device layout:
  - **All 3 Masters (`.245`, `.246`, `.247`):** `sda` = `40G` (OS), ** `sdb` = `16G` (etcd)**, ** `sdc` = `256G` (cluster)**, `sdd` = `512G` (data), `sde` = `512G` (Ceph raw), plus `sdf` = `512G` (bundle, `as-master1` only).
  - **Both Workers (`.209`, `.210`):** `sda` = `40G` (OS), ** `sdb` = `256G` (cluster)**.

- **Why:** On the 3 masters, `sdb` (`16G`) and `sdc` (`256G`) were reversed compared to standard runbook examples. Mapping by size first prevented formatting the wrong disks.

### Step 4.2: Applied `udev` Non-Rotational Rule (`ROTA = 0`) on All 5 Nodes

- **What was done:** Created `/etc/udev/rules.d/60-uipath-nonrotational.rules` on all 5 nodes and verified `ROTA=0` on `sd[b-f]`:

```bash
cat > /etc/udev/rules.d/60-uipath-nonrotational.rules <<'EOF'
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[b-f]", ATTR{queue/rotational}="0"
EOF
udevadm control --reload-rules
udevadm trigger --subsystem-match=block --action=change
lsblk -d -o NAME,SIZE,ROTA | grep -E "NAME|sd[b-f]"
```

- **Why:** Virtual SCSI disks default to `ROTA=1`, which causes UiPath/Ceph prerequisite checks to fail unless reported as non-rotational (`0`).

### Step 4.3: Formatted & Mounted All Disks in Strict Order (`uipathctl rke2 disk`)

- **What was done:** Executed `uipathctl rke2 disk` with size guards across all 5 nodes in mandatory order:
  - **On all 3 Masters (`192.168.6.245`, `.246`, `.247`):**
    1. `./bin/uipathctl rke2 disk --cluster-disk-name /dev/sdc` *(256 G → `/var/lib/rancher` 190 G, `/var/lib/kubelet` 56 G, `/opt/UiPathAutomationSuite` 10 G)*
    2. `./bin/uipathctl rke2 disk --etcd-disk-name /dev/sdb` *(16 G → `/var/lib/rancher/rke2/server/db` — MUST run strictly after cluster disk)*
    3. `./bin/uipathctl rke2 disk --volume /dev/sdd --docker-registry --objectstore` *(512 G → `/datadisk/monitoring` 50 G, `/datadisk/insights` 15 G, `/datadisk/registry` 200 G, `/datadisk/objectstore` 10 G)*
    4. `./bin/uipathctl rke2 disk --ceph-raw-disk-name /dev/sde` *(512 G → Ceph OSD raw disk DevLink)*
  - **On `as-master1` (`192.168.6.245`) only:**
    5. `./bin/uipathctl rke2 disk --bundle-disk-name /dev/sdf` *(512 G → `/uipath`)*
  - **On both Workers (`192.168.6.209`, `.210`):**
    1. `./bin/uipathctl rke2 disk --cluster-disk-name /dev/sdb` *(256 G → `/var/lib/rancher`, `/var/lib/kubelet`, `/opt/UiPathAutomationSuite`)*
- Verified all XFS mounts via `mount -a` and `df -h` on all 5 nodes.

- **Why:** The etcd disk mounts inside `/var/lib/rancher` (part of the cluster disk). Configuring cluster disk first and etcd second prevents mount-order shadowing and data loss on reboot.

### Step 4.4: Concurrent `fio` `etcd` Disk Latency Gate (All 3 Masters)

- **What was done:** Ran the standard RKE 2/etcd `fdatasync` benchmark simultaneously across all 3 masters and deleted the temporary test files afterward:

```bash
for h in 192.168.6.245 192.168.6.246 192.168.6.247; do
  ssh root@$h "echo === FIO $h ===; fio --rw=write --ioengine=sync --fdatasync=1 --directory=/var/lib/rancher/rke2/server/db --size=22m --bs=2300 --name=etcdtest | grep -E 'sync percentiles|99\.00th' -A1; rm -f /var/lib/rancher/rke2/server/db/etcdtest*" &
done
wait
```

- **Result (Gate: `p99 < 10 ms` / `10,000 usec` — PASSED):**
  - `as-master1`: `p99 = 701 usec` (`0.70 ms`)
  - `as-master2`: `p99 = 996 usec` (`1.00 ms`)
  - `as-master3`: `p99 = 2089 usec` (`2.09 ms`)

---

## 5. Final Installer Deployment (`2.2510.2`) & Pre-Config Checks (Phase 5)

### Step 5.1: Unpack `installer-2.2510.2.zip` into Final `/opt` Path on All 5 Nodes

- **What was done:**
  - Aligned the installer version to match the available offline bundle (`as-2.2510.2.tar.gz`).
  - Removed the temporary `/root/installer` and earlier `2.2510.3` directory across all 5 nodes, unpacked `installer-2.2510.2.zip` into `/opt/UiPathAutomationSuite/2.2510.2/installer`, and applied `chmod -R 755`:

```bash
rm -rf /opt/UiPathAutomationSuite/2.2510.3 /root/installer /root/as-installer.zip
mkdir -p /opt/UiPathAutomationSuite/2.2510.2
unzip -q /root/installer-2.2510.2.zip -d /opt/UiPathAutomationSuite/2.2510.2/installer
chmod -R 755 /opt/UiPathAutomationSuite/2.2510.2/installer
/opt/UiPathAutomationSuite/2.2510.2/installer/bin/uipathctl version | head -2
```

- **Result:** All 5 nodes reported `Version: 2.2510.2` (`GitCommit: b8d093eca5b9cda0e27c22f969a83bc479cc0157`).

### Step 5.2: Schema & External Endpoint Verification

- **What was done:**
  - Verified `defaults.json` schema inside `/opt/UiPathAutomationSuite/2.2510.2/installer/defaults.json` (`cluster_fqdn`, `profile`, `fault_tolerance`, `sql.create_db`, `infra.docker_registry`, `infra.tmp_docker_registry`, `infra.offline`).
  - Verified TCP connectivity from `as-master1`:
    - `nc -zv -w3 192.168.6.214 6443` → **Connected** (HAProxy LB)
    - `nc -zv -w3 192.168.6.231 1433` → **Connected** (SQL Server)

---

## 6. Cluster Configuration, Temporary Registry & Node Prerequisites (Phase 6)

### Step 6.1: Generate & Distribute `/opt/UiPathAutomationSuite/cluster_config.json` to All 5 Nodes

- **What was done:**
  - Generated `/opt/UiPathAutomationSuite/cluster_config.json` (`chmod 600`) on `as-master1` with cryptographically random credentials (saved locally to `/root/uipath-generated-secrets.txt`) and URL-encoded SQL credentials across all 4 connection string templates (ADO.NET, JDBC, ODBC, SQLAlchemy):

```bash
read -rsp "Enter SQL password for uipath_sql: " SQL_PASS; echo
export SQL_PASS

python3 - <<'EOF'
import json, os, secrets, string, uuid, urllib.parse

sql_pass = os.environ["SQL_PASS"]
alpha = string.ascii_letters + string.digits
admin_pass = "UiP9!" + "".join(secrets.choice(alpha) for _ in range(19))
reg_user   = "regadmin"
reg_pass   = "Reg9"  + "".join(secrets.choice(alpha) for _ in range(20))
rke_token  = str(uuid.uuid4())
sql_enc    = urllib.parse.quote(sql_pass, safe="")

cfg = {
  "fqdn": "as-ha.lab.local",
  "cluster_fqdn": "as-ha.lab.local",
  "fixed_rke_address": "as-ha.lab.local",
  "profile": "ha",
  "install_type": "offline",
  "fault_tolerance": 1,
  "admin_username": "admin",
  "admin_password": admin_pass,
  "rke_token": rke_token,
  "registries": {
    "docker": { "url": "registry.uipath.com" },
    "helm":   { "url": "registry.uipath.com" }
  },
  "infra": {
    "docker_registry": {
      "node_port": "30071",
      "username": reg_user,
      "password": reg_pass
    },
    "tmp_docker_registry": {
      "node_port": "30070",
      "file_path": "/uipath/data"
    },
    "offline": { "dir": "/uipath" },
    "pod_log_path": ""
  },
  "external_object_storage": { "enabled": False },
  "sql": {
    "create_db": True,
    "server_url": "192.168.6.231",
    "port": "1433",
    "username": "uipath_sql",
    "password": sql_pass
  },
  "sql_connection_string_template": f"Server=192.168.6.231,1433;Database=DB_NAME_PLACEHOLDER;User Id=uipath_sql;Password={sql_pass};TrustServerCertificate=true;",
  "sql_connection_string_template_jdbc": f"jdbc:sqlserver://192.168.6.231:1433;databaseName=DB_NAME_PLACEHOLDER;user=uipath_sql;password={sql_pass};encrypt=true;trustServerCertificate=true;",
  "sql_connection_string_template_odbc": f"Driver={{ODBC Driver 17 for SQL Server}};Server=192.168.6.231,1433;Database=DB_NAME_PLACEHOLDER;Uid=uipath_sql;Pwd={sql_pass};TrustServerCertificate=yes;",
  "sql_connection_string_template_sqlalchemy_pyodbc": f"mssql+pyodbc://uipath_sql:{sql_enc}@192.168.6.231:1433/DB_NAME_PLACEHOLDER?driver=ODBC+Driver+17+for+SQL+Server&TrustServerCertificate=yes",
  "platform": { "enabled": True },
  "orchestrator": { "enabled": True },
  "automation_hub": { "enabled": False },
  "automation_ops": { "enabled": False },
  "action_center": { "enabled": False },
  "aicenter": { "enabled": False },
  "documentunderstanding": { "enabled": False },
  "apps": { "enabled": False },
  "test_manager": { "enabled": False },
  "insights": { "enabled": False },
  "integrationservices": { "enabled": False },
  "dataservice": { "enabled": False },
  "asrobots": { "enabled": False },
  "processmining": { "enabled": False },
  "network": { "ipv4": { "enabled": True }, "ipv6": { "enabled": False } },
  "telemetry_optout": True,
  "fips_enabled_nodes": False,
  "istioMinProtocolVersion": "TLSV1_2"
}

with open("/opt/UiPathAutomationSuite/cluster_config.json", "w") as f:
    json.dump(cfg, f, indent=2)
os.chmod("/opt/UiPathAutomationSuite/cluster_config.json", 0o600)
EOF
unset SQL_PASS

for h in 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  scp /opt/UiPathAutomationSuite/cluster_config.json root@$h:/opt/UiPathAutomationSuite/cluster_config.json
done
for h in 192.168.6.245 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  ssh root@$h 'md5sum /opt/UiPathAutomationSuite/cluster_config.json'
done
```

- **Result:** Identical `md5sum` confirmed across all 5 cluster nodes.

### Step 6.2: Stage `as-fs-2.2510.2.tar.gz`, Verify SHA 256 & Hydrate Temporary Registry (`:30070`)

- **What was done:**
  - staged the correct filesystem-layout bundle ** `/uipath/as-fs-2.2510.2.tar.gz` ** (`64,839,731,200` bytes / ~60.4 GiB), and verified its official SHA 256 checksum without modifying `/etc/resolv.conf` (resolved `download.uipath.com` via `dig +short @8.8.8.8` + `curl --resolve`):

```bash
DL_IP=$(dig +short @8.8.8.8 download.uipath.com | grep -E '^[0-9.]+$' | head -1)
HASH=$(curl -s --resolve "download.uipath.com:443:$DL_IP" \
  https://download.uipath.com/automation-suite/2.2510.2/as-fs-2.2510.2-sha256sum.txt | tr -d '[:space:]')
echo "$HASH  /uipath/as-fs-2.2510.2.tar.gz" | sha256sum -c -
```

  - Installed and hydrated the Podman temporary registry (`registry-tmp` on port `30070`) inside `tmux` on `as-master1`:

```bash
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl registry install-temp-registry \
  -i /opt/UiPathAutomationSuite/cluster_config.json
./bin/uipathctl registry hydrate-temp-registry \
  --offline-bundle /uipath/as-fs-2.2510.2.tar.gz \
  -i /opt/UiPathAutomationSuite/cluster_config.json
```

  - Queried `/v2/_catalog?n=100` with `Link` header pagination and tested `http://as-ha.lab.local:30070/v2/uipath/rke2/tags/list` from all 5 nodes via HAProxy.

- **Why:** `hydrate-temp-registry` extracts the bundle directly into `/uipath/data/registry` and therefore strictly requires the `as-fs-<version>.tar.gz` package (containing pre-built `repositories/` and `blobs/` directories, including `uipath/rke2:<tag>` for offline RKE 2 bootstrap).
- **Result:** **385 repositories** (including `uipath/rke2`, `rancher/hardened-*`, `cilium`, and Helm charts) served identically on `192.168.6.245:30070` and via HAProxy LB `as-ha.lab.local:30070` (`HTTP 200` from all 5 nodes).

### Step 6.3: Execute RKE 2 Node Prerequisite Checks on All 5 Nodes

- **What was done:** Ran `uipathctl rke2 prereq run` with explicit absolute path `/opt/UiPathAutomationSuite/cluster_config.json` across all 3 server nodes and 2 agent nodes:

```bash
for h in 192.168.6.245 192.168.6.246 192.168.6.247; do
  ssh root@$h 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 prereq run /opt/UiPathAutomationSuite/cluster_config.json --node-type server --machines "192.168.6.245,192.168.6.246,192.168.6.247,192.168.6.209,192.168.6.210" --versions versions/helm-charts.json' 2>&1 | tee /root/prereq-$h.log
done
for h in 192.168.6.209 192.168.6.210; do
  ssh root@$h 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 prereq run /opt/UiPathAutomationSuite/cluster_config.json --node-type agent --machines "192.168.6.245,192.168.6.246,192.168.6.247,192.168.6.209,192.168.6.210" --versions versions/helm-charts.json' 2>&1 | tee /root/prereq-$h.log
done
```

- **Result:** **0 failures (`✘ = 0`)** across all 5 nodes; only the expected pre-install UDP `8472` warning (Cilium VXLAN port not bound before RKE 2 is installed).

---

## 7. Multi-Node RKE 2 HA Cluster Installation & Node Joins (Phase 7)

### Step 7.1: Bootstrap Primary Server Node (`as-master1` — `192.168.6.245`)

- **What was done:**
  - Installed RKE 2 (`v1.35.0+rke2r1`) and base infrastructure modules on `as-master1` inside `tmux`:

```bash
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl rke2 install \
  -i /opt/UiPathAutomationSuite/cluster_config.json \
  -o ./output.json \
  -k \
  --accept-license-agreement 2>&1 | tee /root/install-master1.log
```

  - Verified `Infra installed successfully` in `/root/install-master1.log` and `as-master1` `Ready` (`control-plane,etcd`, `v1.35.0+rke2r1`).
  - Re-synced `/opt/UiPathAutomationSuite/cluster_config.json` from `as-master1` to `.246`, `.247`, `.209`, and `.210` after `uipathctl` populated normalized default `external_object_storage` keys.

### Step 7.2: Sequentially Join Secondary Masters (`as-master2..3`) & Workers (`as-worker1..2`)

- **What was done:** Joined the remaining 4 nodes **strictly one at a time** inside `tmux`, waiting for each node to reach `Ready` in `kubectl get nodes -o wide` before starting the next:

```bash
# 1. Join as-master2 (192.168.6.246)
ssh root@192.168.6.246 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 install -i /opt/UiPathAutomationSuite/cluster_config.json -o ./output.json -k -j server --accept-license-agreement' 2>&1 | tee /root/join-master2.log

# 2. Join as-master3 (192.168.6.247)
ssh root@192.168.6.247 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 install -i /opt/UiPathAutomationSuite/cluster_config.json -o ./output.json -k -j server --accept-license-agreement' 2>&1 | tee /root/join-master3.log

# 3. Join as-worker1 (192.168.6.209)
ssh root@192.168.6.209 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 install -i /opt/UiPathAutomationSuite/cluster_config.json -o ./output.json -k -j agent --accept-license-agreement' 2>&1 | tee /root/join-worker1.log

# 4. Join as-worker2 (192.168.6.210)
ssh root@192.168.6.210 'cd /opt/UiPathAutomationSuite/2.2510.2/installer && ./bin/uipathctl rke2 install -i /opt/UiPathAutomationSuite/cluster_config.json -o ./output.json -k -j agent --accept-license-agreement' 2>&1 | tee /root/join-worker2.log
```

- **Why:** Joining etcd/control-plane members concurrently can corrupt etcd quorum formation; sequential joins guarantee clean etcd membership, Rook-Ceph OSD bring-up across all 3 masters, and Cilium mesh convergence.
- **Result:** All **5/5 nodes `Ready` ** on `v1.35.0+rke2r1`, zero `Pending` / `Error` system pods, and `docker-registry-0..2` running across all 3 masters awaiting seeding (`Registry is not seeded`).

---

## 8. In-Cluster Registry Seeding & Temp Registry Decommission (Phase 8)

### Step 8.1: Seed All 3 In-Cluster Registry Pods (`--serial`)

- **What was done:**
  - Hydrated the HA in-cluster registry (`docker-registry-0`, `docker-registry-1`, `docker-registry-2`) sequentially from the temporary registry inside `tmux`:

```bash
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl rke2 registry hydrate-registry \
  /opt/UiPathAutomationSuite/cluster_config.json --serial 2>&1 | tee /root/hydrate-incluster.log
```

  - Verified all 3 `docker-registry-0..2` pods flipped to `1/1 Running` (`registry-mark-up` jobs `Completed`), `/datadisk/registry` showed `~62 GB` replicated on each of the 3 masters, and authenticated pagination against NodePort `https://127.0.0.1:30071/v2/_catalog?n=100` returned ** `total repos: 385` **.

- **Why:** `--serial` seeds one registry replica at a time so nodes with 16 GB RAM do not suffer OOM kills under simultaneous image pushes.

### Step 8.2: Uninstall Temporary Registry & Disable Port `30070` on HAProxy

- **What was done:**
  - Uninstalled `registry-tmp` on `as-master1` and confirmed `podman ps` was empty:

```bash
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl registry uninstall-temp-registry \
  -i /opt/UiPathAutomationSuite/cluster_config.json
podman ps
```

  - On `as-lb01` (`192.168.6.214`), backed up `/etc/haproxy/haproxy.cfg` to `/etc/haproxy/haproxy.cfg.with-tmpreg` (for future offline upgrades), cleanly removed `fe_tmpreg` / `be_tmpreg` (`:30070`), validated config, and reloaded HAProxy:

```bash
sudo cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.with-tmpreg
sudo python3 -c "p='/etc/haproxy/haproxy.cfg'; s=open(p).read(); i=s.find('frontend fe_tmpreg'); open(p,'w').write(s[:i] if i!=-1 else s)"
sudo haproxy -c -f /etc/haproxy/haproxy.cfg && sudo systemctl reload haproxy
```

- **Why:** Closing plain-HTTP port `30070` after seeding removes an unauthenticated endpoint and stops HAProxy from logging `DOWN` health checks against a removed container.

---

## 9. Service Prerequisites, SQL Isolation & Application Deployment (Phase 9)

### Step 9.1: Create SQL Databases & Ceph Buckets (`prereq create`) + Enable Snapshot Isolation

- **What was done:**
  - Created all required SQL databases and Rook-Ceph S 3 object storage buckets from `as-master1`:

```bash
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl prereq create \
  /opt/UiPathAutomationSuite/cluster_config.json \
  --versions versions/helm-charts.json 2>&1 | tee /root/prereq-create.log
```

  - On `as-sql01` (`192.168.6.231`), verified database creation in SSMS and enabled both `READ_COMMITTED_SNAPSHOT` and `ALLOW_SNAPSHOT_ISOLATION`:

```sql
ALTER DATABASE AutomationSuite_Platform     SET READ_COMMITTED_SNAPSHOT ON;
ALTER DATABASE AutomationSuite_Orchestrator SET READ_COMMITTED_SNAPSHOT ON;
ALTER DATABASE AutomationSuite_Platform     SET ALLOW_SNAPSHOT_ISOLATION ON;
ALTER DATABASE AutomationSuite_Orchestrator SET ALLOW_SNAPSHOT_ISOLATION ON;
GO
SELECT name, is_read_committed_snapshot_on, snapshot_isolation_state
FROM sys.databases WHERE name LIKE 'AutomationSuite%';
```

  - Executed service-level prerequisite checks (`./bin/uipathctl prereq run /opt/UiPathAutomationSuite/cluster_config.json --versions versions/helm-charts.json`).
- **Result:** All `5/5` node checks, `REGISTRY_CONNECTIVITY`, `REGISTRY_PULL` (via `:30071`), DNS checks, and all 12 SQL ADO connection checks passed `✔`. *(The single pre-Istio `EOF` check on `https://registry.as-ha.lab.local:443` was expected because Istio ingress `:443` is deployed by `manifest apply`.)*

### Step 9.2: Deploy Platform & Orchestrator (`manifest apply`) with HDD Probe Tuning

- **What was done:**
  - Validated manifests with `--dry-run`, then executed `uipathctl manifest apply` inside `tmux` with extended timeouts for mechanical HDD storage:

```bash
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=$PATH:/var/lib/rancher/rke2/bin
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl manifest apply \
  /opt/UiPathAutomationSuite/cluster_config.json \
  --versions ./versions/helm-charts.json \
  --component-timeout 1h \
  --timeout 4h 2>&1 | tee -a /root/manifest-apply.log
```

  - **Resolved two HDD-induced probe timeouts during rollout:**
    1. ** `argocd-repo-server` `1s` liveness/readiness timeout:** Under concurrent Helm chart rendering on HDD, `/healthz?full=true` took `~2s`, exceeding the default `timeoutSeconds: 1` and causing `CrashLoopBackOff` (and Helm sync reverted one-time patches). Ran a background guard loop during `manifest apply` that automatically patched `argocd-repo-server` `livenessProbe` and `readinessProbe` to `timeoutSeconds: 15`, `failureThreshold: 10`.
    2. ** `orchestrator` `2m` `startupProbe` timeout (`HTTP 500` via Istio while compiling OData routes):** Cold startup of `Orchestrator.dll` took `~3 minutes` on HDD before binding `:8080`, exceeding the default `24 × 5s` (`120s`) `startupProbe`, while ArgoCD `selfHeal: true` reverted direct Deployment edits. Configured `RespectIgnoreDifferences=true` + `ignoreDifferences` on `application/orchestrator` and extended `deploy/orchestrator` `startupProbe` to **10 minutes** (`failureThreshold: 120`, `timeoutSeconds: 30`):

```bash
python3 - <<'EOF'
import json, subprocess
run = lambda c: subprocess.check_output(c, shell=True, text=True)
dep = json.loads(run("kubectl -n uipath get deploy orchestrator -o json"))
idx, c = [(i, x) for i, x in enumerate(dep["spec"]["template"]["spec"]["containers"]) if x["name"] == "orchestrator"][0]

app = json.loads(run("kubectl -n argocd get application orchestrator -o json"))
opts = list(app.get("spec", {}).get("syncPolicy", {}).get("syncOptions", []))
if "RespectIgnoreDifferences=true" not in opts:
    opts.append("RespectIgnoreDifferences=true")

ptrs = [f"/spec/template/spec/containers/{idx}/startupProbe", f"/spec/template/spec/containers/{idx}/livenessProbe"]
sp = dict(c["startupProbe"], failureThreshold=120, timeoutSeconds=30)
lp = dict(c["livenessProbe"], failureThreshold=10, timeoutSeconds=15)
ops = [
    {"op": "replace", "path": ptrs[0], "value": sp},
    {"op": "replace", "path": ptrs[1], "value": lp},
]
ignore = [x for x in app.get("spec", {}).get("ignoreDifferences", []) if x.get("name") != "orchestrator"]
ignore.append({"group": "apps", "kind": "Deployment", "name": "orchestrator", "jsonPointers": ptrs})

subprocess.run(["kubectl", "-n", "argocd", "patch", "application", "orchestrator", "--type=merge", "-p",
                json.dumps({"spec": {"ignoreDifferences": ignore, "syncPolicy": {"syncOptions": opts}}})], check=True)
subprocess.run(["kubectl", "-n", "uipath", "patch", "deploy", "orchestrator", "--type=json", "-p",
                json.dumps(ops)], check=True)
EOF
```

- **Result:** Both `orchestrator` and `webhook-service` replicas reached `2/2 Running` (`0` restarts), the `orchestrator-libraries-2.2510.2` PostSync NuGet activity upload job completed into Ceph S 3, all **22/22 ArgoCD applications** reached `Synced` + `Healthy`, and `uipathctl manifest apply` completed cleanly.

- **Screenshot proof:** ArgoCD shows 22 applications as both `Healthy` and `Synced` during this deployment.

<img src="screenshots/WhatsApp%20Image%202026-12-14%20at%203.18.38%20PM.jpeg" alt="WhatsApp Image 2026-12-14 at 3.18.38 PM" width="800">

---

## 10. Post-Install Health Verification, Credentials & Baseline Snapshot (Phase 10)

### Step 10.1: Run `uipathctl health check` & Probe All HTTPS Endpoints

- **What was done:** Executed full cluster health diagnostics and probed all external FQDNs through HAProxy (`192.168.6.214:443`) + Istio Gateway:

```bash
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH=$PATH:/var/lib/rancher/rke2/bin
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl health check

for h in as-ha.lab.local alm.as-ha.lab.local monitoring.as-ha.lab.local \
         registry.as-ha.lab.local objectstore.as-ha.lab.local apps.as-ha.lab.local; do
  printf "%-35s %s\n" "$h" "$(curl -sk -o /dev/null -w '%{http_code}' https://$h/)"
done
```

- **Result:**
  - ** `uipathctl health check`:** **20/20 checks `✓ successful` ** (`ARGOCD`, `CERT-MANAGER`, `CILIUM`, `ETCD`, `GATEKEEPER`, `GRAFANA`, `ISTIO`, `LOGGING`, `MAINTENANCE`, `NODE`, `NOTIFICATIONSERVICE`, `ORCHESTRATOR`, `PLATFORM`, `POD`, `RELOADER`, `REPLICAS`, `ROBOTUBE`, `ROOK-CEPH`, `SFCORE`, `WEBHOOK` — 0 warnings, 0 failures).
  - **HTTPS Routing:** `as-ha.lab.local` (`200`), `alm.as-ha.lab.local` (`200`), `monitoring.as-ha.lab.local` (`302`), `registry.as-ha.lab.local` (`200`), `objectstore.as-ha.lab.local` (`200`).

- **Screenshot proof:** The terminal capture shows the health checks passing and endpoint responses (`200`, `302`, and `404` for `apps.as-ha.lab.local`). The `apps` response is not included in the successful endpoint list above; the screenshot records it as `404`.

<img src="screenshots/WhatsApp%20Image%202026-12-14%20at%203.18.56%20PM.jpeg" alt="WhatsApp Image 2026-12-14 at 3.18.56 PM" width="700">

### Step 10.2: Retrieve Portal Credentials & Verify Web UI Logins

- **What was done:** Retrieved all four credential sets from Kubernetes secrets and verified browser login:
  1. **Automation Suite & Orchestrator (`https://as-ha.lab.local`):** Users `orgadmin` (DefaultOrganization) and `admin` (System/Host Admin) via `platform-service-secrets` (`identity.hostAdminPassword` in `uipath` namespace).
  2. **ArgoCD (`https://alm.as-ha.lab.local`):** User `admin` via `argocd-initial-admin-secret` (`argocd` namespace).
  3. **Dex SSO Gate (`https://as-ha.lab.local/uipath-management` & outer gate of `https://monitoring.as-ha.lab.local/grafana`):** `username` + `password` from `dex-static-credential` (`uipath` namespace).
  4. **Grafana Internal Login (`/grafana/login` after passing Dex):** `admin-user` + `admin-password` from the Grafana secret in the `monitoring` namespace:

```bash
# 1. UiPath Host/Org Admin
kubectl -n uipath get secret platform-service-secrets -o "jsonpath={.data['identity\.hostAdminPassword']}" | base64 -d; echo

# 2. ArgoCD
kubectl -n argocd get secret argocd-initial-admin-secret -o "jsonpath={.data.password}" | base64 -d; echo

# 3. Dex SSO (outer gate for /uipath-management & Grafana)
kubectl -n uipath get secret dex-static-credential -o json | python3 -c '
import sys, json, base64
for k, v in json.load(sys.stdin)["data"].items():
    print(f"{k}: {base64.b64decode(v).decode()}")'

# 4. Grafana internal login (second prompt after Dex)
GF_SEC=$(kubectl -n monitoring get secrets -o name | grep -i grafana | head -1)
kubectl -n monitoring get "$GF_SEC" -o json | python3 -c '
import sys, json, base64
for k, v in json.load(sys.stdin)["data"].items():
    if "user" in k.lower() or "pass" in k.lower():
        print(f"{k}: {base64.b64decode(v).decode()}")'
```

- **Screenshot proof:** The Host portal screen confirms Automation Suite version `2.2510.2`. The Grafana dashboard capture shows Kubernetes API server availability metrics for the displayed window: 99.924% overall, 99.949% read, and 99.864% write.

<img src="screenshots/WhatsApp%20Image%202026-12-14%20at%203.18.45%20PM.jpeg" alt="WhatsApp Image 2026-12-14 at 3.18.45 PM" width="700">

<img src="screenshots/WhatsApp%20Image%202026-12-14%20at%203.18.22%20PM.jpeg" alt="WhatsApp Image 2026-12-14 at 3.18.22 PM" width="700">

---

## 11. Active Directory Domain Controller, Split-DNS & Firewall Setup for Kerberos SSO (Phase 11)

### Step 11.1: Pre-Flight Cluster Audit & Recoverable State Backups (Gate B)

- **What was done:**
  - Verified baseline cluster state on `as-master1`: all `5/5` nodes `Ready`, `/etc/resolv.conf` pointing strictly to `192.168.6.214` (`dnsmasq` on `as-lb01`), recorded the lab default gateway (`ip -4 route show default`), confirmed `versions/helm-charts.json`, and confirmed `kerberos_auth_config` was not yet present in `/opt/UiPathAutomationSuite/cluster_config.json`.
  - Confirmed `192.168.6.248` was unused on `192.168.6.0/24` before provisioning `as-dc01`.
  - Backed up `/opt/UiPathAutomationSuite/cluster_config.json` and saved a pre-Kerberos RKE 2 `etcd` snapshot on `as-master1`:

```bash
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH="$PATH:/usr/local/bin:/var/lib/rancher/rke2/bin"

cp -a /opt/UiPathAutomationSuite/cluster_config.json \
  /root/cluster_config.json.bak-$(date +%Y%m%d-%H%M)

rke2 etcd-snapshot save --name pre-kerberos-$(date +%F)
rke2 etcd-snapshot list | head -10
```

- **Why:** Enabling `kerberos_auth_config` on a live cluster modifies Identity and triggers rolling pod updates across Platform and Orchestrator. Taking a config backup and `etcd` snapshot beforehand (while retaining local `admin` break-glass login) guarantees fast rollback.

### Step 11.2: Build & Promote Domain Controller (`as-dc01` — `192.168.6.248`, Forest `corp.lab.local`)

- **What was done:**
  - Provisioned a new Windows Server 2022 Standard (Desktop Experience) VM (`2 vCPU`, `4 GB RAM`, `60 GB` disk, single NIC on `192.168.6.0/24`).
  - Assigned static IP `192.168.6.248/24`, pointed the NIC's DNS server strictly to `127.0.0.1`, set timezone `Egypt Standard Time`, renamed the host to `AS-DC01`, and verified UTC clock alignment (`< 1 minute` delta between `(Get-Date).ToUniversalTime()` on `as-dc01` and `date -u` on `as-master1`):

```powershell
New-NetIPAddress -InterfaceAlias "Ethernet0" `
  -IPAddress 192.168.6.248 -PrefixLength 24 -DefaultGateway <LAB_GATEWAY>
Set-DnsClientServerAddress -InterfaceAlias "Ethernet0" -ServerAddresses 127.0.0.1
Set-TimeZone -Id "Egypt Standard Time"
Rename-Computer -NewName "AS-DC01" -Restart
```

  - Installed the Active Directory Domain Services role and management tools, then promoted `as-dc01` as a new forest root for ** `corp.lab.local` ** (NetBIOS ** `CORP` **, Kerberos realm ** `CORP.LAB.LOCAL` **):

```powershell
Install-WindowsFeature -Name AD-Domain-Services -IncludeManagementTools

Install-ADDSForest `
  -DomainName "corp.lab.local" `
  -DomainNetbiosName "CORP" `
  -InstallDns:$true `
  -CreateDnsDelegation:$false `
  -SafeModeAdministratorPassword (Read-Host -AsSecureString "DSRM password") `
  -Force
```

  - Verified AD health after reboot:

```powershell
Get-ADDomain | Format-List DNSRoot, NetBIOSName, DistinguishedName
Get-Service ADWS, DNS, NTDS, Netlogon | Format-Table -AutoSize
Resolve-DnsName -Name _kerberos._tcp.corp.lab.local -Type SRV
Resolve-DnsName -Name _ldap._tcp.corp.lab.local     -Type SRV
dcdiag /q
```

- **Why:**
  - Using ** `corp.lab.local` ** instead of `lab.local` avoids colliding with `dnsmasq` on `as-lb01` (`192.168.6.214`), which already owns `lab.local` and the `*.as-ha.lab.local` wildcard records.
  - Pointing `as-dc01` DNS to `127.0.0.1` ensures AD registers all `_kerberos._tcp` (`:88`) and `_ldap._tcp` (`:389`) SRV records into its own authoritative zone.
  - Kerberos rejects tickets whenever KDC and cluster clocks drift by more than 5 minutes.

### Step 11.3: Configure Bidirectional Split-Horizon DNS (`as-dc01` ↔ `as-lb01`) & Windows Firewall

- **What was done:**
  1. **DC → `dnsmasq` conditional forwarder (on `as-dc01`):** Forwarded `lab.local` queries from domain-joined clients to `as-lb01` (`192.168.6.214`):

```powershell
Add-DnsServerConditionalForwarderZone -Name "lab.local" -MasterServers 192.168.6.214
Resolve-DnsName as-ha.lab.local
Resolve-DnsName as-master1.lab.local
```

  2. ** `dnsmasq` → DC zone forwarder (on `as-lb01` — `192.168.6.214`):** Added a single zone-forwarding rule for `corp.lab.local` to the existing `dnsmasq` configuration, tested syntax before restarting, and restarted `dnsmasq`:

```bash
# Added to dnsmasq config on as-lb01 (192.168.6.214):
# server=/corp.lab.local/192.168.6.248
dnsmasq --test && systemctl restart dnsmasq
systemctl status dnsmasq --no-pager | head -5
```

  3. **Inbound Windows Firewall rules on `as-dc01`:** Allowed DNS (`53`), Kerberos (`88`), NTP (`123`), LDAP/LDAPS (`389`, `636`), and Global Catalog (`3268`, `3269`) from the cluster subnet `192.168.6.0/24` across all Windows Firewall profiles (`-Profile Any`):

```powershell
New-NetFirewallRule -DisplayName "AD from AS cluster - TCP" -Direction Inbound -Action Allow `
  -Protocol TCP -LocalPort 53,88,389,636,3268,3269 -RemoteAddress 192.168.6.0/24 -Profile Any

New-NetFirewallRule -DisplayName "AD from AS cluster - UDP" -Direction Inbound -Action Allow `
  -Protocol UDP -LocalPort 53,88,123,389 -RemoteAddress 192.168.6.0/24 -Profile Any
```

  4. **Verified end-to-end DNS SRV & TCP reachability from `as-master1`:**

```bash
getent hosts as-dc01.corp.lab.local
dig SRV _kerberos._tcp.corp.lab.local +short
dig SRV _ldap._tcp.corp.lab.local +short
for p in 53 88 389; do
  timeout 2 bash -c "echo > /dev/tcp/192.168.6.248/$p" 2>/dev/null && echo "$p open" || echo "$p CLOSED"
done
```

- **Why:**
  - Conditional forwarding on both sides prevents DNS forwarding loops while keeping `dnsmasq` as the sole resolver in `/etc/resolv.conf` across all 5 RHEL nodes.
  - Because the 5 RHEL nodes are not domain-joined, their traffic hits `as-dc01` under the Windows `Public` firewall profile, which silently drops Kerberos (`88`) and LDAP (`389`) unless `-Profile Any` rules are added.
- **Result:** `as-dc01.corp.lab.local` resolved to `192.168.6.248`, SRV queries returned `0 100 88 as-dc01.corp.lab.local.` and `0 100 389 as-dc01.corp.lab.local.`, and TCP ports `53`, `88`, and `389` reported `open`.

---

## 12. Kerberos Service Account, AES 256 Keytab Salt Fix & Cluster Rollout (Phase 12)

### Step 12.1: Create `svc-uipath-krb` with AES 256-Only & Register SPN `HTTP/as-ha.lab.local` (`as-dc01`)

- **What was done:**
  - Created unprivileged AD service account `svc-uipath-krb` on `as-dc01`, enforced **AES 256-only** encryption (`msDS-SupportedEncryptionTypes = 16`) *before* SPN/keytab generation, registered `HTTP/as-ha.lab.local@CORP.LAB.LOCAL` via `ktpass`, and verified ticket issuance on `as-dc01`:

```powershell
$pwd = Read-Host -AsSecureString "Password for svc-uipath-krb"
New-ADUser -Name "svc-uipath-krb" `
  -SamAccountName "svc-uipath-krb" `
  -UserPrincipalName "svc-uipath-krb@corp.lab.local" `
  -AccountPassword $pwd -Enabled $true `
  -PasswordNeverExpires $true -CannotChangePassword $true `
  -Description "Automation Suite Kerberos keytab account for HTTP/as-ha.lab.local"

Set-ADUser -Identity "svc-uipath-krb" -KerberosEncryptionType AES256

New-Item -ItemType Directory -Path C:\krb -Force | Out-Null
$pwdPlain = Read-Host "Same password again"
ktpass -princ HTTP/as-ha.lab.local@CORP.LAB.LOCAL `
  -mapuser CORP\svc-uipath-krb `
  -pType KRB5_NT_PRINCIPAL `
  -crypto AES256-SHA1 `
  -pass $pwdPlain `
  -out C:\krb\as-ha.keytab `
  -setpass

setspn -L CORP\svc-uipath-krb
Get-ADUser svc-uipath-krb -Properties userPrincipalName, msDS-KeyVersionNumber, msDS-SupportedEncryptionTypes |
  Format-List userPrincipalName, msDS-KeyVersionNumber, msDS-SupportedEncryptionTypes
klist purge
klist get HTTP/as-ha.lab.local
```

  - Base 64-encoded `C:\krb\as-ha.keytab`, transferred it over SSH to `/root/as-ha.keytab` (`chmod 600`) on `as-master1`, and verified the binary keytab magic header `0502` (`od -An -tx1 -N2 /root/as-ha.keytab`), `kvno = 2`, and `enctype = 18` (`aes256-cts-hmac-sha1-96`).

### Step 12.2: Diagnose `kinit: Preauthentication failed` (`ktpass.exe` AES 256 Salt Bug) & Fix Keytab via `ktutil -f`

- **What was done:**
  - Added the `kerberos_auth_config` block (`enabled: true`, `enable_integrated_sql_auth: false` so `as-sql01` remained untouched on SQL Mixed Mode auth) to `/opt/UiPathAutomationSuite/cluster_config.json`, synced to all 5 nodes, and ran `uipathctl prereq create` + `uipathctl prereq run` from `/opt/UiPathAutomationSuite/2.2510.2/installer`.
  - **Issue encountered:** `uipathctl prereq run` failed across all 5 nodes with `kinit: Preauthentication failed while getting initial credentials`.
  - **Diagnosis:** Installed `krb5-workstation` (`1.21.1`) on `as-master1` (using a temporary `dig +short @8.8.8.8 cdn.redhat.com` entry in `/etc/hosts` and cleaning it afterward so `/etc/resolv.conf` was never altered) and ran a traced `kinit`:

```bash
KRB5_CONFIG=/tmp/krb5-test.conf KRB5_TRACE=/dev/stderr \
  kinit -k -t /root/as-ha.keytab 'HTTP/as-ha.lab.local@CORP.LAB.LOCAL' 2>&1
```

  - The KDC trace showed:
    `Selected etype info: etype aes256-cts, salt "CORP.LAB.LOCALsvc-uipath-krb", params ""`
    `Received error from KDC: -1765328360/Preauthentication failed`
  - **Root cause:** Windows `ktpass.exe ... -setpass` reset the password in Active Directory (`kvno = 2`) *before* rewriting `userPrincipalName` to `HTTP/as-ha.lab.local@CORP.LAB.LOCAL`. As a result, Active Directory derived and stored the AES 256 key using the original `sAMAccountName` salt (`CORP.LAB.LOCALsvc-uipath-krb`), while `ktpass.exe` wrote `as-ha.keytab` using the SPN salt (`CORP.LAB.LOCALHTTPas-ha.lab.local`).
  - **Resolution:** Regenerated `/root/as-ha.keytab` directly on `as-master1` using `ktutil` with `-f` (which queries `192.168.6.248:88` live for `PA-ETYPE-INFO2` and hashes the password with AD's exact salt `CORP.LAB.LOCALsvc-uipath-krb` at `kvno = 2`), verified `kinit`, updated `cluster_config.json`, and synced all 5 nodes:

```bash
rm -f /root/as-ha.keytab
KRB5_CONFIG=/tmp/krb5-test.conf ktutil
# Inside ktutil:
#   addent -password -p HTTP/as-ha.lab.local@CORP.LAB.LOCAL -k 2 -e aes256-cts-hmac-sha1-96 -f
#   wkt /root/as-ha.keytab
#   quit
chmod 600 /root/as-ha.keytab

# Verified TGT acquisition against as-dc01 (192.168.6.248):
KRB5_CONFIG=/tmp/krb5-test.conf kinit -k -t /root/as-ha.keytab 'HTTP/as-ha.lab.local@CORP.LAB.LOCAL'
KRB5_CONFIG=/tmp/krb5-test.conf klist
KRB5_CONFIG=/tmp/krb5-test.conf kdestroy && rm -f /tmp/krb5-test.conf

# Injected clean Base64 keytab into cluster_config.json and synced all 5 nodes:
python3 - <<'EOF'
import base64, json
p = '/opt/UiPathAutomationSuite/cluster_config.json'
b64 = base64.b64encode(open('/root/as-ha.keytab', 'rb').read()).decode()
cfg = json.load(open(p))
cfg['kerberos_auth_config'] = {
    "enabled": True,
    "ticket_lifetime_in_hour": 8,
    "ad_domain": "CORP.LAB.LOCAL",
    "default_ad_username": "HTTP/as-ha.lab.local",
    "default_user_keytab": b64,
    "enable_integrated_sql_auth": False
}
with open(p, 'w') as f:
    json.dump(cfg, f, indent=2)
EOF

for h in 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  scp /opt/UiPathAutomationSuite/cluster_config.json root@$h:/opt/UiPathAutomationSuite/cluster_config.json
done
```

  - Re-ran `./bin/uipathctl prereq create` and `./bin/uipathctl prereq run` from `/opt/UiPathAutomationSuite/2.2510.2/installer`.
- **Result:** All Kerberos `kinit`, DNS, registry, and SQL checks passed across ** `✔ 5/5 nodes successful` ** (confirming `grep -in "integrated security" cluster_config.json` returned 0 matches).

### Step 12.3: Apply Kerberos Configuration (`uipathctl manifest apply`) & Verify TGT Jobs

- **What was done:**
  - Flushed Linux page caches on the 3 masters (`sync; echo 3 > /proc/sys/vm/drop_caches`), ran the background `argocd-repo-server` `15s` probe guard, and executed `uipathctl manifest apply` inside `tmux`:

```bash
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml PATH="$PATH:/usr/local/bin:/var/lib/rancher/rke2/bin"
cd /opt/UiPathAutomationSuite/2.2510.2/installer
./bin/uipathctl --force manifest apply /opt/UiPathAutomationSuite/cluster_config.json \
  --versions versions/helm-charts.json \
  --component-timeout 1h \
  --timeout 2h 2>&1 | tee /root/kerberos-apply.log
```

  - Because `uipathctl manifest apply` regenerated the `Application/orchestrator` spec in ArgoCD, re-applied `RespectIgnoreDifferences=true` + `startupProbe.failureThreshold = 120` on `orchestrator` during rollout so both new `orchestrator` replicas completed HDD warmup without startup probe restarts.
  - Verified Kerberos jobs, secrets, and pod health, then securely deleted `/root/as-ha.keytab*`:

```bash
kubectl -n argocd get applications | grep -v 'Synced.*Healthy'
kubectl -n uipath get jobs,cronjobs | grep -E 'NAME|kerberos'
kubectl -n uipath logs job/kerberos-jobs-trigger --all-containers --tail=40
kubectl -n uipath rollout status deployment identity-service-api
rm -f /root/as-ha.keytab*
```

- **Result:**
  - `uipathctl manifest apply` exited `0` in ~19 minutes (`integratedauth created`, `platform updated`, `orchestrator updated`).
  - `job.batch/kerberos-jobs-trigger` completed (`1/1` in `18s`), logging `Decrypted AS reply` and `secret/platform-shared-kerberos-tgt created`, while skipping SQL Kerberos for Orchestrator (`enable_integrated_sql_auth: false`).
  - `cronjob.batch/kerberos-tgt-update` (`15 */4 * * *`) active, `identity-service-api` rolled out cleanly, and all **23/23 ArgoCD applications** (including the new `integratedauth` app) reached `Synced` + `Healthy`.

---

## 13. Host Portal Active Directory Provider & End-to-End Windows SSO Verification (Phase 13)

### Step 13.1: Enable Active Directory Provider (`BARQ LAB AD`) in Host Portal

- **What was done:**
  - Signed into `https://as-ha.lab.local` (**Host** organization) as `admin` and navigated to **Security → Active Directory → Configure**:
    - Kept **Use Kerberos Auth** enabled.
    - Set **Display Name** to `BARQ LAB AD`.
    - Left **Force automatic login using this provider** **unticked** (retaining local `admin` login so the portal can never be locked out if the DC is offline).
    - Saved and toggled **Active Directory** **ON**.
  - Executed a rolling restart of `identity-service-api` on `as-master1` so the login page loaded the new provider:

```bash
kubectl -n uipath rollout restart deployment identity-service-api
kubectl -n uipath rollout status deployment identity-service-api
```

- **Screenshot proof:** The earlier capture shows the directory integration enabled while its sign-in toggle is off; the later capture shows the Active Directory sign-in toggle on. The login page then exposes `BARQ LAB AD` as a provider.

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.54.32%20PM%20%284%29.jpeg" alt="WhatsApp Image 2026-12-21 at 3.54.32 PM (4)" width="800">

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.56.33%20PM.jpeg" alt="WhatsApp Image 2026-12-21 at 3.56.33 PM" width="800">

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.54.32%20PM%20%283%29.jpeg" alt="WhatsApp Image 2026-12-21 at 3.54.32 PM (3)" width="800">

### Step 13.2: Onboard Directory User in `Default` Organization & Verify 1-Click Browser SSO

- **What was done:**
  - Signed into `https://as-ha.lab.local` (**Default** organization) as ** `admin` ** *(built-in Default organization administrator username in Automation Suite 2.2510.2)*.
  - Navigated to **Admin → Accounts & local groups → User accounts → Add user**, searched the `corp.lab.local` directory live over LDAP (`:389`), selected the AD user from the dropdown results, assigned an organization role, and saved.
  - On `as-dc01` (domain member of `CORP.LAB.LOCAL`), turned **IE Enhanced Security Configuration** to **Off** in Server Manager, opened **Microsoft Edge** to `https://as-ha.lab.local`, clicked ** `BARQ LAB AD` **, and verified passwordless Windows SSO login followed by `klist` ticket inspection (`HTTP/as-ha.lab.local @ CORP.LAB.LOCAL`).

- **Why:** Kerberos Windows SSO requires both a valid SPN service ticket from a `CORP.LAB.LOCAL`-joined client opening the exact `A`-record FQDN (`https://as-ha.lab.local`) and a pre-mapped UiPath user account with an organization role.

- **Screenshot proof:** The captures show `mazen` listed in the built-in Administrators group, the organization-selection page in the sign-in flow, and the resulting Default organization home page signed in as `mazen`.

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.54.32%20PM.jpeg" alt="WhatsApp Image 2026-12-21 at 3.54.32 PM" width="800">

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.54.32%20PM%20%282%29.jpeg" alt="WhatsApp Image 2026-12-21 at 3.54.32 PM (2)" width="800">

<img src="screenshots/WhatsApp%20Image%202026-12-21%20at%203.54.32%20PM%20%281%29.jpeg" alt="WhatsApp Image 2026-12-21 at 3.54.32 PM (1)" width="800">

---

## 14. Staging Offline Upgrade Bundle (`2.2610.0`) via Azure Blob & `azcopy` (Phase 14)

### Step 14.1: Stage `installer-2.2610.0.zip`, Diagnose CDN Transfer Drops & Install `azcopy`

- **What was done:**
  - Created `/uipath/2.2610.0-downloads/` on `as-master1` and staged `installer-2.2610.0.zip` (`325 MB`) and `as-fs-2.2610.0-sha256sum.txt` (`42d98f005d3b58c84e2197e787ad8e6d5332cb9f6f82b8dca5027f334b98753a`).
  - Confirmed per the `2.2610.0` offline runbook that **only `as-fs-2.2610.0.tar.gz` ** (`91,811,450,880` bytes / `85.5 GiB`) is required when hydrating via `hydrate-temp-registry` (skipping the non-filesystem `as-2.2610.0.tar.gz` tarball).
  - **Troubleshooting 1 — Upstream CDN single-stream `curl` drops & `curl -C -` failures (`curl: (18)` / `curl: (33)`):**
    - Direct `curl` downloads of the `85.5 GiB` bundle from the upstream CDN failed in three ways:
      1. `curl -C -` failed with `curl: (33) HTTP server doesn't seem to support byte ranges` because the backing blob origin defaults to legacy API `x-ms-version: 2009-09-19` when no `x-ms-version` header is sent, rejecting open-ended `Range: bytes=N-` headers.
      2. Explicit `Range` requests larger than `4 MiB` (e.g., `64 MiB` chunks) were ignored by legacy `2009-09-19` and returned full `HTTP 200` `85.5 GiB` streams.
      3. Plain single-stream `curl -fL -o` dropped after ~4.5 hours at `~55.0 GB` with `curl: (18) transfer closed with 32661180416 bytes remaining to read` due to CDN edge proxy timeouts on long-lived single TCP streams.
  - **Troubleshooting 2 — Initial Azure Blob endpoint `NXDOMAIN`:**
    - When staging the bundle via an external cloud VM + private Azure Blob Storage SAS URL (used because the lab firewall blocks all inbound SSH/ingress while permitting outbound HTTPS `:443`), the first storage account hostname failed with `curl: (6) Could not resolve host` and `DNS_PROBE_FINISHED_NXDOMAIN`. Verified via `dig @8.8.8.8` that the storage account no longer existed in public DNS and switched to a valid 7-day read-only SAS URL (`https://<storage-account>.blob.core.windows.net/<container>/as-fs-2.2610.0.tar.gz?<REDACTED_SAS>`).
  - Installed `/usr/local/bin/azcopy` (`10.34.4`) on `as-master1` (resolving redirect hostnames hop-by-hop via `@8.8.8.8` so `/etc/resolv.conf` remained untouched).

### Step 14.2: Execute Hardened Overnight `azcopy` Transfer (`/root/download-blob-overnight.sh`) & Verify `SHA256`

- **What was done:**
  - Stored the read-only SAS URL locally in `/root/blob-url.txt` (`chmod 600`, single-quoted heredoc to prevent `&` shell truncation; automatically shredded upon completion) and executed `/root/download-blob-overnight.sh` inside a persistent `tmux` session (`download2610`):

```bash
# Saved locally on as-master1 only (never committed to Git):
# cat > /root/blob-url.txt <<'EOF'
# <AZURE_BLOB_SAS_URL>
# EOF
# chmod 600 /root/blob-url.txt

cat > /root/download-blob-overnight.sh <<'EOF'
#!/usr/bin/env bash
set -uo pipefail

export AZCOPY_CONCURRENCY_VALUE=16
export AZCOPY_BUFFER_GB=1

LOG="/root/blob-2610.log"
DEST_DIR="/uipath/2.2610.0-downloads"
DEST="$DEST_DIR/as-fs-2.2610.0.tar.gz"
EXPECTED_SIZE=91811450880
EXPECTED_SHA="42d98f005d3b58c84e2197e787ad8e6d5332cb9f6f82b8dca5027f334b98753a"

BLOB_URL=$(tr -d '\r\n \t' < /root/blob-url.txt)
mkdir -p "$DEST_DIR"
: > "$LOG"

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

# 1. Parse hostname, SAS query, and SAS expiry (se=)
read -r HOST SAS EXPIRY < <(python3 - "$BLOB_URL" <<'PY'
import sys, urllib.parse as up
u = up.urlparse(sys.argv[1])
qs = up.parse_qs(u.query)
se = qs.get("se", ["unknown"])[0]
print(u.hostname or "", u.query or "", se)
PY
)

if [[ -z "$HOST" || -z "$SAS" ]]; then
  log "ERROR: Invalid Blob SAS URL in /root/blob-url.txt"
  exit 1
fi
log "Target Host : $HOST"
log "SAS Expires : $EXPIRY (current UTC: $(date -u '+%FT%TZ'))"

# 2. Resolve Blob hostname via 8.8.8.8 into /etc/hosts (never touch /etc/resolv.conf)
refresh_dns() {
  local ip
  ip=$(dig +short @8.8.8.8 "$HOST" | grep -E '^[0-9.]+$' | head -1 || true)
  if [[ -n "$ip" ]]; then
    sed -i '/# tmp-blob$/d' /etc/hosts
    echo "$ip $HOST # tmp-blob" >> /etc/hosts
    log "Resolved $HOST -> $ip"
    return 0
  fi
  log "WARN: Could not resolve $HOST via 8.8.8.8 yet"
  return 1
}

refresh_dns || { log "FATAL: Storage account $HOST does not exist in global DNS!"; exit 1; }

# 3. Pre-flight check: disk space + HTTP 206 Range support + exact size
FREE_GB=$(df -BG "$DEST_DIR" | awk 'NR==2{gsub("G","",$4); print $4}')
log "Free space on /uipath: ${FREE_GB} GB"
if (( FREE_GB < 110 )); then
  log "FATAL: Need at least 110 GB free on /uipath (have ${FREE_GB} GB)."
  exit 1
fi

HDR=$(curl -sS --http1.1 -r 0-1023 -D - -o /dev/null --max-time 20 "$BLOB_URL" | tr -d '\r')
if ! echo "$HDR" | grep -q "^HTTP/1.1 206"; then
  log "FATAL: Blob pre-flight did not return HTTP 206! Headers:"
  echo "$HDR" | head -15 | tee -a "$LOG"
  exit 1
fi
REMOTE_SIZE=$(echo "$HDR" | awk -F'/' '/^[Cc]ontent-[Rr]ange:/{print $2}' | tail -1)
log "[PREFLIGHT OK] HTTP 206 verified | Remote blob size: ${REMOTE_SIZE} bytes (expected ${EXPECTED_SIZE})"

# 4. Clean any old partial files/jobs before starting fresh
pkill -f "as-fs-2.2610.0.tar.gz" 2>/dev/null || true
rm -f "$DEST" "$DEST_DIR"/.azDownload-*
rm -rf /root/.azcopy/*

# 5. Download with azcopy + 16-hour auto-resume loop
log "Starting azcopy transfer..."
/usr/local/bin/azcopy copy "$BLOB_URL" "$DEST" --from-to=BlobLocal --block-size-mb=8 2>&1 | tee -a "$LOG"
RC=$?

JOB_ID=$(awk '/^Job [0-9a-f-]{36} has started/{id=$2} END{print id}' "$LOG")
RESUME_FAILS=0
ATTEMPT=1

while [[ $RC -ne 0 && $ATTEMPT -le 1000 ]]; do
  CUR_FINAL=$(stat -c%s "$DEST" 2>/dev/null || echo 0)
  [[ "$CUR_FINAL" == "$EXPECTED_SIZE" ]] && { RC=0; break; }

  log "WARN: azcopy interrupted (rc=$RC). Waiting 60s before retry $ATTEMPT/1000..."
  sleep 60
  refresh_dns || continue

  if [[ -n "$JOB_ID" && $RESUME_FAILS -lt 5 ]]; then
    BEFORE_BYTES=$(du -sb "$DEST_DIR" 2>/dev/null | awk '{print $1}')
    /usr/local/bin/azcopy jobs resume "$JOB_ID" --source-sas="$SAS" 2>&1 | tee -a "$LOG"
    RC=$?
    AFTER_BYTES=$(du -sb "$DEST_DIR" 2>/dev/null | awk '{print $1}')
    if [[ $RC -ne 0 && "${AFTER_BYTES:-0}" -le "${BEFORE_BYTES:-0}" ]]; then
      ((RESUME_FAILS++))
    else
      RESUME_FAILS=0
    fi
  else
    log "WARN: Job $JOB_ID not resumable; starting fresh azcopy job..."
    rm -f "$DEST" "$DEST_DIR"/.azDownload-*
    rm -rf /root/.azcopy/*
    /usr/local/bin/azcopy copy "$BLOB_URL" "$DEST" --from-to=BlobLocal --block-size-mb=8 2>&1 | tee -a "$LOG"
    RC=$?
    JOB_ID=$(awk '/^Job [0-9a-f-]{36} has started/{id=$2} END{print id}' "$LOG")
    RESUME_FAILS=0
  fi
  ((ATTEMPT++))
done

sed -i '/# tmp-blob$/d' /etc/hosts

# 6. Final size + SHA256 verification
ACTUAL_SIZE=$(stat -c%s "$DEST" 2>/dev/null || echo 0)
log "Downloaded file size: $ACTUAL_SIZE bytes"
if [[ "$ACTUAL_SIZE" != "$EXPECTED_SIZE" ]]; then
  log "ERROR: Size mismatch ($ACTUAL_SIZE != $EXPECTED_SIZE)"
  exit 1
fi

log "Computing SHA256 checksum (~3-5 mins on HDD)..."
ACTUAL_SHA=$(sha256sum "$DEST" | awk '{print $1}')
log "Actual SHA256  : $ACTUAL_SHA"
log "Expected SHA256: $EXPECTED_SHA"

if [[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]]; then
  rm -f /root/blob-url.txt
  log "=========================================================="
  log "SUCCESS! as-fs-2.2610.0.tar.gz FULLY DOWNLOADED & VERIFIED"
  log "=========================================================="
  exit 0
else
  log "ERROR: SHA256 MISMATCH!"
  exit 1
fi
EOF
chmod +x /root/download-blob-overnight.sh
```

  - **Troubleshooting 3 — Diagnosing `~0.6 MB/s` (`~5 Mbps`) transfer ceiling & overnight TCP resets:**
    - Inspected `/root/.azcopy/<job-id>.log`: the lab firewall reset TCP connections 10+ times overnight (`read: connection reset by peer` / `connection timed out`), and `azcopy` recovered every dropped `8 MiB` block automatically on `Try=2` (`0 Failed`, `Q: 0, D: 0` confirming zero disk write bottleneck).
    - Executed parallel `HTTP 206` scaling tests (`1`, `4`, `16`, `64`, `128`, and `256` connections) plus side-by-side throughput tests against three external endpoints (Cloudflare Speedtest, EU CDN, and Azure Blob): all external internet destinations plateaued at `≤ 4–5 Mbps` (`~0.5 MB/s`) on `192.168.6.245`, proving a lab WAN bandwidth cap (while MobaXterm's higher NIC counter reflected internal RKE 2/Ceph east-west cluster traffic). Kept the running `azcopy` job untouched rather than risking a single-file `jobs resume` restart from `0%`.
  - Once complete, locked the verified bundle at the kernel filesystem level (`chattr +i /uipath/2.2610.0-downloads/as-fs-2.2610.0.tar.gz`) to prevent accidental deletion during upgrade steps.

- **Result:** `100.0%` completed (`Total Number of Bytes Transferred: 91811450880`, `Failed: 0`), `SHA256` verified (`42d98f005d3b58c84e2197e787ad8e6d5332cb9f6f82b8dca5027f334b98753a`), and `# tmp-blob` / `/root/blob-url.txt` automatically cleaned up.

---
## 15. Pre-Upgrade Gates, Config Updates & `2.2610.0` Registry Hydration (Phase 15)

### Step 15.1: Verify Pre-Upgrade Gates (SQL 2022+, Node Parity, Ceph `HEALTH_OK`, `etcd` Mounts & Space)

- **What was done:**
  - Verified all mandatory `2.2610.0` upgrade gates before modifying the cluster:
    1. **Kubernetes version parity:** All `5/5` nodes `Ready` on identical `v1.35.0+rke2r1`.
    2. **ArgoCD & Rook-Ceph health:** All `23/23` ArgoCD applications `Synced` + `Healthy`; `ceph -s` reported `HEALTH_OK` (`3` mons in quorum, `3/3` OSDs `up` / `in`, `88/88` PGs `active+clean`).
    3. ** `etcd` mount order safety:** Verified distinct block device IDs across all 3 masters (`stat -c '%n -> %D' /var/lib/rancher /var/lib/rancher/rke2/server/db` → `fd02` vs `fd05`) so node reboots during `rke2 upgrade` could never shadow `etcd` data.
    4. **SQL Server 2022+ requirement (`2.2610.0` drops SQL 2019 support):** Verified SQL Server major version (`>= 16` / SQL Server 2022+) and `READ_COMMITTED_SNAPSHOT = 1` on `as-sql01` (`192.168.6.231:1433`):

```bash
python3 - <<'EOF'
import socket, struct
s = socket.create_connection(("192.168.6.231", 1433), timeout=3)
s.sendall(bytes.fromhex("12010014000001000000060006ff090000000000"))
p = s.recv(1024)[8:]; s.close()
off, _ = struct.unpack(">HH", p[1:5])
maj, mn, bld = struct.unpack(">BBH", p[off:off+4])
yr = {15:"2019 (UNSUPPORTED)", 16:"2022 (SUPPORTED OK)", 17:"2025 (SUPPORTED OK)"}.get(maj, str(maj))
print(f"SQL Server Version: {yr} [v{maj}.{mn}.{bld}]")
EOF
```

  - Saved pre-upgrade config backup (`/root/cluster_config.json.pre-2610`) and RKE 2 `etcd` snapshot (`rke2 etcd-snapshot save --name pre-2610-2026-12-24`).
  - Removed obsolete `2.2510.2` tarballs from `/uipath` (`rm -f /uipath/as-2.2510.2.tar.gz /uipath/as-fs-2.2510.2.tar.gz /uipath/as-2.2510.2-sha256sum.txt`), freeing `105 GB` and expanding `/uipath` free space from `319 GB` to ** `423 GB` (`18%` used)**.

### Step 15.2: Update `cluster_config.json` for `2.2610.0` & Re-Enable HAProxy Port `30070`

- **What was done:**
  - Updated `/opt/UiPathAutomationSuite/cluster_config.json` on `as-master1` with the `2.2610.0` in-cluster registry and NotificationService subscription sync settings (while preserving `kerberos_auth_config` and SQL settings), then distributed it to all 5 nodes:

```bash
python3 - <<'EOF'
import json
p = '/opt/UiPathAutomationSuite/cluster_config.json'
cfg = json.load(open(p))
cfg['registries'] = {}
cfg['install_type'] = 'offline'
cfg.setdefault('platform', {'enabled': True})
cfg['platform']['enabled'] = True
cfg['platform'].setdefault('advanced_configuration', {}).setdefault('messagebus-service', {}).setdefault('appConfig', {})[
    'FeatureFlags__Flight.NotificationService.DataSyncing.OR.NotificationService.Enabled'
] = '{{ "true" }}'
with open(p, 'w') as f:
    json.dump(cfg, f, indent=2)
print("cluster_config.json updated OK | registries:", cfg['registries'], "| kerberos:", cfg.get('kerberos_auth_config', {}).get('enabled'))
EOF

for h in 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  scp -q /opt/UiPathAutomationSuite/cluster_config.json root@$h:/opt/UiPathAutomationSuite/cluster_config.json
done
```

  - On `as-lb01` (`192.168.6.214`), restored `/etc/haproxy/haproxy.cfg.with-tmpreg` to re-open TCP port `30070` → `as-master1:30070` (`haproxy -c -f /etc/haproxy/haproxy.cfg && systemctl reload haproxy`).

- **Why:** `2.2610.0` upgrades using the in-cluster registry strictly require `"registries": {}`, and the `messagebus-service` feature flag migrates Orchestrator alert subscriptions automatically during upgrade.

### Step 15.3: Hydrate `2.2610.0` Temporary Registry (`:30070`) & HA In-Cluster Registry (`--serial`)

- **What was done:**
  - Unpacked `installer-2.2610.0.zip` (`Version: 2.2610.0`), installed `registry-tmp` on `:30070`, verified `http://as-ha.lab.local:30070/v2/` via HAProxy, extracted `as-fs-2.2610.0.tar.gz` into `registry-tmp`, and seeded all 3 HA in-cluster registry replicas (`docker-registry-0..2`) sequentially inside `tmux`:

```bash
./bin/uipathctl registry install-temp-registry \
  -i /opt/UiPathAutomationSuite/cluster_config.json 2>&1 | tee /root/2610-1-tmpreg-install.log

curl -sfI http://as-ha.lab.local:30070/v2/ | head -5

./bin/uipathctl registry hydrate-temp-registry \
  --offline-bundle /uipath/2.2610.0-downloads/as-fs-2.2610.0.tar.gz \
  -i /opt/UiPathAutomationSuite/cluster_config.json 2>&1 | tee /root/2610-2-tmpreg-hydrate.log

./bin/uipathctl rke2 registry hydrate-registry \
  /opt/UiPathAutomationSuite/cluster_config.json --serial --timeout 3h 2>&1 | tee /root/2610-3-incluster-hydrate.log
```

  - **Troubleshooting — `context deadline exceeded` right after pushing 558/558 images:**
    - On the first `hydrate-registry --serial` run (default `1h30m` command timeout), all **558 images** finished uploading (`Number of uploaded images: 558, failed image count: 0`), and the `1h30m` timer expired 1 second later during the final `mark registry ready` step (`failed to list cilium pods ... context deadline exceeded`).
    - Re-ran `hydrate-registry --serial --timeout 3h`; Docker Registry HTTP v 2 skipped all 558 already-present blobs (`existing blob`) in minutes and marked all 3 `docker-registry-0..2` pods ready.

---

## 16. In-Place Upgrade Execution (`2.2510.2` → `2.2610.0`, RKE 2 `v1.35.0` → `v1.37.2`) (Phase 16)

### Step 16.1: Run `2.2610.0` Pre-Upgrade Prerequisite Checks & Fix `as-worker1` `OutOfmemory` Admission Error

- **What was done:**
  - Executed `uipathctl rke2 prereq run` (`0` errors, `1` logrotate warning) and `uipathctl prereq run`.
  - **Troubleshooting — `uipath-check/general-prereq` `STATUS: OutOfmemory` on `as-worker1`:**
    - First run of `uipathctl prereq run` failed with `job uipath-check/general-prereq-... failed`. Inspecting `kubectl -n uipath-check get pods -o wide` showed `0/1 OutOfmemory` on `as-worker1`, caused by 47 leftover `uipath-check` pods + live `2.2510.2` pods pushing `as-worker1`'s allocated memory requests past its `15.3 GiB` kubelet admission cap.
    - Deleted the stale `uipath-check` namespace (`kubectl delete ns uipath-check --wait=true`), dropped Linux page caches on all 5 nodes, and re-ran `uipathctl prereq run` (cleaning `uipath-check` again before maintenance mode).
- **Result:** All **13 SQL `2.2610.0` checks** (including SQL 2022+, `UNIFIED-AUDIT`, and Kerberos `kinit`), DNS, cgroup v 2, network policies, and registry pull checks passed ** `✔ 5/5 nodes successful` **.

### Step 16.2: Enable Maintenance Mode, Run `cluster pre-upgrade` & Upgrade RKE 2 (`v1.35.0` → `v1.37.2`)

- **What was done:**
  - Enabled cluster maintenance mode and ran the mandatory pre-upgrade storage/Helm ownership migration:

```bash
./bin/uipathctl cluster maintenance enable 2>&1 | tee /root/2610-6-maint-enable.log
./bin/uipathctl cluster maintenance is-enabled

./bin/uipathctl cluster pre-upgrade /opt/UiPathAutomationSuite/cluster_config.json \
  --versions-dir ./versions 2>&1 | tee /root/2610-7-pre-upgrade.log
```

  - **Troubleshooting 1 — Rancher SUC `directory-restriction` prehook failure on `rke2 upgrade`:**
    - Running `uipathctl rke2 upgrade` from `/opt/UiPathAutomationSuite/2.2610.0/installer` stopped at prehook `directory-restriction` (`upgrade cannot run from SUC working directory /opt/UiPathAutomationSuite/2.2610.0/installer`).
    - **Fix:** In `2.2610.0`, Rancher System Upgrade Controller (`SUC`) reserves `/opt/UiPathAutomationSuite/2.2610.0/installer` across all 5 nodes to unpack upgrade artifacts itself. Moved the working CLI directory on `as-master1` to `/uipath/installer-2.2610.0`, symlinked `cluster_config.json`, cleared `/opt/UiPathAutomationSuite/2.2610.0` on all 5 nodes for SUC, and ran `rke2 upgrade`:

```bash
mv /opt/UiPathAutomationSuite/2.2610.0/installer /uipath/installer-2.2610.0
ln -sf /opt/UiPathAutomationSuite/cluster_config.json /uipath/installer-2.2610.0/cluster_config.json
for h in 192.168.6.245 192.168.6.246 192.168.6.247 192.168.6.209 192.168.6.210; do
  ssh root@$h 'rm -rf /opt/UiPathAutomationSuite/2.2610.0'
done

cd /uipath/installer-2.2610.0
./bin/uipathctl rke2 upgrade /opt/UiPathAutomationSuite/cluster_config.json \
  --versions versions/helm-charts.json \
  --timeout 3h 2>&1 | tee /root/2610-8-rke2-upgrade.log
```

  - **Troubleshooting 2 — Two-pass RKE 2 rolling upgrade (`1.35.0 → 1.36.x → 1.37.2`) & API restart retries:**
    - Because Kubernetes prohibits skipping a minor version in one hop, `uipathctl rke2 upgrade` automatically executed two sequential rolling passes across all 3 masters and 2 workers (`v1.35.0 → v1.36.x`, then `v1.36.x → v1.37.2`) plus core infrastructure upgrades (Rook-Ceph, Cilium, ArgoCD, and Istio `sidecar → ambient`). Expected `127.0.0.1:6443: connection refused. Retrying...` warnings appeared briefly while `as-master1`'s `rke2-server` restarted and reconnected automatically.

### Step 16.3: Unattended Application Upgrade (`/root/finish-2610-upgrade.sh`), Dual HDD Probe Guard & Maintenance Exit

- **What was done:**
  - Deployed `/root/finish-2610-upgrade.sh` in detached `tmux` session `finish2610` to chain the remaining steps unattended (gating on `5/5` `v1.37` nodes, running a container-name-matched Python HDD probe guard for `argocd-repo-server` and `orchestrator` under Istio `ambient` mode, creating `cm/migration-lock`, running `uipathctl manifest apply`, disabling maintenance mode, and running `uipathctl health check`):

```bash
cat > /root/finish-2610-upgrade.sh <<'EOF'
#!/usr/bin/env bash
set -uo pipefail

export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/var/lib/rancher/rke2/bin"

INST="/uipath/installer-2.2610.0"
CFG="/opt/UiPathAutomationSuite/cluster_config.json"
MAIN_LOG="/root/2610-auto-finish.log"
: > "$MAIN_LOG"

log() { echo "[$(date '+%F %T')] $*" | tee -a "$MAIN_LOG"; }

GUARD_PID=""
cleanup() { [[ -n "$GUARD_PID" ]] && kill "$GUARD_PID" 2>/dev/null || true; }
trap cleanup EXIT

# 1. Wait for running rke2 upgrade to exit
log "Watcher started. Waiting for running 'uipathctl rke2 upgrade' to finish..."
while pgrep -f "uipathctl.*rke2.*upgrade" >/dev/null 2>&1; do
  sleep 30
done
sleep 15
log "'rke2 upgrade' process exited. Waiting for local Kube API (127.0.0.1:6443)..."

for i in $(seq 1 60); do
  kubectl get nodes >/dev/null 2>&1 && break
  sleep 5
done

cd "$INST"
FORCE_RKE2="";     ./bin/uipathctl rke2 upgrade --help 2>&1 | grep -q -- '--force' && FORCE_RKE2="--force"
FORCE_MANIFEST=""; ./bin/uipathctl manifest apply --help 2>&1 | grep -q -- '--force' && FORCE_MANIFEST="--force"
FORCE_MAINT="";    ./bin/uipathctl cluster maintenance disable --help 2>&1 | grep -q -- '--force' && FORCE_MAINT="--force"

# 2. Auto-retry rke2 upgrade if known agent context-canceled bug occurred or any node < v1.37
UPGRADED_NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -c 'v1\.37\.' || true)
RKE_ERR=$(tail -20 /root/2610-8-rke2-upgrade.log 2>/dev/null | grep -cE '^Error:|level=fatal' || true)

RKE_TRY=1
while [[ ( "$UPGRADED_NODES" -lt 5 || "$RKE_ERR" -gt 0 ) && $RKE_TRY -le 2 ]]; do
  log "WARN: rke2 upgrade needs retry (v1.37 nodes=$UPGRADED_NODES/5, err_lines=$RKE_ERR). Running retry $RKE_TRY/2..."
  cd "$INST"
  ./bin/uipathctl $FORCE_RKE2 rke2 upgrade "$CFG" \
    --versions versions/helm-charts.json \
    --timeout 3h <<< "y" 2>&1 | tee -a /root/2610-8-rke2-upgrade.log
  RC=${PIPESTATUS[0]}
  sleep 15
  UPGRADED_NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -c 'v1\.37\.' || true)
  [[ $RC -eq 0 && "$UPGRADED_NODES" -eq 5 ]] && { RKE_ERR=0; break; }
  RKE_ERR=1
  ((RKE_TRY++))
done

kubectl wait --for=condition=Ready nodes --all --timeout=300s 2>&1 | tee -a "$MAIN_LOG" || true
UPGRADED_NODES=$(kubectl get nodes --no-headers 2>/dev/null | grep -c 'v1\.37\.' || true)
kubectl get nodes -o wide 2>&1 | tee -a "$MAIN_LOG"

if [[ "$UPGRADED_NODES" -lt 5 ]]; then
  log "FATAL: Only $UPGRADED_NODES/5 nodes reached v1.37. Stopping safely before manifest apply!"
  exit 1
fi
log "[STEP 8.4 OK] All 5/5 nodes upgraded to v1.37!"

# 3. Start background HDD probe guard (argocd-repo-server 15s + orchestrator 10m startupProbe)
(
  while true; do
    python3 - <<'PY' >/dev/null 2>&1 || true
import json, subprocess
run = lambda c: subprocess.check_output(c, shell=True, text=True)

try:
    d = json.loads(run("kubectl -n argocd get deploy argocd-repo-server -o json"))
    for i, c in enumerate(d["spec"]["template"]["spec"]["containers"]):
        if c["name"] == "repo-server" and c.get("livenessProbe", {}).get("timeoutSeconds", 15) < 15:
            ops = [
                {"op":"replace","path":f"/spec/template/spec/containers/{i}/livenessProbe/timeoutSeconds","value":15},
                {"op":"replace","path":f"/spec/template/spec/containers/{i}/livenessProbe/failureThreshold","value":10},
                {"op":"replace","path":f"/spec/template/spec/containers/{i}/readinessProbe/timeoutSeconds","value":15},
                {"op":"replace","path":f"/spec/template/spec/containers/{i}/readinessProbe/failureThreshold","value":10},
            ]
            subprocess.run(["kubectl","-n","argocd","patch","deploy","argocd-repo-server","--type=json","-p",json.dumps(ops)])
except Exception:
    pass

try:
    d = json.loads(run("kubectl -n uipath get deploy orchestrator -o json"))
    for i, c in enumerate(d["spec"]["template"]["spec"]["containers"]):
        if c["name"] == "orchestrator" and c.get("startupProbe", {}).get("failureThreshold", 120) < 120:
            app = json.loads(run("kubectl -n argocd get application orchestrator -o json"))
            opts = list(app.get("spec", {}).get("syncPolicy", {}).get("syncOptions", []))
            if "RespectIgnoreDifferences=true" not in opts:
                opts.append("RespectIgnoreDifferences=true")
            ptr = f"/spec/template/spec/containers/{i}/startupProbe"
            ign = [x for x in app.get("spec", {}).get("ignoreDifferences", []) if x.get("name") != "orchestrator"]
            ign.append({"group":"apps","kind":"Deployment","name":"orchestrator","jsonPointers":[ptr]})
            subprocess.run(["kubectl","-n","argocd","patch","application","orchestrator","--type=merge","-p",
                            json.dumps({"spec":{"ignoreDifferences":ign,"syncPolicy":{"syncOptions":opts}}})])
            sp = dict(c["startupProbe"], failureThreshold=120, timeoutSeconds=30)
            subprocess.run(["kubectl","-n","uipath","patch","deploy","orchestrator","--type=json","-p",
                            json.dumps([{"op":"replace","path":ptr,"value":sp}])])
except Exception:
    pass
PY
    sleep 20
  done
) &
GUARD_PID=$!
log "Started HDD probe guard (PID=$GUARD_PID)."

# 4. Step 8.5 — Create migration-lock ConfigMap & run manifest apply (up to 3 retries)
log "[Step 8.5] Creating migration-lock ConfigMap & running uipathctl manifest apply..."
kubectl -n uipath create cm migration-lock --from-literal=migration=pending --dry-run=client -o yaml | kubectl apply -f - 2>&1 | tee -a "$MAIN_LOG"

APPLY_RC=1
for TRY in 1 2 3; do
  log "[Step 8.5] manifest apply attempt $TRY/3..."
  cd "$INST"
  ./bin/uipathctl $FORCE_MANIFEST manifest apply "$CFG" \
    --versions versions/helm-charts.json \
    --component-timeout 1h \
    --timeout 4h <<< "y" 2>&1 | tee -a /root/2610-9-manifest-apply.log
  APPLY_RC=${PIPESTATUS[0]}
  if [[ $APPLY_RC -eq 0 ]]; then
    log "[Step 8.5 OK] manifest apply succeeded on attempt $TRY!"
    break
  fi
  log "WARN: manifest apply exited $APPLY_RC (attempt $TRY/3). Retrying in 60s..."
  sleep 60
done

kill "$GUARD_PID" 2>/dev/null || true
GUARD_PID=""

if [[ $APPLY_RC -ne 0 ]]; then
  log "FATAL: manifest apply failed after 3 attempts (rc=$APPLY_RC). Leaving maintenance mode as-is for inspection."
  exit 1
fi

# 5. Step 8.6 — Mandatory: Exit maintenance mode
log "[Step 8.6] Disabling cluster maintenance mode..."
cd "$INST"
./bin/uipathctl $FORCE_MAINT cluster maintenance disable <<< "y" 2>&1 | tee /root/2610-10-maint-disable.log
./bin/uipathctl cluster maintenance is-enabled 2>&1 | tee -a /root/2610-10-maint-disable.log

# 6. Step 8.7 — Final health check & status summary
sleep 30
log "[Step 8.7] Running uipathctl health check..."
./bin/uipathctl health check 2>&1 | tee /root/2610-11-health-check.log || true

log "=== Final ArgoCD Application Summary ==="
kubectl -n argocd get applications 2>&1 | tee -a "$MAIN_LOG"

log "=================================================================="
log "UPGRADE 2.2510.2 -> 2.2610.0 FINISHED! Next: Section 9 (License + TempReg cleanup)"
log "=================================================================="
EOF
chmod +x /root/finish-2610-upgrade.sh
tmux new -d -s finish2610 '/root/finish-2610-upgrade.sh'
```

- **Result:** All 5 nodes upgraded cleanly to `v1.37.2+rke2r1`, `manifest apply` succeeded on Attempt 1 (adding `as-portal-backend` and upgrading `platform`, `orchestrator`, and `integratedauth` to `2.2610.0`), maintenance mode was disabled, and once `prometheus-0` finished its brief startup WAL replay (`503`), all **24/24 ArgoCD applications** reached `Synced` + `Healthy`.

---
## 15. Post-Upgrade Verification: Automation Suite `2.2610.0`

- **Cluster health:** The post-upgrade `uipathctl` check completed successfully. The captured output reports `Checks complete!` and successful checks for the cluster services, including ArgoCD, Cert-Manager, Ceph, ETCD, Istio, Orchestrator, Platform, pods, and the remaining listed components.
- **Installed version:** The Host Administration portal reports **Version 2.2610.0**, confirming the upgraded version is running in the UI.

<img src="screenshots/Upgrade-2.2610.0-cluster-checks.png" alt="Upgrade-2.2610.0-cluster-checks" width="800">

<img src="screenshots/Upgrade-2.2610.0-host-version.png" alt="Upgrade-2.2610.0-host-version" width="800">
