A quick reference of every issue encountered during our 2-node RHEL 9.4 lab deployment (`as-master` + `as-worker` + external SQL Server) 

---

## 1. `yum` / `dnf` Fails with No Repositories (`tmux: command not found`)

**Error:**

```text
There are no enabled repositories in "/etc/yum.repos.d"
bash: tmux: command not found
```

**Why:** The RHEL 9.4 VM was not registered with Red Hat Subscription Management (RHSM), so BaseOS and AppStream repositories were unavailable and packages like `tmux` could not be installed.

**Fix:** Register the RHEL VM to RHSM so repositories are enabled, then install `tmux`:

```bash
subscription-manager register
dnf install -y tmux
```

---

## 2. `firewalld` Comes Back Active After Reboot

**Error:**

```text
[FAIL] firewalld is active
```

**Why:** Running only `systemctl disable --now firewalld` is not always enough — `firewalld` can still be started on boot via D-Bus activation by another service.

**Fix:** Stop, disable, and **mask** `firewalld` so nothing can start it:

```bash
systemctl disable --now firewalld
systemctl mask firewalld
```

---

## 3. Node Hostname Resolves to IPv 6 (`fe80::...`) Instead of IPv 4

**Error:**

```text
Resolves as-master -> fe80::250:56ff:feb7:9873
```

**Why:** The node's own hostname (`as-master`) was not explicitly listed on its IPv 4 line in `/etc/hosts`, causing resolution to fall back to the interface's IPv 6 link-local address.

**Fix:** Put the node's hostname explicitly on its IPv 4 line in `/etc/hosts`:

```text
192.168.6.245 as-master as-srv-01 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local
```

---

## 4. Preflight / Disk Checks Require `rotational = 0`, but the Lab Disks Are HDDs

**Error / Symptom:** The lab VMs sit on HDD-backed storage, so the SCSI disks (`sd[a-f]`) report `ROTA=1` (rotational). The preflight and disk checks for the cluster and etcd disks expect `rotational = 0`. (The exact failure text was not recorded.)

**Why:** Automation Suite / RKE 2 expects SSD-class disks (etcd in particular is latency-sensitive). A VM on HDD storage reports the disks as rotational unless the OS is told otherwise.

**Fix:** Present the disks as non-rotational with a udev rule on **both** `as-master` and `as-worker`, then reload the rules:

```bash
cat > /etc/udev/rules.d/60-nonrotational.rules <<'EOF'
ACTION=="add|change", KERNEL=="sd[a-f]", ATTR{queue/rotational}="0"
EOF
udevadm control --reload-rules && udevadm trigger
```

Verify:

```bash
lsblk -d -o NAME,ROTA
```



---

## 5. `sql.lab.local` Fails to Resolve on Linux Nodes

**Error / Symptom:** `getent hosts sql.lab.local` returns nothing or fails to resolve `sql.lab.local` to `192.168.6.231` on `as-master` / `as-worker` (or inside cluster pods).

**Why:** The lab does not rely on an internal DNS server zone for `sql.lab.local`, so any missing or mismatched entry in `/etc/hosts` prevents name resolution to the SQL Server VM (`192.168.6.231`).

**Fix:** Add `sql.lab.local` and its short hostname to `/etc/hosts` on both `as-master` and `as-worker`:

```text
192.168.6.231 sql.lab.local sql-01
```

Verify resolution:

```bash
getent hosts sql.lab.local
```

---

## 6. `missing groups or modules: container-tools` During Phase 3

**Error:**

```text
Error: Problems in request:
missing groups or modules: container-tools
```

**Why:** On RHEL 9.4, `container-tools` is not packaged as a module/group the same way it was on RHEL 8.

**Fix:** No action needed — this message is harmless and expected on RHEL 9.4. The installer automatically falls back to installing/upgrading `conmon` and continues. Just verify that all prerequisite packages at the end of the output show `✅`.

---

## 7. `configureUiPathDisks.sh` Not Found Right After Configuring Cluster Disk

**Error:**

```text
script does not exist at the specified path: /opt/UiPathAutomationSuite/2024.10.9/installer/configureUiPathDisks.sh
Error: script does not exist at the specified path: /opt/UiPathAutomationSuite/2024.10.9/installer/configureUiPathDisks.sh
```

**Why:** The installer was extracted into `/opt/UiPathAutomationSuite/2024.10.9/installer/` _before_ running `--cluster-disk-name`. When `--cluster-disk-name` succeeded, it formatted `uipathvg-installerlv` and mounted it **over** `/opt/UiPathAutomationSuite`, hiding all previously extracted files underneath the new empty mount. Because the terminal's current working directory was still sitting on the old hidden directory, `./bin/uipathctl` ran, but its absolute path check for `configureUiPathDisks.sh` saw the new empty mount.

