# UiPath Automation Suite 2024.10.9 — Step-by-Step Execution Log

- **Master Node:** `as-master` (RHEL 9.4) — `192.168.6.245`
- **Worker Node:** `as-worker` (RHEL 9.4) — `192.168.6.221`
- **SQL Partner:** `sql.lab.local` — `192.168.6.231`
- **Suite FQDN:** `autosuite.lab.local`
- **Automation Suite Version:** `2024.10.9` → upgraded in-place to `2.2510.3`
- **Enabled Services:** Platform + Orchestrator only

## 1. Network, Access & Host Preparation (Phase 0 & Phase 1)

### Step 1.1: Configure Hostname, Timezone & `/etc/hosts` (Master & Worker)

- **What was done:**
    - Set hostname to lowercase `as-master` on `192.168.6.245` and `as-worker` on `192.168.6.221`.
    - Set timezone to `Africa/Cairo` and verified `chronyd` time sync on both Linux nodes.
    - Enabled `sshd` and verified passwordless/root SSH access between `as-master` and `as-worker`.
    - Configured `/etc/hosts` identically on both `as-master` and `as-worker` for local name resolution:

```text
127.0.0.1   localhost localhost.localdomain localhost4 localhost4.localdomain4
::1         localhost localhost.localdomain localhost6 localhost6.localdomain6
192.168.6.245 as-master as-srv-01 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local
192.168.6.221 as-worker
192.168.6.231 sql.lab.local sql-01
```

### Step 1.2: External SQL Server 2022 Preparation (`sql.lab.local` — `192.168.6.231`)

- **What was done:**
    - **Hostname & Network:** Configured Windows Server hostname (`sql` / `sql.lab.local`) with static IP `192.168.6.231` and ensured Windows Defender Firewall allows inbound TCP port `1433` (and UDP `1434` if needed) from the cluster subnet (`192.168.6.0/24`) and Cilium pod CIDR (`10.42.0.0/16` ).
    - **SQL Server Network Configuration:** In **SQL Server Configuration Manager → SQL Server Network Configuration → Protocols for MSSQLSERVER**:
        - Enabled **TCP/IP**.
        - Under **TCP/IP Properties → IP Addresses → IPAll**, set **TCP Port** to `1433` and cleared **TCP Dynamic Ports**.
    - **Authentication Mode:** In **SQL Server Management Studio (SSMS) → Server Properties → Security**, enabled **SQL Server and Windows Authentication mode (Mixed Mode)** and restarted the `MSSQLSERVER` service.
    - **Service Account (`uipath_admin`):** Created the SQL login `uipath_admin` with SQL Server Authentication, unchecked password expiration/policy enforcement for lab stability, enabled the login, and assigned the `sysadmin` server role (required for `create_db: true` during installation):

```sql
CREATE LOGIN [uipath_admin] WITH PASSWORD = N'<SQL_ADMIN_PASSWORD>', DEFAULT_DATABASE = [master], CHECK_EXPIRATION = OFF, CHECK_POLICY = OFF;
ALTER LOGIN [uipath_admin] ENABLE;
ALTER SERVER ROLE [sysadmin] ADD MEMBER [uipath_admin];
```

### Step 1.3: Register RHEL Subscription & Install `tmux` (Master & Worker)

- **What was done:** Registered RHEL subscription and installed `tmux` on both `as-master` and `as-worker`:

```bash
yum install -y tmux
```

- **Why:** `tmux` protects long-running installer and node-join commands against SSH disconnects.

## 2. Linux Node Preparation (Phase 2)

### Step 2.1: Run Node Preparation Script on `as-master` and `as-worker`

- **What was done:** Executed the node preparation script (`/root/prep_master.sh` on `as-master` and the equivalent prep script on `as-worker`) as `root` and rebooted both VMs. The preparation performed:
    1. **OS validation:** Confirmed RHEL 9.4 (supported by AS `2024.10.9`).
    2. **cgroup v 2 check:** Verified `/sys/fs/cgroup/cgroup.controllers` is active.
    3. **Disable swap:** Ran `swapoff -a`, backed up `/etc/fstab`, and commented out swap entries.
    4. **Kernel modules & sysctl:** Loaded `br_netfilter` and persisted `/etc/modules-load.d/uipath.conf` and `/etc/sysctl.d/99-uipath.conf`:
        - `net.bridge.bridge-nf-call-iptables = 1`
        - `net.bridge.bridge-nf-call-ip6tables = 1`
        - `net.ipv4.ip_forward = 1`
        - `net.ipv4.conf.all.rp_filter = 0`
    5. **Disable conflicting services:** Disabled `firewalld` and `nm-cloud-setup`.
    6. **Enable required services:** Enabled `chronyd` and `auditd` (with `backlog_limit >= 8192`).
    7. **Crypto policy:** Set system crypto policy to `LEGACY` (`update-crypto-policies --set LEGACY`) on both RHEL 9 nodes to ensure TLS compatibility with external SQL Server 2022 connections.

- **Why:** Kubernetes/RKE 2 requires swap disabled, `br_netfilter` and IP forwarding enabled, `firewalld` off, `auditd` configured with sufficient backlog, and compatible TLS crypto policies.

### Step 2.2: Apply HDD Non-Rotational Workaround (Master & Worker)

- **What was done:** Since the lab VMs use HDDs instead of SSDs, created `/etc/udev/rules.d/60-nonrotational.rules` on both `as-master` and `as-worker` to present all SCSI disks (`sd[a-f]`) as non-rotational (`ROTA=0`):

```text
ACTION=="add|change", KERNEL=="sd[a-f]", ATTR{queue/rotational}="0"
```

Reload rules with:

```bash
udevadm control --reload-rules && udevadm trigger
```

- **Why:** Automation Suite / RKE 2 preflight checks require `rotational = 0` on cluster/etcd disks.

