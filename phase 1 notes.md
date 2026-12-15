## standalone vs automation suite (the general idea)

basically both run the same main things (orchestrator, identity server, sql server), the only real difference is how they're hosted:

- standalone = windows server, runs inside IIS as normal .net web apps (no containers, no k8s)
    
- automation suite = linux, runs inside an embedded k8s cluster (RKE 2) where orchestrator and identity server are just containers/pods
    
- there's also EKS/AKS, OpenShift, and UiPath Cloud
    
- standalone installs a product (wizard, IIS, SQL, done). automation suite installs a mini cloud platform (k 8 s, etcd, cilium, registry, certs, load balancer, storage) and THEN the uipath products on top. every layer can fail .
    
- both need an external SQL server. SQL holds the uipath product data (orchestrator DB, identity DB etc), it's NOT where cluster state lives
    

### version pinning (do this first, it pins all docs)

- current docs versions: Automation Suite **2.2510** (= 2025.10), Standalone **2025.10**.
    
- plan: install **standalone 2024.10**, then upgrade it to **2025.10** . install **automation suite 2024.10**, and upgrade it to **2.2510 / 2025.10** as a bonus if there's time
    
- every docs link, port table and sizing number has to match the version we are actually installing.
    

## standalone (windows - phase 2)

how the pieces fit together:

- DNS: orchestrator and SSL certs need a domain name (like `orch.uipath.local`), not a raw IP. companies usually bring their own internal DNS, in our lab we can either use lab DNS or mimic it using the windows `hosts` file (`C:\Windows\System32\drivers\etc\hosts`) on all 3 VMs
    
- IIS: windows' built-in web server. listens on port 443 and runs orchestrator and identity server in separate app pools so if one crashes it doesn't kill the other. UiPath gives an official script (`InstallRolesAndFeatures.ps1`) that enables all the needed IIS/windows features
    
- ASP.NET Core Hosting Bundle (`OPT_NO_RUNTIME=1`) + IIS URL Rewrite: IIS alone can't run UiPath's .net core code, the hosting bundle (`aspnetcorev2.dll`) is what connects them. if you forget it or forget `iisreset`, you get 500.19 / 502.5 errors
    
- SSL cert (self-signed for lab): does two jobs, encrypts HTTPS on 443 and signs login tokens for identity server
    
    - the SAN has to match the exact FQDN (`orch.uipath.local`) or chrome and internal identity calls reject it
        
    - since it's self-signed, we have to copy it into Trusted Root (`Cert:\LocalMachine\Root`) on the orchestrator VM and any robot VM
        
    - in `certlm.msc` -> Manage Private Keys, we have to give `IIS_IUSRS` / `IIS AppPool\Identity` read permission on the private key, otherwise identity server crashes and the installer rolls back near the end
        
    - write the expiry date in docs. self-signed certs from the suite installer expire after 90 days.
        
- SQL server (separate VM):
    
    - has to have TCP/IP enabled on static port 1433 (not dynamic ports) + firewall open
        
    - collation has to be the default `Latin1_General_CI_AS` (case-insensitive), plus `READ_COMMITTED_SNAPSHOT ON`, and `ALLOW_SNAPSHOT_ISOLATION ON` if several robots process the same queue
        
    - if the VMs aren't domain-joined (workgroup), we need Mixed Mode enabled and SQL Auth instead of Windows Auth
        
    - version: whatever they already have licensed, as long as it's on the supported list for our pinned version (2019 or 2022 is the usual).
        

our 3 standalone VMs:

- VM 1 (orchestrator + IIS + identity): 4 vCPU, 8 GB RAM, 150 GB disk, Win Server 2019/2022
    
- VM 2 (SQL): 4 vCPU, 16 GB RAM, 100 GB disk, Win Server 2019/2022
    
- VM 3 (robot): 2 vCPU, 8 GB RAM, 60 GB disk. if we connect one, Unattended (Service Mode - `UiPath.Service.Host.exe`) makes way more sense than Attended (User Mode) because it runs as a windows service in Session 0 even when logged out and actually tests machine-wide cert trust + websockets
    
- also made a pre-flight powershell script (`Test-UiPathStandalonePrerequisites.ps1`) to check all the IIS features, hosting bundle, cert SAN, private key permissions, and SQL 1433 before running the MSI
    

### upgrade exercise (do it on standalone)

- do the upgrade on standalone (on Dec 1 with backup/restore). steps: back up the SQL DB + config, run the newer installer, it migrates everything, verify the site. ~20-30 mins, one machine, one product. if it goes wrong, restore the backup
    
- remember to decrypt `SecureAppSettings` in the config first
    