**Fix:**

1. Leave the old hidden directory:
    
    ```bash
    cd /root
    ```
    
2. Extract (or move) the installer files into the newly mounted `/opt/UiPathAutomationSuite/2024.10.9/installer/` directory.
3. `cd /opt/UiPathAutomationSuite/2024.10.9/installer` and run the remaining disk commands (`--etcd-disk-name`, `--volume`, `--ceph-raw-disk-name`).

---

## 8. Worker Node Missing Installer Files or Cluster Disk Mount After Disk Setup

**Error / Symptom:** Running installer or disk commands on `as-worker` fails because `/opt/UiPathAutomationSuite/2024.10.9/installer/` is empty or `/opt/UiPathAutomationSuite` is not mounted on the worker's dedicated cluster disk.

**Why:** On a worker/agent node, `/opt/UiPathAutomationSuite` must be configured on its dedicated cluster disk (`uipathctl rke2 disk --cluster-disk-name <worker-disk>`) and populated with the installer files after the new LVM volume is mounted over `/opt/UiPathAutomationSuite` (unlike the master node, worker nodes do not need etcd, data, or Ceph raw disks).

**Fix:**

1. Configure the cluster disk on `as-worker`:
    
    ```bash
    ./bin/uipathctl rke2 disk --cluster-disk-name /dev/sdb
    ```
    
2. Leave any stale working directory (`cd /root`), ensure `/opt/UiPathAutomationSuite/2024.10.9/installer/` is populated inside the newly mounted filesystem, and verify mounts with `lsblk` and `df -h /opt/UiPathAutomationSuite`.

---

## 9. `cluster_config.json` Unintended Services Enabled

**Error / Issue:**

- `action_center` and `dataservice` were left set to `"enabled": true` instead of `false`.

**Why:** Leaving `action_center` and `dataservice` enabled creates extra SQL databases and consumes additional RAM/disk on a constrained 100 GB SQL VM.

**Fix:**

1. Set `"action_center": { "enabled": false }` and `"dataservice": { "enabled": false }` (only `platform` and `orchestrator` enabled).
2. Validate JSON before copying to the worker:
    
    ```bash
    jq . /opt/UiPathAutomationSuite/cluster_config.json
    ```
    

---

## 10. `CephBackup_Disk_Validation` Fails — `'/backup' is not mounted`

**Error:**

```text
❌ [RKE2_DISK]
   ❌ [CephBackup_Disk_Validation] '/backup' is not mounted for ceph backup
Error: failures in checks, check output for more details
```

**Why:** `/dev/sdf` (512 G backup disk) had been left raw for post-install configuration, but `uipathctl rke2 prereq run` requires `/backup` to already be formatted and mounted before Phase 7.

**Fix:** Verify `/dev/sdf` with `lsblk`, format it as `xfs`, mount it to `/backup`, and persist it in `/etc/fstab` by UUID:

```bash
lsblk /dev/sdf
mkfs.xfs /dev/sdf
mkdir -p /backup
mount /dev/sdf /backup
SDF_UUID=$(blkid -s UUID -o value /dev/sdf)
echo "UUID=${SDF_UUID}  /backup  xfs  defaults  0  2" >> /etc/fstab
mount -afv | grep backup && df -h /backup
```

Re-run `uipathctl rke2 prereq run` — it will pass with 0 failures.

---

## 11. `uipathctl rke2 install` Appears Stuck on `Trying to start the rke2 service...1/30`

**Error / Symptom:**

```text
[INFO] Trying to start the rke2 service...1/30
```

(Stays on `1/30` for 10–30 minutes with no new output.)

**Why:** `systemctl start rke2-server` blocks until RKE 2 finishes pulling its core Kubernetes images and starting `etcd` and `kube-apiserver`. On HDDs with a 1–3 Mbps link, attempt `1/30` legitimately takes 15–30 minutes.

**Fix:** Do **not** `Ctrl+C`. Open a second SSH tab (or new `tmux` window) and verify active progress:

```bash
journalctl -u rke2-server -f
```

As long as you see image pulls or startup logs (and network download activity), leave it alone until it completes.

---

## 12. `system-upgrade-controller` Helm Job Times Out Every 15 Minutes

**Error:**

```text
Failed to install helm component system-upgrade-controller: error while waiting for job uipath-installer/install-system-upgrade-controller-n2765 to reach status [COMPLETED]: timed out waiting for the condition
```

Checking events (`kubectl get events -n uipath-installer`) shows the pod stuck in `ContainerCreating` while pulling `registry.uipath.com/helm-installer:2024.10.9-1.36.0-12539591`.

**Why:** Over a slow internet connection, downloading the `helm-installer` image took longer than the Helm job's 15-minute timeout, causing the installer to kill the job and retry in a loop.

