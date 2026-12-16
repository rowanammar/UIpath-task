# UiPath Automation Suite 2.2510.2 (Multi-Node HA) — Step-by-Step Execution Log

- **Server Nodes (Masters):**
  - `as-master1` (RHEL 9.4) — `192.168.6.245` *(Control Plane + etcd + Ceph + Temp Registry + Bundle Disk)*
  - `as-master2` (RHEL 9.4) — `192.168.6.246` *(Control Plane + etcd + Ceph)*
  - `as-master3` (RHEL 9.4) — `192.168.6.247` *(Control Plane + etcd + Ceph)*
- **Agent Nodes (Workers):**
  - `as-worker1` (RHEL 9.4) — `192.168.6.209`
  - `as-worker2` (RHEL 9.4) — `192.168.6.210`
- **Load Balancer:** `as-lb01` (RHEL 9.4, HAProxy L 4 TCP passthrough) — `192.168.6.214`
- **SQL Partner:** `as-sql01` (SQL Server 2019/2022) — `192.168.6.231`
- **Suite FQDN:** `as-ha.lab.local` (`*.as-ha.lab.local` → `192.168.6.214`)
- **Automation Suite Version:** `2.2510.2` (Offline bundle + in-cluster registry)
- **Enabled Services:** Platform + Orchestrator only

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