- why not on suite first: a suite upgrade is the hardest routine operation in automation suite. the docs tell you to back up the cluster AND the SQL database (and the external object storage, which the cluster backup does NOT include), put the cluster in maintenance mode (downtime, automation suspended), download the new bundle, run the upgrade with `uipathctl`, then do post-upgrade cleanup. if it fails halfway you broke a WORKING platform and recovery = restoring the cluster backup plus SQL plus object storage so they all match. also you need a working cluster before you can upgrade one
    

## automation suite (linux - phase 3)

how k 8 s maps to uipath suite:

- RKE 2 / Rancher: it's still normal k 8 s underneath (exact same `kubectl` commands), just packaged by Rancher with `containerd` (no docker), Cilium networking, offline install support, and the Rancher web UI for checking nodes/pods/logs
    
- control plane isn't a separate machine, it's just software (`kube-apiserver` on 6443, `etcd`, `kube-scheduler`, `kube-controller-manager`)
    
- Server Nodes (`rke2-server`): in uipath, server nodes do both jobs on the same linux VM, they run the control plane (`etcd`) AND run the actual containers (orchestrator, identity, istio, argocd, ceph). there is NO separate orchestrator VM
    
- Agent Nodes (`rke2-agent`): optional worker-only VMs with no `etcd` / no control plane. their `kubelet` connects to the server nodes for instructions.
    
- `etcd` vs SQL: totally different databases. `etcd` (synced between server nodes on port 2380, the peer port, 2379 is the client port) only tracks k 8 s cluster state (which pods are running where). external SQL server stores the actual UiPath data, SQL Standard or Enterprise
    
- ports to remember: 443 (user traffic), 6443 (k 8 s API), 9345 (RKE 2 supervisor, this is how new nodes register/join), 2379-2380 (etcd, nodes only, never open to the internet)
    

why server nodes have to be odd (quorum):

- the 3 server nodes aren't separate clusters, their `etcd` instances are connected into one shared control plane
    
- they vote (send OK confirmations) to pick 1 Leader that's allowed to write changes, and to confirm changes are saved on more than half of the nodes before committing
    
- quorum = strictly more than half of the original total so a network split can't cause a tie/split-brain
    
    - 3 servers -> quorum 2 -> survives 1 failure
        
    - 5 servers -> quorum 3 -> survives 2 failures
        
    - 2 or 4 servers waste hardware because they freeze on the exact same number of failures as 1 or 3
        
- quorum only applies to SERVER nodes (the ones running etcd). agent nodes don't vote, so adding agent nodes never changes the odd/even rule
    

deployment profiles :

- axis 1 = WHAT you install: lite vs HA-ready (how many copies of each app run)
    
- axis 2 = HOW MANY machines: single-node vs multi-node
    
- single-node (1 linux VM): all platform containers have to fit on that one machine. zero fault tolerance. in 2024.10 it is evaluation/demo only. 2.2510 also allows single-node production but only if you buy a support package, use external object storage, enable backup and set up monitoring. sizing: 32 vCPU / 64 GB for the full product set. docs say if you don't have 32/64 for eval you can bring machines with min 8 vCPU / 16 GB and use the capacity calculator with fewer products.
    
- multi-node lite (3 linux VMs): all 3 servers have the same setup, k 8 s spreads the containers across them. infra and shared components are HA by default, but products run 1 replica (with autoscaling from 1). if the server with orchestrator dies, k 8 s restarts it on one of the other 2 servers (a short pause). lite is allowed in production but you accept the risk of products without HA. lite lets you flip specific products to HA later by editing `profile` in `cluster_config.json`
    
- multi-node HA-ready (3+ server nodes behind a load balancer): same 3-node infra HA, plus 2+ copies of orchestrator/identity running at the same time so zero downtime if a node dies, just uses more RAM/CPU. this is the recommended production config. full product set = 96 vCPU / 192 GB across the cluster, min 8 vCPU / 16 GB per node (extra capacity can come from more server or agent nodes)
    
- profile changes after install are limited: single-node can scale to multi-node HA, lite can expand to multi-node HA-ready. so decide early
    

online vs offline (semi-online decision) & load balancer:

- online pulls images from the internet. offline (air-gapped) needs a huge bundle (extra 512 GB disk on server 1) + hydrating a local container registry, which is slow and flaky. can't switch between online and offline after installing
    
- semi-online ( not an official profile) : it's a normal online install where the firewall only allows uipath endpoints. matches corporate reality and skips the offline bundle pain.
    