### Step 2.3: Run Preflight Validation (`/root/preflight_node.sh`) (Master & Worker)

- **What was done:** Executed `/root/preflight_node.sh` on both `as-master` and `as-worker` after reboot and fixes to verify hostname, `swap = 0`, cgroup v 2, `sysctl` parameters, `firewalld` inactive, `chronyd` / `auditd` active, `auditd` `backlog_limit = 8192`, `ROTA = 0`, and `/etc/hosts` resolution.
- **Result:** `RESULT: ALL PREFLIGHT CHECKS PASSED` on both nodes.
	
## 3. Installer Extraction & RPM Prerequisites (Phase 3)

### Step 3.1: Extract Installer & Install OS Packages (`as-master` & `as-worker`)

- **What was done:**
    - Downloaded and extracted the Automation Suite `2024.10.9` installer into `/opt/UiPathAutomationSuite/2024.10.9/installer/` on `as-master` and synced/extracted the installer directory onto `as-worker` at the exact same path (`/opt/UiPathAutomationSuite/2024.10.9/installer/`).
    - Ran the prerequisite RPM package installation on both nodes.
- **Result:** All required packages reported ✅ (`podman >= 4.0.2`, `bind-utils`, `openssl`, `wget`, `unzip`, etc.) on both `as-master` and `as-worker`.

## 4. Disk Configuration on Master & Worker (Phase 4)

### Final Disk Layout on `as-master`

|Device|Size|Role|Mounts / Status|
|---|---|---|---|
| `sda` |40 G|OS Disk| `/boot/efi`, `/boot`, `/` (`rhel-root`), `rhel-swap` (untouched)|
| `sdb` |16 G|etcd| `/var/lib/rancher/rke2/server/db` (`uipathetcdvg-etcdlv`)|
| `sdc` |256 G|Cluster| `/var/lib/rancher`, `/var/lib/kubelet`, `/opt/UiPathAutomationSuite` (`uipathvg`)|
| `sdd` |512 G|Data| `/datadisk/monitoring`, `/datadisk/insights`, `/datadisk/registry`, `/datadisk/objectstore` (`uipathdatavg`)|
| `sde` |512 G|Ceph Objectstore|Raw disk with DevLink configured|
| `sdf` |512 G|Backup|Left raw (to be configured post-install)|

### Step 4.1: Configure Cluster Disk on `as-master` (`/dev/sdc`, 256 G)

- **Command:**

```bash
./bin/uipathctl rke2 disk --cluster-disk-name /dev/sdc
```

- **Result:** `[SUCCESS] Cluster disk is configured successfully at dev location /dev/sdc.` Created `uipathvg` with `rancherlv`, `kubeletlv`, and `installerlv` mounted at `/opt/UiPathAutomationSuite`.
    

### Step 4.2: Configure etcd, Data & Ceph Raw Disks on `as-master`

- **Commands executed in order:**

```bash
# 1. etcd disk (16G)
./bin/uipathctl rke2 disk --etcd-disk-name /dev/sdb

# 2. Data disk (512G)
./bin/uipathctl rke2 disk --volume /dev/sdd --docker-registry --objectstore

# 3. Ceph objectstore raw disk (512G)
./bin/uipathctl rke2 disk --ceph-raw-disk-name /dev/sde
```

- **Verification:** Ran `mount -afv` and `lsblk` — all volumes mounted cleanly and Ceph DevLink succeeded.

### Step 4.3: Configure Cluster Disk on `as-worker` (`/dev/sdb` or dedicated worker cluster disk)

- **What was done:**
    - Configured the dedicated cluster disk on `as-worker` (`192.168.6.221`) for `/var/lib/rancher`, `/var/lib/kubelet`, and `/opt/UiPathAutomationSuite` (agent/worker nodes do not require dedicated etcd, data, or Ceph raw disks):

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl rke2 disk --cluster-disk-name /dev/sdb
```

- After mounting `/opt/UiPathAutomationSuite` on the dedicated cluster LVM volume (`uipathvg`), verified that `/opt/UiPathAutomationSuite/2024.10.9/installer/` remained populated inside the mounted filesystem (re-extracting or copying it back in if needed).
- **Verification:** Ran `mount -afv` and `lsblk` on `as-worker` to confirm `rancherlv`, `kubeletlv`, and `installerlv` were cleanly mounted.

## 5. Cluster Configuration (Phase 5)

### Step 5.1: Generate `rke_token` & Create `cluster_config.json`

- **What was done:**
    - Generated a cluster token (`rke_token`) via `/proc/sys/kernel/random/uuid`.
    - Created `/opt/UiPathAutomationSuite/cluster_config.json` on `as-master` with:
        - `fqdn` and `fixed_rke_address`: `autosuite.lab.local`
        - `profile`: `default`, `zone_resilience`: `false`
        - `registries`: `registry.uipath.com` (Docker & Helm)
        - `sql`: `sql.lab.local:1433`, user `uipath_admin`, `create_db: true`, plus matching .NET, JDBC, ODBC, and SQLAlchemy connection string templates
        - `external_object_storage.enabled`: `false`
        - **Enabled services:** `platform` and `orchestrator` set to `true`; all other services (`action_center`, `dataservice`, `automation_hub`, `automation_ops`, `test_manager`, `insights`, `apps`, `aicenter`, `documentunderstanding`, `task_mining`, `processmining`, `asrobots`) set to `false`.
- **Verification & Distribution:**

```bash
jq . /opt/UiPathAutomationSuite/cluster_config.json
scp /opt/UiPathAutomationSuite/cluster_config.json root@192.168.6.221:/opt/UiPathAutomationSuite/cluster_config.json
```

## 6. RKE 2 Prerequisite Validation (Phase 6)

### Step 6.1: Initial RKE 2 Prereq Run on `as-master`

- **Command:**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl rke2 prereq run /opt/UiPathAutomationSuite/cluster_config.json \
  --node-type server \
  --machines "192.168.6.245,192.168.6.221" \
  --versions versions/helm-charts.json \
  --verbose
```

