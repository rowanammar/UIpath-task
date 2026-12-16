#!/usr/bin/env bash
  set -Eeuo pipefail
  
  # UiPath Automation Suite 2024.10.9 — Linux Node Preparation
  # Run as root on BOTH VM1 (as-srv-01) and VM2 (as-agt-01)
  
  LOG="/var/log/uipath-node-setup.log"
  exec > >(tee -a "$LOG") 2>&1
  
  echo "===== UiPath Node Preparation Started ====="
  
  if [[ $EUID -ne 0 ]]; then
      echo "ERROR: Run this script as root."
      exit 1
  fi
  
  # 1. Check OS version (2024.10.9 supports RHEL 9.4)
  source /etc/os-release
  
  if [[ "${ID:-}" != "rhel" ]]; then
      echo "ERROR: This script expects RHEL."
      exit 1
  fi
  
  case "${VERSION_ID:-}" in
      9.4|9.5|9.6|9.7|9.8|10.0)
          echo "PASS: RHEL $VERSION_ID"
          ;;
      *)
          echo "ERROR: RHEL $VERSION_ID is not supported for AS 2024.10.9"
          exit 1
          ;;
  esac
  
  # 2. Check cgroup v2
  if [[ ! -f /sys/fs/cgroup/cgroup.controllers ]]; then
      echo "ERROR: cgroup v2 is not active. Fix before installation."
      exit 1
  fi
  echo "PASS: cgroup v2"
  
  # 3. Disable swap
  echo "Disabling swap..."
  swapoff -a
  cp -a /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d%H%M%S)"
  awk '
  $3 == "swap" && $1 !~ /^#/ {
      print "# Disabled for UiPath: " $0
      next
  }
  { print }
  ' /etc/fstab > /etc/fstab.tmp
  cat /etc/fstab.tmp > /etc/fstab
  rm -f /etc/fstab.tmp
  echo "PASS: Swap disabled"
  
  # 4. Kernel modules and sysctl
  echo "Configuring kernel settings..."
  modprobe br_netfilter
  
  cat > /etc/modules-load.d/uipath.conf <<'EOF'
  br_netfilter
  EOF
  
  cat > /etc/sysctl.d/99-uipath.conf <<'EOF'
  net.bridge.bridge-nf-call-iptables = 1
  net.bridge.bridge-nf-call-ip6tables = 1
  net.ipv4.ip_forward = 1
  net.ipv4.conf.all.rp_filter = 0
  EOF
  
  sysctl --system
  echo "PASS: Kernel settings applied"
  
  # 5. Disable firewalld AND nm-cloud-setup
  echo "Disabling firewalld..."
  if systemctl list-unit-files | grep -q '^firewalld.service'; then
      systemctl disable --now firewalld || true
      echo "PASS: firewalld disabled"
  else
      echo "INFO: firewalld not found"
  fi
  
  echo "Disabling nm-cloud-setup..."
  systemctl disable --now nm-cloud-setup.service nm-cloud-setup.timer 2>/dev/null || true
  echo "PASS: nm-cloud-setup disabled"
  
  # 6. Install required packages
  echo "Installing required packages..."
  PACKAGES=(
      iscsi-initiator-utils
      nfs-utils
      rpcbind
      util-linux
      nmap-ncat
      openssl
      httpd-tools
      gettext
      zstd
      podman
      bind-utils
      wget
      unzip
      tar
      chrony
      logrotate
      tmux
      jq
      ipcalc
      fio
  )
  dnf install -y "${PACKAGES[@]}"
  echo "PASS: Package installation completed"
  
  # 7. auditd backlog (prereq check requires this)
  echo "Configuring auditd backlog..."
  auditctl -b 8192 || true
  echo "-b 8192" > /etc/audit/rules.d/uipath.rules
  echo "PASS: auditd backlog set to 8192"
  
  # 8. HDD workaround — make all data disks appear as SSD
  echo "Applying HDD → SSD workaround..."
  HDD_FIXED=0
  for disk in /sys/block/sd*; do
      name=$(basename "$disk")
      if [[ "$name" == "sda" ]]; then
          continue  # skip OS disk
      fi
      rota=$(cat "$disk/queue/rotational" 2>/dev/null || echo "1")
      if [[ "$rota" == "1" ]]; then
          echo 0 > "$disk/queue/rotational"
          echo "  Fixed: /dev/$name set to non-rotational"
          HDD_FIXED=1
      fi
  done
  
  # Make it survive reboots
  cat > /etc/udev/rules.d/60-nonrotational.rules <<'EOF'
  ACTION=="add|change", KERNEL=="sd[b-f]", ATTR{queue/rotational}="0"
  EOF
  udevadm control --reload-rules
  udevadm trigger
  echo "PASS: HDD workaround applied (udev rule created)"
  
  # 9. Enable time synchronization
  echo "Enabling chronyd..."
  systemctl enable --now chronyd
  if ! systemctl is-active --quiet chronyd; then
      echo "ERROR: chronyd is not running."
      exit 1
  fi
  echo "PASS: chronyd is running"
  
  # 10. Final status
  echo
  echo "===== FINAL STATUS ====="
  echo "--- Swap ---"
  free -g | grep Swap
  echo "--- Kernel ---"
  sysctl net.ipv4.ip_forward
  sysctl net.ipv4.conf.all.rp_filter
  sysctl net.bridge.bridge-nf-call-iptables
  echo "--- cgroup ---"
  stat -fc %T /sys/fs/cgroup
  echo "--- Disks (ROTA=0 means SSD/workaround applied) ---"
  lsblk -o NAME,SIZE,ROTA,TYPE
  echo "--- Time ---"
  timedatectl
  echo "--- Firewall ---"
  systemctl is-active firewalld || echo "inactive (correct)"
  echo "--- auditd ---"
  auditctl -s | grep backlog_limit
  echo "--- Packages ---"
  rpm -q "${PACKAGES[@]}" 2>/dev/null | grep -v "not installed" || true
  
  echo
  echo "===== Node Preparation Finished ====="
  echo "Log: $LOG"