- load balancer: mandatory for multi-node and multi-node lite, and UiPath does NOT include one so we have to set up our own (like a small linux VM with HAProxy or Nginx)
    
    - default is Layer 4 TCP passthrough (no TLS termination at the LB, Istio handles TLS inside the cluster). in 2024.10 only L 4 is supported. 2.2510 also allows an optional L 7 setup, but the LB must still do L 4 passthrough for 6443/9345
        
    - 443 -> node pool (user traffic, TCP check every 15 s)
        
    - 6443 and 9345 -> server pool (k 8 s API + RKE 2 node join, `fixed_rke_address` in `cluster_config.json`, keep internal only)
        
    - server pool = server nodes only, never agent nodes. node pool = server nodes + normal agent nodes
        
- storage: either in-cluster Ceph (needs a dedicated 512 GB raw disk on each server node, not formatted/partitioned, same total size on every server) or external S 3 / MinIO (saves a lot of disk/RAM on the VMs)
    

installer: interactive vs `cluster_config.json`:

- interactive installer = asks questions one by one (how many nodes, where's SQL, what's the FQDN) and you answer as it goes. friendly, good the first time
    
- `cluster_config.json` = a written order . every answer in one file, run the installer, it reads the file and does everything, no questions
    
- the file is repeatable and reviewable
    
- plan: interactive for the first single-node run to learn what it asks, config file for multi-node lite. keep the config files in git with comments explaining each choice, so the diff between single-node and multi-node is visible
    

--------------------------------------------------------------------------
### deployment options & sizing calculator sheet (fill in from calculator)

settings used in calculator: `AS Version = 2024.10` , `Datacenter = Other Cloud/On-Prem`, `Products = Core / Orchestrator only`

core 6 combinations (baseline: `External S3 = OFF`, `Enable Backup = OFF`):

| #   | combination                            | server nodes                           | agent nodes                | disks per node                                                                                  | SQL server                    | extra VMs / notes                                                                     |
| --- | -------------------------------------- | -------------------------------------- | -------------------------- | ----------------------------------------------------------------------------------------------- | ----------------------------- | ------------------------------------------------------------------------------------- |
| 1 a | single-node + online (default 1 VM)    | 1 x 16 vCPU / 32 GiB                   | 0                          | 16 GiB (etcd), 256 GiB (cluster), 512 GiB (block), 512 GiB (ceph backup), 512 GiB (objectstore) | 8 vCPU / 32 GiB / 256 GiB SSD | no LB needed; exceeds 12 vCPU vSphere cap                                             |
| 1 b | single-node + online (8-vCPU split)    | 1 x 8 vCPU / 16 GiB                    | 1 x 8 vCPU / 16 GiB        | server: 16 GiB (etcd) + 256 GiB + 3 x 512 GiB SSD; agent: 256 GiB SSD                           | 8 vCPU / 32 GiB / 256 GiB SSD | official substitution in calculator Details; fits 12 vCPU cap (3 VMs total incl. SQL) |
| 2   | single-node + offline (air-gapped)     | 1 x 16 vCPU / 32 GiB (or 8-vCPU split) | 0 (or 1 x 8 vCPU / 16 GiB) | same as 1 a + extra 512 GiB SSD on first server (temp unbundling)                               | 8 vCPU / 32 GiB / 256 GiB SSD | no LB needed; 4 x 512 GiB SSD total on server 1                                       |
| 3   | multi-node lite + online               | 3 x 16 vCPU / 32 GiB                   | 0                          | per server: 16 GiB (etcd), 256 GiB (cluster), 512 GiB (block), 512 GiB (objectstore)            | 8 vCPU / 32 GiB / 256 GiB SSD | + 1 LB VM (HAProxy/Nginx); FT = 0 (degraded if 1 node dies)                           |
| 4   | multi-node lite + offline (air-gapped) | 3 x 16 vCPU / 32 GiB                   | 0                          | same as #3 + extra 512 GiB SSD on first server only (temp unbundling)                           | 8 vCPU / 32 GiB / 256 GiB SSD | + 1 LB VM; etcd, block & objectstore must be dedicated disks                          |
| 5   | multi-node HA-ready (FT=1) + online    | 3 x 16 vCPU / 32 GiB                   | 1 x 16 vCPU / 32 GiB       | server: 16 GiB + 256 GiB + 2 x 512 GiB SSD; agent: 256 GiB SSD                                  | 8 vCPU / 32 GiB / 256 GiB SSD | + 1 LB VM; 4 Linux nodes total (survives 1 node failure)                              |
| 6   | multi-node HA-ready (FT=1) + offline   | 3 x 16 vCPU / 32 GiB                   | 1 x 16 vCPU / 32 GiB       | same as #5 + extra 512 GiB SSD on first server only (temp unbundling)                           | 8 vCPU / 32 GiB / 256 GiB SSD | + 1 LB VM; 4 Linux nodes total                                                        |

optional modifiers (2024.10 calculator, Core + Orchestrator only):