### Step 6.2: RKE 2 Prereq Validation on `as-worker`

- **Command:**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl rke2 prereq run /opt/UiPathAutomationSuite/cluster_config.json \
  --node-type agent \
  --machines "192.168.6.245,192.168.6.221" \
  --versions versions/helm-charts.json \
  --verbose
```

## 7. RKE 2 Installation & Worker Node Join (Phase 7)

### Step 7.1: Install RKE 2 & Core Infra on `as-master`

- **Command (run inside `tmux`):**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl rke2 install \
  -i /opt/UiPathAutomationSuite/cluster_config.json \
  -o ./output.json \
  -k \
  --accept-license-agreement
```

### Step 7.2: Persist `kubectl` Environment on `as-master`

- **What was done:**

```bash
echo 'export KUBECONFIG=/etc/rancher/rke2/rke2.yaml' >> /root/.bashrc
echo 'export PATH=$PATH:/var/lib/rancher/rke2/bin' >> /root/.bashrc
source /root/.bashrc
```

### Step 7.3: Join Worker Node (`as-worker`)

- **Command (run on `as-worker` inside `tmux`):**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl rke2 install \
  -i /opt/UiPathAutomationSuite/cluster_config.json \
  -o ./output.json \
  -k \
  -j agent \
  --accept-license-agreement
```

- **Verification (on `as-master`):**

```bash
kubectl get nodes -o wide
```

Confirmed `as-master` (`control-plane,etcd`) and `as-worker` (`<none>`, the display for an agent node) reached `Ready` status on RKE 2 `v1.36.0+rke2r1`.

## 8. Cluster Prerequisites & Application Installation (Phase 8)

### Step 8.1: Check Ceph Before `manifest apply` (`as-master`)

- **Command:**

```bash
kubectl get pods -n rook-ceph
```

- **Result:** `No resources found in rook-ceph namespace.` This is expected, because Rook-Ceph is deployed during `manifest apply`.

### Step 8.2: First `prereq create` Run

- **Command (run inside `tmux`):**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer/
./bin/uipathctl prereq create /opt/UiPathAutomationSuite/cluster_config.json \
  --versions versions/helm-charts.json
```

- **Result:** Failed at `CONNECT` for `AutomationSuite_Orchestrator` and `AutomationSuite_Platform` with `TCP Provider, error: 35`.

### Step 8.3: Diagnose the SQL Connection

- **Commands:**

```bash
# TCP port from the master
timeout 5 bash -c '</dev/tcp/192.168.6.231/1433' && echo OPEN || echo BLOCKED

# Name resolution on the node
getent hosts sql.lab.local

# Encryption settings in the connection strings
grep -oiE '(Encrypt|TrustServerCertificate)=[^;"&]+' /opt/UiPathAutomationSuite/cluster_config.json | sort | uniq -c

# Name resolution inside the cluster
kubectl run dnstest --image=busybox:1.36 --restart=Never -- nslookup sql.lab.local
sleep 15
kubectl logs dnstest
kubectl delete pod dnstest
```

- **Result:** Port `OPEN`, node resolution and encryption settings correct, but the pod returned `NXDOMAIN` for `sql.lab.local`.

### Step 8.4: Add Lab Names to CoreDNS

- **What was done:**
    - Backed up the `kube-system/rke2-coredns-rke2-coredns` ConfigMap to `/root/coredns-backup.yaml`.
    - Applied an edited copy (`/root/coredns-new.yaml`) with this block above `forward . /etc/resolv.conf`, so CoreDNS serves the lab names:

```text
hosts {
    192.168.6.231 sql.lab.local
    192.168.6.245 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local
    fallthrough
}
```

- **Verification:**

```bash
kubectl -n kube-system get cm rke2-coredns-rke2-coredns -o yaml | grep -A5 'hosts {'
```

- **Result:** `sql.lab.local` resolved to `192.168.6.231` from a pod.
- **Why:** Pods resolve names through CoreDNS, not through the node's `/etc/hosts`.

### Step 8.5: Re-run `prereq create`

- **Result:** Succeeded. It also enabled `READ_COMMITTED_SNAPSHOT` and `ALLOW_SNAPSHOT_ISOLATION` on `AutomationSuite_Orchestrator`.

### Step 8.6: First Cluster-Level `prereq run`

- **Command:**

```bash
./bin/uipathctl prereq run /opt/UiPathAutomationSuite/cluster_config.json \
  --versions versions/helm-charts.json
```

- **Result:** Aborted with `timed out waiting for the condition` on a `general-prereq` job, because image pulls were slow.

### Step 8.7: Second `prereq run` & Manual Image Copy

- **What was done:**
    - Re-ran `prereq run`. A `network-prereq` echo pod on `as-master` stayed in `ContainerCreating` for about 20 minutes, pulling `sf-k8-utils-rhel:2026.05.8`.
    - Copied that image (509.9 MiB) from `as-worker` to `as-master` over the LAN:

```bash
IMG=registry.uipath.com/uipath/sf-k8-utils-rhel:2026.05.8
CTR="/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io"

ssh root@192.168.6.221 "$CTR images export --platform linux/amd64 - $IMG" | $CTR images import -
$CTR images ls | grep sf-k8-utils
```

- **Result:** The run completed with 2 errors (`Capacity` and the `objectstore` DNS check) and 2 warnings.

### Step 8.8: Clear Stuck `buffer-*` Pods

- **What was done:** Found 14 `buffer-*` pods `Terminating` for 49 minutes on `as-master`, holding about 3.6 vCPU and 5.4 GiB of requests. Restarted RKE 2:

```bash
systemctl restart rke2-server
kubectl get nodes
kubectl get pods -n uipath-check
```

- **Result:** Both nodes `Ready`; no pods left in `uipath-check`.

### Step 8.9: Third `prereq run` & Subdomain Fix

- **Result:** `Capacity` passed. 1 error remained: `objectstore.autosuite.lab.local` did not resolve on `as-master` (the lookup went to `8.8.8.8`).
- **Fix (on `as-master`):**

```bash
grep -q 'objectstore.autosuite.lab.local' /etc/hosts || \
  echo '192.168.6.245 objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local' >> /etc/hosts
getent hosts objectstore.autosuite.lab.local
```

### Step 8.10: Final `prereq run`

- **Result (2026-12-01, about 12:17):** `Checks complete!` with **0 errors** and 2 warnings (`LOGROTATE`, `PRIVATE_CERTIFICATE`).

### Step 8.11: Unattended `manifest apply` 

- **What was prepared:** A reusable script, `/root/overnight_install.sh`, that runs `prereq create` and `prereq run`, then retries `manifest apply` until it succeeds. It writes a timestamped log and blocks a second copy of itself.

```bash
cat > /root/overnight_install.sh <<'SCRIPT'
#!/bin/bash
VERSION="${VERSION:-2024.10.9}"
CONFIG="${CONFIG:-/opt/UiPathAutomationSuite/cluster_config.json}"
INSTALLER="/opt/UiPathAutomationSuite/$VERSION/installer"
RETRY_DELAY="${RETRY_DELAY:-300}"
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH="$PATH:/var/lib/rancher/rke2/bin"

exec 9>/var/lock/uipath-install.lock
flock -n 9 || { echo "Install script is already running."; exit 1; }

LOG="/root/overnight_install_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -ia "$LOG") 2>&1
trap 'echo "[$(date)] Stopped by user."; exit 130' INT TERM

cd "$INSTALLER" || exit 1
ARGS=("$CONFIG" --versions versions/helm-charts.json)

for step in create run; do
  echo "[$(date)] prereq $step"
  ./bin/uipathctl prereq "$step" "${ARGS[@]}" ||
    { echo "[$(date)] prereq $step FAILED. Fix it, then rerun."; exit 1; }
done

attempt=1
while true; do
  echo "[$(date)] manifest apply, attempt $attempt"
  ./bin/uipathctl manifest apply "${ARGS[@]}" \
    --timeout 168h0m0s --component-timeout 48h0m0s && break
  echo "[$(date)] Attempt $attempt failed. Unhealthy pods:"
  kubectl get pods -A --no-headers | grep -vE 'Running|Completed'
  attempt=$((attempt + 1))
  sleep "$RETRY_DELAY"
done
echo "[$(date)] SUCCESS on attempt $attempt"
SCRIPT
chmod +x /root/overnight_install.sh
```

- **How to run:**

```bash
tmux new-session -A -s install      
/root/overnight_install.sh
```

- **Monitor:** Detach with `Ctrl+B`, then `D`; return with `tmux attach -t install`; follow the log with `tail -f /root/overnight_install_*.log`.
- **Note:** The script does not restart by itself after a reboot of `as-master`.

### Step 8.12: Run the Unattended Installer

- **What was done:** Ran `/root/overnight_install.sh` inside the tmux session 
- **Log file:** `/root/overnight_install_20261201_170927.log` (started 2026-12-01 17:09:27).
- **Result:** Attempt 1 failed and the script retried automatically (see the steps below for what happened in between). The final outcome is in Step 8.19.
- **Why:** The retry loop absorbs transient failures such as slow image pulls and API-server restarts on HDD-backed storage.

### Step 8.13: Monitor Until Completion

- **Commands:**

```bash
kubectl -n uipath get pods | grep -vE "Running|Completed"
tail -n 10 /root/overnight_install_20261201_170927.log
```

- **Result:** `authorization-service-dbmigrator` and `orchestrator-migrations` reached `Completed`. `robotube` and `identity-service-api` passed `PodInitializing` to `Running`. The installer then printed its final line: `[Wed Dec 2 04:20:16 PM EET 2026] SUCCESS on attempt 2`. All ArgoCD applications were created.

## 9. Post-Installation Verification (Phase 9)

### Step 9.1: Application & Pod Verification (2026-12-02, about 16:47)

- **Commands:**

```bash
kubectl -n uipath get pods | grep -vE "Running|Completed"
kubectl -n argocd get application
```

- **Result:** No non-running pods in `uipath`. 20 of 22 ArgoCD applications `Synced / Healthy`, including `platform`, `orchestrator`, `auth`, `robotube`, `notificationservice`, `webhook`, `redis-cluster` and `gatekeeper`.

|Application|Sync|Health|
|---|---|---|
| `monitoring` |Synced|**Degraded**|
| `sfcore` |Synced|**Degraded**|

### Step 9.2: Cluster Health 

- **Commands:**

```bash
kubectl get nodes -o wide
kubectl get pods -A | grep -vE "Running|Completed"
kubectl describe nodes | grep -A 8 "Allocated resources"
kubectl top nodes
free -h
```

- **Result:**
    - Both nodes `Ready` on RKE 2 `v1.36.0+rke2r1` (RHEL 9.4, containerd 2.2.3-k3s1).
    - Pods not Running/Completed: `prometheus-monitoring-kube-prometheus-prometheus-0` (`Pending`) and 5 `sflogs-bucket-policy-rgw-user-script-job-*` pods (`Error`, see Step 9.4).

|Node|CPU requests|Memory requests|Actual memory|
|---|---|---|---|
| `as-master` |83%|94%|11952Mi (87%)|
| `as-worker` |62%|82%|7956Mi (58%)|

