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