**Fix:** Do **not** `Ctrl+C` the installer. In a separate terminal, manually pre-pull the image into RKE 2's containerd cache so the next automatic retry finds it cached and succeeds immediately:

```bash
export PATH=$PATH:/var/lib/rancher/rke2/bin
crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  pull registry.uipath.com/helm-installer:2024.10.9-1.36.0-12539591
```

---

## 13. `crictl pull` Fails with `no such file or directory`

**Error:**

```text
FATA[0000] validate service connection: validate CRI v1 image API for endpoint "unix:///var/run/cri-dockerd.sock": rpc error: code = Unavailable desc = connection error: desc = "transport: Error while dialing: dial unix /var/run/cri-dockerd.sock: connect: no such file or directory"
```

**Why:** `crictl` tries standard `/run/containerd/containerd.sock`, `/run/crio/crio.sock`, and `/var/run/cri-dockerd.sock` by default, whereas RKE 2 uses its own containerd socket at `/run/k3s/containerd/containerd.sock`.

**Fix:** Pass `--runtime-endpoint` explicitly or export `CONTAINER_RUNTIME_ENDPOINT`:

```bash
export CONTAINER_RUNTIME_ENDPOINT=unix:///run/k3s/containerd/containerd.sock
crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock pull <image>
```

---

## 14. Worker Node Join Fails with `At least one installer checks needs to be executed`

**Error:**

```text
[INFO]: At least one installer checks needs to be executed.
Error: failed to run the command: exit status 1
```

**Why:** Running `uipathctl rke2 install ... -j agent` without `-k` sets the join role (`agent`) but does not tell the installer to execute the Kubernetes installation step.

**Fix:** Pass **both** `-k` and `-j agent`:

```bash
./bin/uipathctl rke2 install \
  -i /opt/UiPathAutomationSuite/cluster_config.json \
  -o ./output.json \
  -k \
  -j agent \
  --accept-license-agreement
```

---

## 15. `uipathctl prereq create` Fails at `CONNECT` with `TCP Provider, error: 35`

> **Check #16 first:** in our run, the cause of this error was pod DNS resolution.

**Error:**

```json
{
  "name": "CONNECT",
  "description": "Failed to connect SQL client to DB AutomationSuite_Orchestrator: A network-related or instance-specific error occurred while establishing a connection to SQL Server. The server was not found or was not accessible. Verify that the instance name is correct and that SQL Server is configured to allow remote connections. (provider: TCP Provider, error: 35 - An internal exception was caught)",
  "status": "failed"
}
```

(Same `error: 35` for `AutomationSuite_Platform`, even though `EXECUTE_NATIVE` passed and TCP `1433` connectivity from a pod on `as-worker` returns `TCP_OK`.)

**Why:** Even when TCP port `1433` is reachable from the worker pod to `192.168.6.231`, the SQL client inside the prerequisite job can fail during the SQL/TLS connection handshake if SQL Server is not running in Mixed Mode (SQL Server and Windows Authentication mode), if `uipath_admin` is disabled or lacks `sysadmin` privileges, or if RHEL 9 cryptographic policy / SQL TLS settings reject the handshake.

**Fix:**

1. In SQL Server Management Studio (SSMS) on `sql.lab.local`, set server authentication to **SQL Server and Windows Authentication mode** (restart `MSSQLSERVER` if changed), and ensure `uipath_admin` is enabled with `sysadmin`:
    
    ```sql
    ALTER LOGIN [uipath_admin] ENABLE;
    ALTER SERVER ROLE [sysadmin] ADD MEMBER [uipath_admin];
    ```
    
2. Ensure RHEL crypto policy is set to `LEGACY` on both nodes (`as-master` and `as-worker`):
    
    ```bash
    update-crypto-policies --set LEGACY
    update-crypto-policies --show
    ```
    
3. Clean up old jobs in `uipath-check` if needed and re-run `uipathctl prereq create` or proceed with the installation command inside `tmux` while monitoring logs.

---

## 16. Pods Cannot Resolve `sql.lab.local` (`NXDOMAIN`) — Actual Cause of SQL `error: 35` in Our Run

**Error / Symptom:** `prereq create` fails at `CONNECT` with `TCP Provider, error: 35`, although port `1433` is `OPEN` and `getent hosts sql.lab.local` works on `as-master`. A test pod shows:

```text
Server:         10.43.0.10
Address:        10.43.0.10:53

** server can't find sql.lab.local: NXDOMAIN
```

**Why:** Cluster pods resolve names through CoreDNS, not through the node's `/etc/hosts`. The lab has no DNS server that knows `sql.lab.local`, so the SQL client inside the prerequisite job could not find the server.

**Fix:**