- **Observation:** Actual usage is below requested, so requests (not usage) are what block scheduling. Gatekeeper was still at 0 replicas when these numbers were taken.
- **Restart counts noted:** `publishermetaservice` 233, `webhook-service` 311, `orchestrator` 17, `kube-controller-manager` 8, `rook-ceph-mgr-a` 8, `rook-ceph-mon-a` 5, `argocd-repo-server` 3.

### Step 9.3: Root Cause of `prometheus-0` Pending

- **Commands:**

```bash
kubectl -n monitoring get pods
kubectl -n monitoring describe pod prometheus-monitoring-kube-prometheus-prometheus-0 | grep -A 15 "^Events:"
kubectl -n monitoring get pod prometheus-monitoring-kube-prometheus-prometheus-0 -o jsonpath='{range .spec.containers[*]}{.name}{"\t"}{.resources.requests}{"\n"}{end}'
kubectl -n monitoring get pvc | grep prometheus
kubectl top pods -A --sort-by=memory | head -15
```

- **Result:**
    - Events: `Insufficient memory` on both nodes, plus `1 node(s) didn't match PersistentVolume's node affinity`.
    - The PVC is bound to `prometheus-pv-as-master` (15Gi), with node affinity `kubernetes.io/hostname = as-master`.
    - Prometheus requests `cpu: 1` and `memory: 1200Mi`. `config-reloader` and `thanos-sidecar` request nothing.
    - Other monitoring pods (Alertmanager, Grafana, Thanos, node-exporter, kube-state-metrics) are `Running`.
- **Conclusion:** Prometheus can only run on `as-master`, and `as-master` has less than 1200Mi of unreserved memory, so it stays `Pending`.
- **Effect on ArgoCD:** `monitoring` is `Degraded` because of this pod. 

### Step 9.4: Failed `sflogs-bucket-policy` Jobs (Benign)

- **Commands:**

```bash
kubectl -n logging logs sflogs-bucket-policy-rgw-user-script-job-cxsbn --tail=30
kubectl -n logging get jobs
kubectl -n logging get pods | grep sflogs
```

- **Result:** Failed pods logged `ERROR: S3 error: 404 (NoSuchBucket)`. The parent Job `sflogs-bucket-policy-rgw-user-script-job` shows `Complete 1/1`, and pod `...-fx9jp` is `Completed`.
- **Conclusion:** Early attempts ran before the Ceph RGW bucket existed, and a later retry succeeded. No action needed.

### Step 9.5: Ingress & VirtualServices

- **Commands:**

```bash
kubectl -n istio-system get pods,svc
kubectl get ingress,virtualservice -A
kubectl get svc -n istio-system istio-ingressgateway -o wide
```

- **Result:**
    - `istio-ingressgateway` pods (x2) and `istiod` are `Running`. The `istio-ingressgateway` service is a `LoadBalancer` with external IPs `192.168.6.221,192.168.6.245` on ports `80` and `443`.
    - VirtualServices (gateway `uipath/main-gateway`) cover these hosts:
        - `autosuite.lab.local`: portal, identity, orchestrator, authorization, license, location, messagebus, resource catalog, robotube, webhook
        - `alm.autosuite.lab.local`: ArgoCD
        - `monitoring.autosuite.lab.local`: Grafana, Alertmanager, Prometheus, Dex, OAuth2 proxy
        - `objectstore.autosuite.lab.local`: Ceph object store

## 10. Client Access Setup & First Login 

### Step 10.1: Export the Suite CA Certificate (`as-master`)

- **Command:**

```bash
kubectl get secrets/istio-ingressgateway-certs -n istio-system -o "jsonpath={.data['ca\.crt']}" | base64 --decode > /root/autosuite-ca.crt
ls -la /root/autosuite-ca.crt
```

- **Result:** `/root/autosuite-ca.crt` created (1314 bytes, Dec 2 17:08).

### Step 10.2: Add Hosts Entry on the Windows Client

- **What was done:** Opened Notepad as Administrator, opened `C:\Windows\System32\drivers\etc\hosts`, and added:

```text
192.168.6.245 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local objectstore.autosuite.lab.local
```

- **Verification:** `ping autosuite.lab.local` returns `192.168.6.245`.

### Step 10.3: Import the CA Certificate (PowerShell as Administrator)

- **Commands:**

```powershell
New-Item -ItemType Directory -Force -Path C:\Temp | Out-Null
scp root@192.168.6.245:/root/autosuite-ca.crt C:\Temp\autosuite-ca.crt
Import-Certificate -FilePath C:\Temp\autosuite-ca.crt -CertStoreLocation Cert:\LocalMachine\Root
```

- **Result:** Certificate imported into `Trusted Root Certification Authorities`.
- **Note:** The "Not secure" warning in Brave stayed until the browser was fully closed and reopened. After that the warning disappeared.

## 11. Installation Evidence Screenshots

### Step 11.1: Installer Completion

![Installer completed successfully on attempt 2](screenshots/Screenshot%202026-12-02%20163613.png)

### Step 11.2: Application Status

![ArgoCD applications after installation](screenshots/Screenshot%202026-12-02%20164919.png)

![ArgoCD application status follow-up](screenshots/Screenshot%202026-12-02%20174858.png)

![ArgoCD application health check](screenshots/Screenshot%202026-12-02%20175025.png)

### Step 11.3: Cluster Health and Resources

![Both cluster nodes are Ready](screenshots/Screenshot%202026-12-02%20175004.png)

![Cluster pod resource usage](screenshots/Screenshot%202026-12-02%20175111.png)

### Step 11.4: Ingress and Service Access

![Istio ingress gateway pods and service](screenshots/Screenshot%202026-12-02%20174939.png)

![Host entries and configured virtual services](screenshots/Screenshot%202026-12-02%20175233.png)

### Step 11.5: Logging Job Retry Outcome

![The sflogs bucket-policy job completed after earlier failed attempts](screenshots/Screenshot%202026-12-02%20175136.png)

