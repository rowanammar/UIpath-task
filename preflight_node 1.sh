cat <<'EOF' > /root/preflight_node.sh
#!/usr/bin/env bash
set -u

FAIL=0
pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; FAIL=$((FAIL+1)); }

HN=$(hostname)
if [[ "$HN" == "${HN,,}" && "$HN" != *"_"* ]]; then
    pass "Hostname is lowercase without underscores: $HN"
else
    fail "Invalid hostname for RKE2: $HN"
fi

SWAP_USED=$(free -k | awk '/^Swap:/ {print $2}')
if [[ "${SWAP_USED:-1}" -eq 0 ]]; then
    pass "Swap total is 0"
else
    fail "Swap is still enabled (${SWAP_USED} kB)"
fi

if [[ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" == "cgroup2fs" ]]; then
    pass "cgroup v2 active"
else
    fail "cgroup v2 not active"
fi

for k in net.ipv4.ip_forward net.ipv4.conf.all.rp_filter net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables; do
    val=$(sysctl -n "$k" 2>/dev/null || echo "")
    expected=1
    [[ "$k" == "net.ipv4.conf.all.rp_filter" ]] && expected=0
    if [[ "$val" == "$expected" ]]; then
        pass "$k = $val"
    else
        fail "$k is '$val' (expected $expected)"
    fi
done

if systemctl is-active --quiet firewalld; then
    fail "firewalld is active"
else
    pass "firewalld is inactive"
fi

for svc in chronyd auditd; do
    if systemctl is-active --quiet "$svc"; then
        pass "$svc is active"
    else
        fail "$svc is not active"
    fi
done

BL=$(auditctl -s 2>/dev/null | awk '/backlog_limit/ {print $2}')
if [[ "${BL:-0}" -ge 8192 ]]; then
    pass "auditd backlog_limit is $BL"
else
    fail "auditd backlog_limit is '${BL:-unknown}' (expected >= 8192)"
fi

if [[ -e /sys/block/sdb/queue/rotational ]]; then
    ROTA_SDB=$(cat /sys/block/sdb/queue/rotational)
    if [[ "$ROTA_SDB" == "0" ]]; then
        pass "/dev/sdb rotational is 0"
    else
        fail "/dev/sdb rotational is $ROTA_SDB (expected 0)"
    fi
else
    fail "/dev/sdb not found"
fi

for host in as-master as-worker autosuite.lab.local alm.autosuite.lab.local monitoring.autosuite.lab.local sql.lab.local; do
    if getent hosts "$host" >/dev/null 2>&1; then
        pass "Resolves $host -> $(getent hosts "$host" | awk '{print $1}' | head -n1)"
    else
        fail "Cannot resolve $host"
    fi
done

echo "----------------------------------------"
if [[ "$FAIL" -eq 0 ]]; then
    echo "RESULT: ALL PREFLIGHT CHECKS PASSED"
    exit 0
else
    echo "RESULT: $FAIL CHECK(S) FAILED"
    exit 1
fi
EOF
chmod +x /root/preflight_node.sh
/root/preflight_node.sh