1. Back up the CoreDNS ConfigMap and open it:
    
    ```bash
    kubectl -n kube-system get cm rke2-coredns-rke2-coredns -o yaml > /root/coredns-backup.yaml
    kubectl -n kube-system edit cm rke2-coredns-rke2-coredns
    ```
    
2. Add this block directly **above** the `forward . /etc/resolv.conf` line, at the same indentation:
    
    ```text
    hosts {
        192.168.6.231 sql.lab.local
        192.168.6.245 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local
        fallthrough
    }
    ```
    
3. Restart CoreDNS and test from a pod:
    
    ```bash
    kubectl -n kube-system rollout restart deploy rke2-coredns-rke2-coredns
    kubectl -n kube-system rollout status deploy rke2-coredns-rke2-coredns
    kubectl run dnstest --image=busybox:1.36 --restart=Never -- nslookup sql.lab.local
    sleep 15
    kubectl logs dnstest
    kubectl delete pod dnstest
    ```
    
4. Re-run `uipathctl prereq create`.

**Note:** This is a manual edit that RKE 2 restarts or upgrades could overwrite (it survived one `rke2-server` restart in our run). Check it with:

```bash
kubectl -n kube-system get cm rke2-coredns-rke2-coredns -o yaml | grep -A 5 'hosts {'
```

---

## 17. `prereq run` Aborts with `timed out waiting for the condition` (`general-prereq` Job)

**Error:**

```text
Error: cannot execute global checks: failed to execute commands: failed to setup pod: error while waiting for job uipath-check/general-prereq-hqtmq-vf222 to reach status [COMPLETED]: timed out waiting for the condition
```

**Why:** Image pulls over the slow link took longer than the check job's timeout. One 39 MB image (`certificate-trustor-rhel:2026.05.8`) took 1 m 37 s, and the next image was still pulling when the job gave up.

**Fix:**

1. Watch the pulls:
    
    ```bash
    kubectl get events -n uipath-check --sort-by=.lastTimestamp
    ```
    
2. Wait for the pending pull to show `Successfully pulled image`, then re-run `uipathctl prereq run`. Images already on a node are not downloaded again.
3. Do not use pre-pull scripts with hardcoded image tags unless the tags match this installer version.

---
## 18. `Capacity` Check Fails and `buffer-*` Pods Stay `Terminating`

**Error:**

```text
❌ [RESOURCE]
   ❌ [Capacity] Failed to schedule the pods: error while waiting for job uipath-check/buffer-20261201-110747-jfjdr to reach status [COMPLETED]: timed out waiting for the condition
```