## 12. Pre-Upgrade Backups, Health Check & Staging (`2024.10.9` → `2.2510.3`)

### Step 12.1: Save Pre-Upgrade State, etcd Snapshot & Verify Health (2026-12-06)

- **What was done:**
    - Backed up `cluster_config.json`, node inventory, and pod list to `/backup/pre-upgrade-2024.10.9/`, backed up the external SQL Server `AutomationSuite_*` databases, and saved an on-demand RKE 2 `etcd` snapshot.
    - Verified both nodes were `Ready`, all 89 Ceph placement groups were `active+clean` (`HEALTH_WARN: 1 OSD(s) experiencing slow operations in BlueStore` is expected on HDDs), and ran the `2024.10.9` suite health check.
- **Commands:**

```bash
export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
export PATH="$PATH:/var/lib/rancher/rke2/bin"

mkdir -p /backup/pre-upgrade-2024.10.9
cp /opt/UiPathAutomationSuite/cluster_config.json /backup/pre-upgrade-2024.10.9/
kubectl get nodes -o wide > /backup/pre-upgrade-2024.10.9/nodes.txt
kubectl get pods -A > /backup/pre-upgrade-2024.10.9/pods.txt

/usr/bin/rke2 etcd-snapshot save --name pre-upgrade-2024-10-9
kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph status

cd /opt/UiPathAutomationSuite/2024.10.9/installer
./bin/uipathctl health check
```

- **Result:** Snapshot `pre-upgrade-2024-10-9-as-master-1796551737` saved; all 20 component health checks (`ARGOCD`, `CERT-MANAGER`, `CILIUM`, `ETCD`, `GATEKEEPER`, `GRAFANA`, `ISTIO`, `LOGGING`, `MAINTENANCE`, `NODE`, `NOTIFICATIONSERVICE`, `ORCHESTRATOR`, `PLATFORM`, `POD`, `RELOADER`, `REPLICAS`, `ROBOTUBE`, `ROOK-CEPH`, `SFCORE`, `WEBHOOK`) returned `✔ successful`.

### Step 12.2: Stage `2.2510.3` Installer on Both Nodes & Validate RPMs

- **What was done:**
       - Verified zip integrity with `unzip -tq` and extracted to `/opt/UiPathAutomationSuite/latest/installer` on both `as-master` and `as-worker` (leaving `/opt/UiPathAutomationSuite/2.2510.3` uncreated so `rke2 upgrade` could manage it).
    - Installed `ipcalc` and validated `2.2510.3` RPM prerequisites on both nodes.
- **Commands:**

```bash
unzip -tq /backup/installer-2.2510.3.zip

mkdir -p /opt/UiPathAutomationSuite/latest
unzip -q /backup/installer-2.2510.3.zip -d /opt/UiPathAutomationSuite/latest/installer
chmod -R 755 /opt/UiPathAutomationSuite/latest/installer
/opt/UiPathAutomationSuite/latest/installer/bin/uipathctl version

scp /backup/installer-2.2510.3.zip root@192.168.6.221:/tmp/as-installer.zip
ssh root@192.168.6.221 "unzip -tq /tmp/as-installer.zip && \
  mkdir -p /opt/UiPathAutomationSuite/latest && \
  unzip -q /tmp/as-installer.zip -d /opt/UiPathAutomationSuite/latest/installer && \
  chmod -R 755 /opt/UiPathAutomationSuite/latest/installer && \
  rm -f /tmp/as-installer.zip && \
  df -h /opt/UiPathAutomationSuite"

# Run on both as-master and as-worker:
dnf install -y ipcalc
cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl rke2 prereq create --only rpm
./bin/uipathctl rke2 prereq run --only rpm
```

### Step 12.3: Retrieve Live Applied Configuration (`manifest get-revision`)

- **What was done:** Exported the active cluster configuration using the installed `2024.10.9` `uipathctl` binary into `/opt/UiPathAutomationSuite/latest/installer/cluster_config.json` and verified SQL connection strings and enabled services (`platform` and `orchestrator` only — no products enabled or disabled during upgrade).
- **Commands:**

```bash
cd /opt/UiPathAutomationSuite/2024.10.9/installer
./bin/uipathctl manifest get-revision > /opt/UiPathAutomationSuite/latest/installer/cluster_config.json
jq . /opt/UiPathAutomationSuite/latest/installer/cluster_config.json | head -n 45
```

## 13. Upgrade Prerequisite Validation & Fixes (`2.2510.3`)

### Step 13.1: Infrastructure Prerequisite Check (`rke2 prereq run`)

- **Command:**

```bash
cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl rke2 prereq run cluster_config.json --versions versions/helm-charts.json
```

- **Result:** `Checks complete!` with **0 errors** and 1 benign warning (`LOGROTATE`).

### Step 13.2: Pre-Pull Check Images & Copy Over LAN (`as-master` → `as-worker`)

- **What was done:**
    - Initial `./bin/uipathctl prereq run` timed out waiting for `uipath-check/general-prereq-*` and `network-prereq-*` pods to pull `prereq-runner:2.2510.3` and `sf-k8-utils-rhel:2026.05.9` over the slow internet link.
    - Pulled `prereq-runner:2.2510.3`, `helm-installer:2.2510.3-1.36.0-12745402`, and `sf-k8-utils-rhel:2026.05.9` via `crictl` on `as-master`, then exported and imported them over the ~90 MB/s VMware LAN onto `as-worker` in seconds using `ctr` in the `k8s.io` namespace.
- **Commands:**