|modifier|base combination|what changed in calculator output|
|---|---|---|
|External S 3 = ON|single-node online|removes the two 512 GiB objectstore/ceph-backup disks -> leaves 16 GiB (etcd) + 256 GiB (cluster) + 512 GiB (block) + external S 3|
|External S 3 = ON|multi-node lite online|removes the 512 GiB objectstore disk on each server -> leaves 16 GiB (etcd) + 256 GiB (cluster) + 512 GiB (block) + external S 3|
|Enable Backup = ON|single-node online|adds 1 NFS server: 4 vCPU / 8 GiB RAM / 2 TiB SSD|
|Enable Backup = ON|multi-node lite online|adds 1 NFS server: 4 vCPU / 8 GiB RAM / 2 TiB SSD|
|Fault Tolerance = 2|multi-node HA-ready online|jumps to 5 x 16 vCPU / 32 GiB server nodes + 0 agent nodes (3 surviving servers cover base load)|
|Multi Zonal = ON (FT=1)|multi-node HA-ready online|3 x 16 vCPU / 32 GiB server nodes + 2 x 16 vCPU / 32 GiB agent nodes (256 GiB SSD each)|
|HAA (External Redis)|multi-node HA-ready online|not in 2024.10 calculator UI (separate paid license / external Redis cluster)|
|DR (Active-Passive / Active-Active)|multi-node HA-ready online|not in 2024.10 calculator UI (only Enable Backup and Multi Zonal exist under DR; Active-Active requires 2 clusters + external HAA)|

### automation suite installation steps (16 prep + 6 install)

part 1 - manual: preparing the installation (16 steps before running the installer):

1. download installation packages: grab `uipathctl` / installer files (and the offline bundle if air-gapped) and put them in `/opt/UiPathAutomationSuite/<version>` on all machines
    
2. configure OCI-compliant registry (offline only, optional): only if using an external private registry like Harbor; mirror UiPath images into it. skip for online or if using the built-in in-cluster registry
    
3. configure external objectstore (optional): only if using external S 3 / MinIO instead of in-cluster Ceph
    
4. configure High Availability Add-on / HAA (optional): paid Redis Enterprise add-on for multi-node cache HA (mandatory external for Active-Active DR). skip for lab, built-in single-node Redis is included
    
5. configure SQL databases: set up external SQL Server (2019/2022 Standard/Enterprise, or free Developer Edition for lab), static port 1433, collation, and DB user permissions
    
6. configure the load balancer (multi-node only): set up L 4 TCP passthrough LB (443 -> node pool, 6443 & 9345 -> server pool; optional L 7 in 2.2510). skip for single-node
    
7. configure DNS: point the cluster FQDN and required subdomains to the LB IP (multi-node) or node IP (single-node)
    
8. configure the disks: partition and mount the required disks using `uipathctl` (cluster disk on all nodes, dedicated etcd disk and raw Ceph data disk on server nodes)
    
9. configure kernel and OS level settings: disable swap, set kernel params (`sysctl`), check SELinux and sync timezone across all nodes
    
10. configure the node ports: open firewall ports between nodes and external services (443, 6443, 9345, 2379-2380, etc.)
    
11. apply miscellaneous settings: extra OS/network tweaks (proxy config if semi-online, disable TX checksum offloading, antivirus exclusions)
    
12. validate and install required RPM packages: make sure required Linux RPM dependencies (like `ipcalc`) are installed on all nodes
    
13. generate `cluster_config.json`: create the config file with profile, FQDN, SQL connection strings, and selected products (orchestrator only)
    
14. apply advanced configuration (optional): edit `cluster_config.json` for custom certs, external S 3, external registry, ArgoCD, proxy, or DR
    
15. configure temporary Docker registry (offline + in-cluster registry only): spin up a temporary local registry from the offline bundle so k 8 s can install base infra before the in-cluster registry exists. skip for online
    
16. validate prerequisites: run `uipathctl` pre-flight validation on all nodes to catch missing disks, ports, RAM, or SQL issues before installing
    

part 2 - manual: installing automation suite (6 steps right after step 16):

1. accept the license agreement: accept UiPath's EULA before kicking off the install
    
2. install infrastructure on the first server machine: installs RKE 2, etcd, Cilium, and base k 8 s infra on server node 1
    
3. install infrastructure on the other server machines (multi-node only): joins server nodes 2, 3, etc. to the control plane
    
4. install infrastructure on all agent machines (if any): joins agent nodes (also used for the 2 nd VM in the single-node 8-vCPU split)
    
5. hydrate/seed the in-cluster registry (offline + in-cluster registry only): copies all offline images from the temp Docker registry into the permanent in-cluster registry, then removes the temp registry. skip for online
    
6. complete the installation: deploys the platform fabric (Istio, ArgoCD, Prometheus, Ceph) and your selected UiPath products (Orchestrator)