**Why:** 14 `buffer-*` pods from the timed-out check stayed `Terminating` on `as-master` for 49 minutes and kept about 3.6 vCPU and 5.4 GiB of requests reserved. The stalled image pull on the same node (#18) is the likely trigger, but this was not confirmed.

**Fix:**

1. Confirm the leftover pods:
    
    ```bash
    kubectl describe node as-master | sed -n '/Non-terminated Pods/,/Allocated resources/p'
    kubectl get pods -n uipath-check -o wide
    ```
    
2. With no install command running, restart RKE 2 on the master:
    
    ```bash
    systemctl restart rke2-server
    ```
    
3. Verify both nodes are `Ready` and the namespace is empty, then re-run `uipathctl prereq run`:
    
    ```bash
    kubectl get nodes
    kubectl get pods -n uipath-check
    ```
    

---

## 20. `DNS(FQDN=OBJECTSTORE.<FQDN>)` Check Fails

**Error:**

```text
❌ [RESOLVE_SUBDOMAIN] Failed to resolve subdomain "objectstore.autosuite.lab.local": lookup objectstore.autosuite.lab.local on 8.8.8.8:53: no such host
```

**Why:** `/etc/hosts` on `as-master` listed only `autosuite`, `alm`, and `monitoring`. The `objectstore` lookup went to the public DNS server `8.8.8.8`, which does not know `lab.local`.

**Fix:** Add the remaining subdomains to `/etc/hosts` on both nodes:

```bash
grep -q 'objectstore.autosuite.lab.local' /etc/hosts || \
  echo '192.168.6.245 objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local' >> /etc/hosts
getent hosts objectstore.autosuite.lab.local
```

Also keep all of these names in the CoreDNS `hosts` block (#16) so pods can resolve them.

---

## 21. `rook-ceph` Namespace Is Empty After RKE 2 Install

**Error / Symptom:**

```text
No resources found in rook-ceph namespace.
```

**Why:** This is expected. Rook-Ceph is deployed during `uipathctl manifest apply`, not during `uipathctl rke 2 install`. A tutorial step that checks Ceph health before `manifest apply` is in the wrong place.

**Fix:** Continue to `prereq create` and `prereq run`. Check Ceph during or after `manifest apply`:

```bash
kubectl -n rook-ceph get pods
kubectl -n rook-ceph get cephcluster
```

The Ceph raw disk (`/dev/sde`) staying unmounted is also correct.

---

## 22. `sflogs-bucket-policy-rgw-user-script-job-*` Pods Show `Error` in `logging`

**Error / Symptom:** Five pods stay in `Error` in the `logging` namespace and appear in `kubectl get pods -A | grep -vE "Running|Completed"`:

```text
logging   sflogs-bucket-policy-rgw-user-script-job-cxsbn   0/1   Error   0   22h
```

Their log shows:

```text
[INFO]: Starting CEPH fluentD bucket configuration...
[INFO]: Creating fluentD Rados Gateway User...
secret/s3-store-secret unchanged
ERROR: S3 error: 404 (NoSuchBucket)
```

**Why:** The early attempts ran before the Ceph Rados Gateway bucket existed (Rook-Ceph is still being deployed during `manifest apply`). The Job retried, and a later attempt succeeded: the parent Job `sflogs-bucket-policy-rgw-user-script-job` shows `Complete 1/1` and pod `...-fx9jp` is `Completed`.

**Fix:** No action needed. Confirm that one attempt completed:

```bash
kubectl -n logging get jobs
kubectl -n logging get pods | grep sflogs
```

**Note:** Do not delete the parent Job. If it shows `Complete`, the `Error` pods are only leftover failed attempts. Deleting failed jobs here returned `No resources found` and removed nothing.

---

## 23. Installer Logs `connection refused` to the Kube API Server (`127.0.0.1:6443`)

**Error / Symptom:** During `manifest apply`, the installer log (`/root/overnight_install_<date>.log`) repeated these lines between about 15:37 and 15:40 on 2026-12-02, for the `webhook`, `notificationservice`, `orchestrator`, `platform` and `auth` applications:

```text
level=warning msg="TCP error while requesting KubeAPI-server at URL https://127.0.0.1:6443/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/webhook. Error: dial tcp 127.0.0.1:6443: connect: connection refused. Retrying..."
```

**Why:** The `kube-apiserver` on `as-master` was restarting (`kube-apiserver-as-master` showed 2 restarts, `etcd-as-master` 1 restart). The likely cause is slow disk I/O on the HDD-backed VMs and a heavily loaded `as-master` (see #4 and #24), but this was not verified.

**Fix:** No action needed. The installer retried and continued once the API server came back. Do **not** `Ctrl+C`. Verify:

```bash
kubectl get nodes
kubectl -n kube-system get pods | grep -E "kube-apiserver|etcd"
tail -n 10 /root/overnight_install_*.log
```

---

## 24. `robotube` and `authorization-service-dbmigrator` Stay `Pending` — `Insufficient memory`

**Error:**

```text
Warning  FailedScheduling  default-scheduler  0/2 nodes are available: 2 Insufficient memory. no new claims to deallocate, preemption: 0/2 nodes are available: 2 No preemption victims found for incoming pod.
```

(Early events also showed `1 Insufficient cpu`. Both pods had `Node: <none>`.)

|Node|CPU requests|Memory requests|
|---|---|---|
| `as-master` |6299 m (85%)|98%|
| `as-worker` |5365 m (72%)|99%|

**Why:** The scheduler places pods by resource **requests**, not by actual usage. With the full suite installed (Istio, Prometheus, logging, Ceph, Platform, Orchestrator), the requests on both 16 GiB nodes added up to almost all of the memory, so any new pod or Job stayed `Pending`. Actual usage was lower than the requests (for example `orchestrator` used about 535 Mi against a request of about 1.2 GiB).

**Fix:**

1. Confirm the cause with one `describe` per pod (printing two pods in one command with `grep "^Events:"` shows nothing):
    
    ```bash
    kubectl -n uipath describe pod robotube-7bbcddd69d-j44b7 | grep -A 20 "^Events:"
    kubectl -n uipath describe pod authorization-service-dbmigrator-ln7r2 | grep -A 20 "^Events:"
    kubectl describe nodes | grep -A 8 "Allocated resources"
    ```
    
2. See who holds the memory:
    
    ```bash
    kubectl -n uipath get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,STATUS:.status.phase,CONTAINERS:.spec.containers[*].name,MEM_REQ:.spec.containers[*].resources.requests.memory
    ```
    

- **Permanent fix:** raise the RAM of both nodes (24–32 GiB each), or reduce the enabled products.

---

## 25. `prometheus-0` Stays `Pending` — `monitoring` Application `Degraded`

**Error / Symptom:**

```text
monitoring   prometheus-monitoring-kube-prometheus-prometheus-0   0/3   Pending   0   62m

Warning  FailedScheduling  default-scheduler  0/2 nodes are available: 1 Insufficient memory, 1 node(s) didn't match PersistentVolume's node affinity. no new claims to deallocate, preemption: 0/2 nodes are available: 1 No preemption victims found for incoming pod, 1 Preemption is not helpful for scheduling.
```

ArgoCD shows `monitoring   Synced   Degraded`.

**Why:** The Prometheus volume (`prometheus-pv-as-master`, 15 Gi) has node affinity `kubernetes.io/hostname = as-master`, so the pod can only run on `as-master` even though `as-worker` has free memory. Prometheus requests `cpu: 1` and `memory: 1200Mi` (`config-reloader` and `thanos-sidecar` request nothing), and `as-master` had less unreserved memory than that (94% of its memory requested).

**Fix:**

1. Confirm the node and the request:
    
    ```bash
    kubectl -n monitoring get pvc | grep prometheus
    kubectl get pv prometheus-pv-as-master -o jsonpath='{.spec.nodeAffinity}{"\n"}'
    kubectl -n monitoring get pod prometheus-monitoring-kube-prometheus-prometheus-0 -o jsonpath='{range .spec.containers[*]}{.name}{"\t"}{.resources.requests}{"\n"}{end}'
    ```
    
2. Free memory requests on `as-master`, for example by moving a stateless pod to `as-worker` (it had about 2.5 GiB of requests free). **Proposed, not confirmed as executed:**
    
    ```bash
    kubectl cordon as-master
    kubectl -n uipath delete pod identity-service-api-7975bbcbfc-2n75m
    kubectl -n uipath get pods -o wide | grep identity-service-api
    kubectl uncordon as-master
    kubectl -n monitoring get pods | grep prometheus
    ```
    
    `identity-service-api` restarts briefly, so login to the Suite is interrupted. Do not forget `uncordon`.
3. **Permanent fix:** raise the RAM of both nodes (see #24).

**Note:** Keep gatekeeper at 0 replicas until this is solved. Restoring it needs about 512 Mi of requests and can bring the `Pending` back.

---

## 28. Windows Client Cannot Open the Suite, or Browser Shows `Not secure`

**Error / Symptom:**

- The browser cannot resolve `autosuite.lab.local` (`DNS_PROBE_FINISHED_NXDOMAIN`).
- After importing the CA, Brave still shows `Not secure` for `https://autosuite.lab.local`.

**Why:** The lab has no DNS server, so the Windows client needs its own `hosts` entry. The Suite certificate is signed by the Suite's own CA, which Windows does not trust until it is imported. A browser that was already open does not read the new certificate store.

**Fix:**

1. On `as-master`, export the CA certificate:
    
    ```bash
    kubectl get secrets/istio-ingressgateway-certs -n istio-system -o "jsonpath={.data['ca\.crt']}" | base64 --decode > /root/autosuite-ca.crt
    ```
    
2. On the Windows client, open Notepad as Administrator, open `C:\Windows\System32\drivers\etc\hosts`, and add:
    
    ```text
    192.168.6.245 autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local objectstore.autosuite.lab.local
    ```
    
3. In PowerShell as Administrator, copy and import the certificate:
    
    ```powershell
    New-Item -ItemType Directory -Force -Path C:\Temp | Out-Null
    scp root@192.168.6.245:/root/autosuite-ca.crt C:\Temp\autosuite-ca.crt
    Import-Certificate -FilePath C:\Temp\autosuite-ca.crt -CertStoreLocation Cert:\LocalMachine\Root
    ```
    
4. Close the browser completely and open it again. In our run the warning disappeared after this.

**Note:** The self-signed certificates the installer generates are valid for 90 days only. Record the expiry date and replace them before then.

---
## 30. Harmless Warnings That Can Be Safely Ignored

**Messages seen during Phase 6 & Phase 7:**

- `prereq run` warnings:
    - `UDP 8472` on both nodes (Flannel VXLAN is not listening until RKE 2 is installed).
    - `PRIVATE_CERTIFICATE` for `registry.uipath.com` (public registry with a trusted cert; no private CA needed).
    - `AuditdService` (`backlog_wait_time=0` is configured automatically by the installer).
    - `LOGROTATE` monthly/weekly warning (negligible for a lab with `/var/log` at ~10%).
- `journalctl -u rke2-server`:
    - `image "index.docker.io/rancher/rke2-runtime:v1.36.0-rke2r1": not found` (harmless background image import warning; cluster services run normally).
- `kubectl get events -n uipath-installer`:
    - `FailedToRetrieveImagePullSecret (uipathpullsecret)` (harmless when pulling public `registry.uipath.com` images).

**Messages seen during disk setup, Phase 8, and terminal use:**

- `Physical volume '/dev/sdd' is already in volume group 'uipathdatavg'` when the data disk command meets an already configured disk (confirm the four `/datadisk/*` mounts with `lsblk`).
- `Cannot get live manifest: [... secrets "helm-credentials" not found ...]` (Argo CD is not installed until `manifest apply`).
- `network-policy-...-curl-pod...` jobs reaching `FAILED` with `BackoffLimitExceeded` (the `NETWORK-POLICIES` check still reported successful).
- `Waited for ... due to client-side throttling, not priority and fairness`.
- `ctr`: `DEPRECATION: The configs property of [plugins."io.containerd.grpc.v1.cri".registry] is deprecated`.


**Fix:** No action needed — proceed as normal.

---
## 31. Upgrade `prereq run` Times Out Pulling `2.2510.3` Check Images (and Hits TCP Reset on Worker)

**Error:**

```text
Error: cannot execute global checks: failed to execute commands: failed to execute prereq on node : failed to setup pod: error while waiting for job uipath-check/general-prereq-4w9fs-mfs6c to reach status [COMPLETED]: timed out waiting for the condition
```

On the next run, `network-prereq-6n9x8-echo-pod` on `as-worker` also reset mid-pull after ~17 minutes (`read: connection reset by peer`) and timed out.

**Why:** `2.2510.3` introduces new check image tags (`prereq-runner:2.2510.3`, `helm-installer:2.2510.3-1.36.0-12745402`, `sf-k8-utils-rhel:2026.05.9`). 

**Fix:** Pull each image **once** on `as-master` via `crictl`, then copy it over the ~90 MB/s local VMware LAN to `as-worker` using `ctr` in the `k8s.io` namespace (~5–15 seconds instead of downloading twice over the internet):

```bash
# 1. Pull once on as-master
/var/lib/rancher/rke2/bin/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  pull registry.uipath.com/uipath/sf-k8-utils-rhel:2026.05.9

# 2. Export from master -> copy over LAN -> import into worker's k8s.io namespace
/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io \
  images export /backup/sf-k8-utils.tar registry.uipath.com/uipath/sf-k8-utils-rhel:2026.05.9 && \
scp /backup/sf-k8-utils.tar root@192.168.6.221:/tmp/sf-k8-utils.tar && \
ssh root@192.168.6.221 "/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io \
  images import /tmp/sf-k8-utils.tar && rm -f /tmp/sf-k8-utils.tar" && \
rm -f /backup/sf-k8-utils.tar
```

---

## 33. CoreDNS Loses `objectstore.autosuite.lab.local` Before Upgrade (`10.43.0.10:53: no such host`)

**Error:**

```text
❌ [DNS(FQDN=OBJECTSTORE.<FQDN>)]
   ✔ [VALIDATE_FQDN] FQDN is valid
   ✔ [RESOLVE_TOP_DOMAIN] Resolved autosuite.lab.local to [{192.168.6.245 }]
   ❌ [RESOLVE_SUBDOMAIN] Failed to resolve subdomain "objectstore.autosuite.lab.local": lookup objectstore.autosuite.lab.local on 10.43.0.10:53: no such host
```

**Why:** Although `/etc/hosts` on both Linux nodes still contained `objectstore.autosuite.lab.local`, Helm reconciliation of `rke2-coredns` had reset the `hosts` block in `kube-system/rke2-coredns-rke2-coredns` to only `autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local`.

**Fix:** Patch `ConfigMap/rke2-coredns-rke2-coredns` to append the missing subdomains and restart CoreDNS:

```bash
kubectl get cm rke2-coredns-rke2-coredns -n kube-system -o yaml | \
  sed 's/monitoring.autosuite.lab.local/monitoring.autosuite.lab.local objectstore.autosuite.lab.local registry.autosuite.lab.local insights.autosuite.lab.local/g' | \
  kubectl apply -f -

kubectl rollout restart deploy/rke2-coredns-rke2-coredns -n kube-system
kubectl rollout status deploy/rke2-coredns-rke2-coredns -n kube-system
```

---

## 34. Upgrade `prereq run` Fails `MEMORY_USAGE` on `as-master` (`97.17% > 80%`) Prior to Maintenance Mode

**Error:**

```text
❌ [NODE(CPU >= 8, RAM >= 16G)]
   ❌ [MEMORY_USAGE] Node as-master has memory usage 97.17% > 80%
```

**Why:** `uipathctl prereq run` evaluates Kubernetes pod memory **requests** (`Allocated resources / Allocatable`) *before* the cluster is placed into maintenance mode. On 16 GB lab VMs with live `2024.10.9` Platform + Orchestrator pods running, memory requests on `as-master` sit at ~94–97%.

**Fix:** Once every other check in `prereq run` passes (`✔ successful`), proceed to enabling maintenance mode (`./bin/uipathctl cluster maintenance enable`). Maintenance mode scales UiPath service deployments down to `0`, immediately dropping `as-master` memory requests from `97%` to `49%` before `cluster pre-upgrade` and `rke2 upgrade` run.

---

## 35. `uipathctl rke2 upgrade` Fails at Prehook (`fileserver-deploy` / `upgrade-server-deployment`)

**Error:**

```text
ERRO[0337] Fileserver deployment 'kube-system/upgrade-server-deployment' failed to become ready within the expected timeframe: failed to wait for deployment kube-system/upgrade-server-deployment to be ready...
Error: infra upgrade prehook failed: unable to execute upgrade prehook task fileserver-deploy
```

**Why:** The `rke2 upgrade` prehook deploys `kube-system/upgrade-server-deployment` using `registry.uipath.com/uipath/uipathcore:2.2510.3` (221 MB) with only a **50-second** readiness timeout (`INFO[0287]` → `ERRO[0337]`), which expires before the image finishes downloading on a slow connection.

**Fix:** Pre-pull `uipathcore:2.2510.3` via `crictl` on `as-master`, copy/import it over LAN to `as-worker`, verify `upgrade-server-deployment` is `1/1 Running`, and re-run `rke2 upgrade`:

```bash
/var/lib/rancher/rke2/bin/crictl --runtime-endpoint unix:///run/k3s/containerd/containerd.sock \
  pull registry.uipath.com/uipath/uipathcore:2.2510.3 && \
/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io \
  images export /backup/uipathcore.tar registry.uipath.com/uipath/uipathcore:2.2510.3 && \
scp /backup/uipathcore.tar root@192.168.6.221:/tmp/uipathcore.tar && \
ssh root@192.168.6.221 "/var/lib/rancher/rke2/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io \
  images import /tmp/uipathcore.tar && rm -f /tmp/uipathcore.tar" && \
rm -f /backup/uipathcore.tar

kubectl get pods -n kube-system | grep upgrade
./bin/uipathctl rke2 upgrade cluster_config.json --versions versions/helm-charts.json
```

---

## 36. Post-Upgrade `prometheus-0` Stays `Pending` on Both 16 GB Nodes — Lowering Request via ArgoCD

**Error / Symptom:** After upgrading to `2.2510.3`, `uipathctl health check` passes 20/21 checks and fails only on `monitoring` (`Degraded`), because `prometheus-monitoring-kube-prometheus-prometheus-0` (`requests.memory: 1200Mi`) cannot fit on either 16 GB node (`93%` requested on `as-master`, `92%` on `as-worker`, leaving ~900–1000 Mi unreserved).

**Why:** `2.2510.3` slightly increased total pod memory reservations across the cluster, leaving ~200 MB less unreserved memory than Prometheus's `1200Mi` request. Patching the `Prometheus` CR or `StatefulSet` directly gets reverted by ArgoCD auto-sync.

**Fix:** Back up `Application/monitoring` in `argocd`, update `prometheusSpec.resources.requests.memory` from `1200Mi` to `512Mi` directly in the ArgoCD `Application` (leaving `limits.memory: 3200Mi` untouched), and delete the `Pending` pod so the StatefulSet recreates it with `512Mi`:

```bash
kubectl get application monitoring -n argocd -o yaml > /backup/monitoring-app-backup.yaml
sed 's/memory: 1200Mi/memory: 512Mi/g' /backup/monitoring-app-backup.yaml | kubectl replace -f -
sleep 15
kubectl delete pod prometheus-monitoring-kube-prometheus-prometheus-0 -n monitoring
```

---

## 39. Additional Harmless Messages Seen During the `2.2510.3` Upgrade

- `-bash: /var/lib/rancher/rke2/bin/rke2: No such file or directory`: On RHEL RPM installs, the `rke2` binary is located at `/usr/bin/rke2`. Running `/usr/bin/rke2 etcd-snapshot save` also prints `WARN[0000] Unknown flag --kubelet-arg found in config.yaml, skipping`, which is harmless.
- `Warning: spec.template.spec.containers[0].resources.requests[memory]: fractional byte value "1288490188800m" is invalid`: Harmless Kubernetes API warning printed during `uipathctl cluster maintenance enable`.
- `WARN: TCP error while requesting KubeAPI-server at URL https://127.0.0.1:6443/... connection refused. Retrying...` during `uipathctl rke2 upgrade`: Expected for 2–5 minutes while `rke2-server` restarts on a single control-plane node.
- `Ceph HEALTH_WARN: 1 OSD(s) experiencing slow operations in BlueStore`: Expected on physical HDDs as long as all placement groups show `active+clean` and `ROOK-CEPH` passes `uipathctl health check`.
- `cluster skipped` at the end of `uipathctl manifest apply`: Expected during an upgrade because `uipathctl rke2 upgrade` already upgraded the `cluster` component in the preceding phase.

**Fix:** No action needed — proceed as normal.