```bash
# Pre-pull on as-master
/var/lib/rancher/rke2/bin/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  pull registry.uipath.com/prereq-runner:2.2510.3
/var/lib/rancher/rke2/bin/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  pull registry.uipath.com/helm-installer:2.2510.3-1.36.0-12745402

# Copy sf-k8-utils-rhel (512 MB) and helm-installer (41 MB) over LAN to as-worker
for item in \
  "sf-k8-utils.tar registry.uipath.com/uipath/sf-k8-utils-rhel:2026.05.9" \
  "helm-installer.tar registry.uipath.com/helm-installer:2.2510.3-1.36.0-12745402"
do
  TAR=$(echo $item | awk '{print $1}')
  IMG=$(echo $item | awk '{print $2}')
  /var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io images export /backup/$TAR $IMG && \
  scp /backup/$TAR root@192.168.6.221:/tmp/$TAR && \
  ssh root@192.168.6.221 "/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io images import /tmp/$TAR && rm -f /tmp/$TAR" && \
  rm -f /backup/$TAR
done
```

### Step 13.3: Re-add `objectstore.autosuite.lab.local` to CoreDNS & Re-run `prereq run`

- **What was done:**
    - `prereq run` flagged `lookup objectstore.autosuite.lab.local on 10.43.0.10:53: no such host` because `kube-system/rke2-coredns-rke2-coredns` had reverted to listing only `autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local`.
    - Patched `ConfigMap/rke2-coredns-rke2-coredns` to include `objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local`, restarted CoreDNS, and re-ran `prereq run`.
- **Commands:**

```bash
kubectl get cm rke2-coredns-rke2-coredns -n kube-system -o yaml | \
  sed 's/monitoring.autosuite.lab.local/monitoring.autosuite.lab.local objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local/g' | \
  kubectl apply -f -

kubectl rollout restart deploy/rke2-coredns-rke2-coredns -n kube-system
kubectl rollout status deploy/rke2-coredns-rke2-coredns -n kube-system

cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl prereq run cluster_config.json --versions versions/helm-charts.json
```

- **Result:** Completed in 94 seconds. `CONNECTIVITY`, `DNS(OBJECTSTORE)`, `ORCHESTRATOR(CLASSIC_FOLDERS)`, and all 12 `SQL` checks passed (`2/2 nodes successful`). Only `as-master memory usage 97.17% > 80%` remained (expected while `2024.10.9` service pods were still running prior to maintenance mode).

## 14. Maintenance Mode, Infrastructure Upgrade & Unattended `manifest apply`

### Step 14.1: Enable Maintenance Mode & Execute `cluster pre-upgrade`

- **Commands:**

```bash
cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl snapshot schedule disable 2>/dev/null || true
./bin/uipathctl cluster maintenance enable
./bin/uipathctl cluster maintenance is-enabled
kubectl describe node as-master | grep -A 5 "Allocated resources:"
./bin/uipathctl cluster pre-upgrade cluster_config.json --versions-dir ./versions
```

- **Result:**
    - `Maintenance mode is enabled`; allocated memory requests on `as-master` dropped from `97%` down to **`49%`** (`6944994 Ki`).
    - `cluster pre-upgrade` completed in 24 seconds: `Pre upgrade completion checkpoint configMap created successfully`.

### Step 14.2: Infrastructure Upgrade (`uipathctl rke 2 upgrade`) & `uipathcore` Pre-Pull

- **What was done:**
    - First `./bin/uipathctl rke 2 upgrade` failed its 50-second prehook wait on `kube-system/upgrade-server-deployment` while pulling `registry.uipath.com/uipath/uipathcore:2.2510.3` (221 MB).
    - Finished pulling `uipathcore:2.2510.3` via `crictl` on `as-master`, copied/imported it over LAN to `as-worker` (`111 MB/s` in 1 second), verified `upgrade-server-deployment` was `1/1 Running`, and re-ran `rke 2 upgrade`.
- **Commands:**

```bash
/var/lib/rancher/rke 2/bin/crictl --runtime-endpoint unix:///run/k 3 s/containerd/containerd.sock \
  pull registry.uipath.com/uipath/uipathcore:2.2510.3 && \
/var/lib/rancher/rke 2/bin/ctr -a /run/k 3 s/containerd/containerd.sock -n k 8 s.io \
  images export /backup/uipathcore.tar registry.uipath.com/uipath/uipathcore:2.2510.3 && \
scp /backup/uipathcore.tar root@192.168.6.221 :/tmp/uipathcore.tar && \
ssh root@192.168.6.221 "/var/lib/rancher/rke 2/bin/ctr -a /run/k 3 s/containerd/containerd.sock -n k 8 s.io \
  images import /tmp/uipathcore.tar && rm -f /tmp/uipathcore.tar" && \
rm -f /backup/uipathcore.tar

cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl rke 2 upgrade cluster_config.json --versions versions/helm-charts.json
```

- **Result:** Completed in ~10 minutes (`Infra upgrade posthook tasks completed successfully`). During control-plane upgrade, `127.0.0.1:6443` briefly logged `connection refused. Retrying...` while `rke 2-server` restarted, then recovered automatically. Confirmed both `as-master` and `as-worker` were `Ready` and CoreDNS retained `objectstore.autosuite.lab.local`.

### Step 14.3: Unattended `manifest apply` to `2.2510.3` (`/root/overnight_upgrade_22510.sh`)

- **What was done:** Created `/root/overnight_upgrade_22510.sh` with `flock` locking, timestamped logging, and automatic retries (`--timeout 168 h 0 m 0 s --component-timeout 6 h 0 m 0 s`), and launched it inside the `upgrade` `tmux` session on `as-master`.
- **Commands:**

```bash
cat > /root/overnight_upgrade_22510.sh <<'SCRIPT'
#!/bin/bash
INSTALLER="/opt/UiPathAutomationSuite/latest/installer"
CONFIG="$INSTALLER/cluster_config.json"
RETRY_DELAY=300
export KUBECONFIG=/etc/rancher/rke 2/rke 2.yaml
export PATH="$PATH:/var/lib/rancher/rke 2/bin"

exec 9>/var/lock/uipath-upgrade.lock
flock -n 9 || { echo "Upgrade script is already running."; exit 1; }

LOG="/root/overnight_upgrade_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -ia "$LOG") 2>&1
trap 'echo "[$(date)] Stopped by user."; exit 130' INT TERM

cd "$INSTALLER" || exit 1

attempt=1
while true; do
  echo "[$(date)] ===== manifest apply (2.2510.3), attempt $attempt ====="
  ./bin/uipathctl manifest apply "$CONFIG" \
    --versions versions/helm-charts.json \
    --timeout 168 h 0 m 0 s \
    --component-timeout 6 h 0 m 0 s && break
  echo "[$(date)] manifest apply attempt $attempt failed. Non-running pods:"
  kubectl get pods -A --no-headers | grep -vE 'Running|Completed'
  attempt=$((attempt + 1))
  sleep "$RETRY_DELAY"
done

echo "[$(date)] ✅ UPGRADE TO 2.2510.3 SUCCEEDED on attempt $attempt"
SCRIPT

chmod +x /root/overnight_upgrade_22510.sh
/root/overnight_upgrade_22510.sh
```

- **Result:** Completed cleanly on the first attempt in ~3.5 hours:
  `[Sun Dec 6 04:19:34 PM EET 2026] ✅ UPGRADE TO 2.2510.3 SUCCEEDED on attempt 1`.

## 15. Post-Upgrade Operations & Stabilization (2026-12-07)

### Step 15.1: Disable Maintenance Mode

- **Command:**

```bash
cd /opt/UiPathAutomationSuite/latest/installer
./bin/uipathctl cluster maintenance disable
```

- **Result:** `Successfully disabled maintenance mode` (un-suspending CronJobs and removing maintenance replica annotations, as required in `2.2510.x`).

### Step 15.2: Tune Prometheus Memory Request & Recover Stale RKE 2 Shims

- **What was done:**
    - Post-upgrade `health check` passed 20/21 checks, with only `monitoring` `Degraded` because `prometheus-monitoring-kube-prometheus-prometheus-0` (`requests.memory: 1200 Mi`) remained `Pending` on the 16 GB nodes (~900–1000 Mi unreserved).
    - Backed up `Application/monitoring` in `argocd` to `/backup/monitoring-app-backup.yaml` and lowered `prometheusSpec.resources.requests.memory` from `1200 Mi` to `512 Mi` (leaving `limits.memory: 3200 Mi` unchanged) so ArgoCD synced the lower reservation cleanly.
    - When Prometheus started WAL replay on HDD, disk I/O contention caused `rke 2-server` to restart and enter a startup loop (`failed to reconcile with local datastore: context deadline exceeded`) due to orphaned `containerd-shim` processes holding `etcd` port `2379`.
    - Cleared the orphaned shims cleanly with `/usr/bin/rke 2-killall.sh` and restarted `rke 2-server`:

```bash
kubectl get application monitoring -n argocd -o yaml > /backup/monitoring-app-backup.yaml
sed 's/memory: 1200 Mi/memory: 512 Mi/g' /backup/monitoring-app-backup.yaml | kubectl replace -f -

systemctl stop rke 2-server
/usr/bin/rke 2-killall.sh
systemctl start rke 2-server
systemctl is-active rke 2-server
```

- **Result:** `rke 2-server` came up `active` and both `as-master` and `as-worker` returned to `Ready`.

Services scheduled cleanly and reached `Running` / `Healthy`.

### Step 15.4: Final Verification

- **What was verified:** The cluster health check showed both nodes `Ready` and all listed services `Synced` / `Healthy`. The installer validation completed all displayed checks successfully. Grafana opened, Prometheus returned a successful API test, and the Kubernetes API server and compute-resource dashboards displayed data. SSMS confirmed the SQL setup completed successfully, and the UiPath Host portal showed version `2.2510.3`.
- **Screenshots:**

![Cluster health check: nodes ready and services healthy](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-9bf0f9bb7cd529deb5b78f76fc7a0842970c8e7c485ca557c486a4c9fae1526e.png?1796633153803)

![Installer validation completed successfully](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-d8d31a9d18c08df88f809045e14168c5f249a0a456374124c9bf40ce7626a3f9.png?1796633153892)

![Grafana home page](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-815434a46ac81b83899cee8580eb7970bcb73e7026e4d3edb4d55a330888d2a4.jpg?1796633153952)

![Prometheus data source test succeeded](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-a2c4195c2775ee6038b20e1f0f23705b1d3d80f0431c44b8ce2f2e39909557eb.jpg?1796633153986)

![SQL Server setup query completed successfully](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-45c9876c8267d8dc84541bff057204e41d1953d5790e0da63b3f04d899f6faee.jpg?1796633154026)

![UiPath Host portal showing version 2.2510.3](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-0b60c05b81f9d4a7b327a60543886c745b9f9ddaa0e7180f6db2eef95c4dea38.jpg?1796633154063)

![UiPath Host portal overview](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-1ca99f7459738411f89a3a22774fb75911b4aa83fcf124373cee020d983eea6e.jpg?1796633154096)

![Kubernetes API server dashboard](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-b60e056e1700a8565dacc87cf855eecab95bddb9ab2b143ce9a681d4decdaae8.jpg?1796633154131)

![Kubernetes compute resources dashboard](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-9138a0daccdb3b1b74c3f99b650d5d87d6bacd435736ec287c469bc28bb4917b.jpg?1796633154163)

![Grafana data sources configured](app://8d25d439a2a55590ec9bc2f6cd480d52ba06/C:/Users/rawan/OneDrive/Documents/Obsidian%20Vault/copilot/copilot-conversations/attachments/copilot-image-d557858df9b48d347569e3395e288204defd2beaa56e43901a7d5e01a43090e9.jpg?1796633154187)