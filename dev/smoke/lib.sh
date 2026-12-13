# dev/smoke/lib.sh — platform abstraction shared by dev/smoke/*/run.sh.
#
# The three-node dev stack is backed by three Lima VMs on macOS and by three
# network namespaces (otns1/otns2/otns3) on native Linux. Smoke scripts source
# this file and target nodes through run_on / the per-node handles instead of
# calling limactl directly, so the same smoke runs unchanged on both platforms:
#
#   macOS : run_on <handle> <cmd...> -> limactl shell <handle> -- <cmd...>
#   Linux : run_on <handle> <cmd...> -> sudo ip netns exec <handle> <cmd...>
#
# Handles and state dirs (the agent state_path root, where vms/<id>/serial.log
# and wg/private.key live) are exposed per node:
#   SMOKE_HANDLE_1 / _2 / _3   node-1 / node-2 / node-3 execution handle
#   SMOKE_STATE_1  / _2 / _3   node-1 / node-2 / node-3 agent state_path root
#
# This file is sourced, not executed; it sets shell variables in the caller.
# shellcheck shell=bash
# shellcheck disable=SC2034  # SMOKE_* vars are the public API, consumed by sourcing scripts

case "$(uname -s)" in
    Darwin)
        SMOKE_PLATFORM="lima"
        SMOKE_HANDLE_1="${VM1:-otherix-dev-1}"
        SMOKE_HANDLE_2="${VM2:-otherix-dev-2}"
        SMOKE_HANDLE_3="${VM3:-otherix-dev-3}"
        SMOKE_STATE_1="/var/lib/otherix"
        SMOKE_STATE_2="/var/lib/otherix"
        SMOKE_STATE_3="/var/lib/otherix"
        ;;
    Linux)
        SMOKE_PLATFORM="netns"
        SMOKE_HANDLE_1="otns1"
        SMOKE_HANDLE_2="otns2"
        SMOKE_HANDLE_3="otns3"
        SMOKE_STATE_1="/var/lib/otherix/dev/node1"
        SMOKE_STATE_2="/var/lib/otherix/dev/node2"
        SMOKE_STATE_3="/var/lib/otherix/dev/node3"
        ;;
    *)
        echo "unsupported platform: $(uname -s)" >&2
        exit 1
        ;;
esac

# SMOKE_ARCH / SMOKE_IMAGE_URL — default VM arch + image for smokes that boot a
# VM. The dev node arch equals the host arch (the agent runs on the host on Linux,
# or in a same-arch Lima VM on macOS), so a VM must use the host arch to boot
# under KVM instead of slow cross-arch TCG. Smokes use these as the default for
# their overrideable ARCH / IMAGE_URL.
case "$(uname -m)" in
    x86_64|amd64)  SMOKE_ARCH="amd64" ;;
    aarch64|arm64) SMOKE_ARCH="arm64" ;;
    *)
        echo "unsupported host arch: $(uname -m)" >&2
        exit 1
        ;;
esac
SMOKE_IMAGE_URL="https://cloud-images.ubuntu.com/minimal/releases/resolute/release/ubuntu-26.04-minimal-cloudimg-${SMOKE_ARCH}.img"

# run_on <handle> <cmd...> — run a command on the node identified by <handle>
# (a Lima VM name on macOS, a netns name on Linux). On Linux the command runs as
# root inside the namespace, so an inner `sudo` in <cmd...> is a harmless no-op.
run_on() {
    local handle="$1"; shift
    case "${SMOKE_PLATFORM}" in
        lima)  limactl shell "${handle}" -- "$@" ;;
        netns) sudo ip netns exec "${handle}" "$@" ;;
    esac
}

# smoke_handle <1|2|3> / smoke_state <1|2|3> — accessors for the per-node handle
# and state_path root, for scripts that index nodes dynamically.
smoke_handle() { local v="SMOKE_HANDLE_$1"; printf '%s' "${!v}"; }
smoke_state()  { local v="SMOKE_STATE_$1";  printf '%s' "${!v}"; }

# smoke_agent_yaml <1|2|3> - the agent config file of node N.
smoke_agent_yaml() {
    case "${SMOKE_PLATFORM}" in
        lima)  printf '/etc/otherix/agent.yaml' ;;
        netns) printf '%s/agent.yaml' "$(smoke_state "$1")" ;;
    esac
}

# smoke_agent_cp_url <1|2|3> - the control-plane URL node N's agent dials, read
# from its config (empty on failure).
smoke_agent_cp_url() {
    # shellcheck disable=SC2016  # $2 is an awk field, kept literal on purpose
    run_on "$(smoke_handle "$1")" sudo awk '/^[ \t]*url:/{gsub(/"/,"",$2); print $2; exit}' \
        "$(smoke_agent_yaml "$1")" 2>/dev/null
}

# _smoke_pid_alive PIDFILE - succeed when PIDFILE names a running otherix-agent.
# The cmdline check keeps a recycled pid from passing for the agent.
_smoke_pid_alive() {
    sudo sh -c "p=\$(cat '$1' 2>/dev/null); [ -n \"\$p\" ] && grep -qa otherix-agent /proc/\$p/cmdline 2>/dev/null"
}

# _smoke_kill_pidfile PIDFILE - stop the process PIDFILE names: SIGTERM, up to
# 30s for a graceful exit, then SIGKILL. A no-op when it is not running.
#
# The netns stack shares the host pid namespace, so a `pkill -f` inside a netns
# would hit every node's process: always stop a node's process by its pid.
_smoke_kill_pidfile() {
    _smoke_pid_alive "$1" || return 0
    sudo sh -c "p=\$(cat '$1'); kill \"\$p\" 2>/dev/null; \
      for _ in \$(seq 1 60); do kill -0 \"\$p\" 2>/dev/null || exit 0; sleep 0.5; done; kill -9 \"\$p\" 2>/dev/null; true"
}

# smoke_stop_agent / smoke_start_agent / smoke_restart_agent <1|2|3> - control the
# agent on node N the way the platform runs it: systemd on Lima; on Linux, stop
# it by its pid file and respawn it exactly as dev/scripts/linux-multinode.sh
# do_start does. Guests and any helper processes it spawned keep running, as
# under systemd's KillMode=process. Start is a no-op when the agent already runs.
smoke_stop_agent() {
    case "${SMOKE_PLATFORM}" in
        lima)  run_on "$(smoke_handle "$1")" sudo systemctl stop otherix-agent ;;
        netns) _smoke_kill_pidfile "$(smoke_state "$1")/agent.pid" ;;
    esac
}

smoke_start_agent() {
    local idx="$1" handle dir agent_bin
    handle="$(smoke_handle "$idx")"
    case "${SMOKE_PLATFORM}" in
        lima) run_on "$handle" sudo systemctl start otherix-agent ;;
        netns)
            dir="$(smoke_state "$idx")"
            _smoke_pid_alive "${dir}/agent.pid" && return 0
            agent_bin="$(pwd)/bin/otherix-agent"
            sudo sh -c "nohup ip netns exec '${handle}' unshare --mount --propagation private \
              sh -c \"mount --bind '${dir}/pools' /var/lib/otherix/pools && exec '${agent_bin}' serve --config '${dir}/agent.yaml'\" \
              > '${dir}/agent.log' 2>&1 & echo \$! > '${dir}/agent.pid'"
            ;;
    esac
}

smoke_restart_agent() {
    case "${SMOKE_PLATFORM}" in
        lima) run_on "$(smoke_handle "$1")" sudo systemctl restart otherix-agent ;;
        netns) smoke_stop_agent "$1"; smoke_start_agent "$1" ;;
    esac
}

# --- standalone ingress gateway on a repurposed node -----------------------
#
# Gateway smokes stop node N's hypervisor agent and run a gateway-only agent
# there instead. On Lima it takes the VM's default paths (/usr/local/bin,
# /etc/otherix, /var/lib/otherix). On Linux every netns shares the host
# filesystem, so it gets its own directory (smoke_gw_dir) and never touches
# node N's own config: restarting node N's agent afterwards finds it intact.

# smoke_agent_log <1|2|3> SINCE - print node N's agent log from SINCE (local time,
# "%Y-%m-%d %H:%M:%S"): the otherix-agent journal on lima; on netns the JSON
# agent.log in the node's state dir, filtered on its "time" field (same clock).
smoke_agent_log() {
    case "${SMOKE_PLATFORM}" in
        lima)  run_on "$(smoke_handle "$1")" sudo journalctl -u otherix-agent --since "$2" --no-pager ;;
        netns) sudo awk -v s="${2/ /T}" 'match($0, /"time":"[^"]+"/) && substr($0, RSTART + 8, 19) >= s' \
                   "$(smoke_state "$1")/agent.log" ;;
    esac
}

# smoke_image_blobs_dir <1|2|3> - node N's pinned-image cache blobs dir, the
# "images" sibling of its artifacts root.
smoke_image_blobs_dir() {
    case "${SMOKE_PLATFORM}" in
        lima)  printf '/var/lib/otherix/images/blobs' ;;
        netns) printf '%s/images/blobs' "$(smoke_state "$1")" ;;
    esac
}

# smoke_gw_dir <1|2|3> - the gateway's private directory on the netns stack.
smoke_gw_dir() { printf '%s-gw' "$(smoke_state "$1")"; }

# smoke_gw_bootstrap <1|2|3> NODE_BIN <bootstrap flags...> - redeem a gateway
# join token on node N with a fresh identity (config, cert material and
# WireGuard key). NODE_BIN is the agent binary as seen from the node.
smoke_gw_bootstrap() {
    local idx="$1" bin="$2" handle d; shift 2
    handle="$(smoke_handle "$idx")"
    case "${SMOKE_PLATFORM}" in
        lima)
            run_on "$handle" sudo install -m 0755 "$bin" /usr/local/bin/otherix-agent >/dev/null 2>&1 \
                || run_on "$handle" sudo cp "$bin" /usr/local/bin/otherix-agent
            # bootstrap never overwrites an existing config, and a reused WireGuard
            # key would be rejected as a duplicate of an earlier gateway's.
            run_on "$handle" sudo rm -f /etc/otherix/agent.yaml /var/lib/otherix/wg-gateway/private.key \
                >/dev/null 2>&1 || true
            run_on "$handle" sudo otherix-agent bootstrap --force --gateway "$@"
            ;;
        netns)
            d="$(smoke_gw_dir "$idx")"; bin="$(realpath "$bin")"
            sudo rm -rf "$d" && sudo mkdir -p "$d" || return 1
            run_on "$handle" "$bin" bootstrap --force --gateway "$@" \
                --cert-dir "$d/certs" --config-path "$d/agent.yaml" || return 1
            # The generated config points its state and WireGuard key at the shared
            # /var/lib/otherix; keep them inside the gateway's own directory.
            sudo sed -i -e "s|\"/var/lib/otherix/vms\"|\"$d/vms\"|" \
                -e "s|\"/var/lib/otherix/wg-gateway/|\"$d/wg/|" "$d/agent.yaml"
            ;;
    esac
}

# smoke_gw_serve <1|2|3> NODE_BIN - run the bootstrapped gateway on node N, detached.
smoke_gw_serve() {
    local idx="$1" bin="$2" handle d
    handle="$(smoke_handle "$idx")"
    case "${SMOKE_PLATFORM}" in
        lima)
            run_on "$handle" sudo sh -c 'setsid nohup otherix-agent serve >/var/log/otherix-agent-gateway.log 2>&1 < /dev/null &'
            ;;
        netns)
            d="$(smoke_gw_dir "$idx")"; bin="$(realpath "$bin")"
            sudo sh -c "nohup ip netns exec '${handle}' '${bin}' serve --config '$d/agent.yaml' \
              > '$d/agent.log' 2>&1 < /dev/null & echo \$! > '$d/agent.pid'"
            ;;
    esac
}

# smoke_gw_stop <1|2|3> - stop the gateway on node N (no-op when none runs).
smoke_gw_stop() {
    case "${SMOKE_PLATFORM}" in
        lima)  run_on "$(smoke_handle "$1")" sudo pkill -f 'otherix-agent serve' >/dev/null 2>&1 || true ;;
        netns) _smoke_kill_pidfile "$(smoke_gw_dir "$1")/agent.pid" ;;
    esac
    # Reap the stopped gateway's membership veths: the next gateway is a new node
    # identity that never owned them, and a leftover tenant IP on the same subnet
    # would satisfy smoke_gw_has_tenant_ip before the new membership exists.
    local l
    for l in $(run_on "$(smoke_handle "$1")" ip -o link show 2>/dev/null | grep -oE 'otvg[0-9]+@' | tr -d @); do
        run_on "$(smoke_handle "$1")" sudo ip link del "$l" >/dev/null 2>&1 || true
    done
}

# smoke_gw_has_tenant_ip <1|2|3> SUBNET - succeed once the gateway on node N
# owns its tenant IP on the overlay SUBNET (an IPv4 /24). The control plane
# grants a gateway an overlay membership on a periodic reconcile, and the
# gateway reports the overlay ready before that; the broker selects it only
# with the membership, whose tenant IP the gateway then puts on its veth.
smoke_gw_has_tenant_ip() {
    run_on "$(smoke_handle "$1")" ip -4 -o addr show 2>/dev/null \
        | awk '{print $4}' | grep -q "^${2%.*}\."
}

# smoke_gw_control_endpoint <1|2|3> NODE_IP PORT - the URL the control plane
# dials to reach the gateway on node N. The Lima CP runs on the macOS host and
# reaches a VM only through its host port-forward (127.0.0.1:9442+N -> :9443),
# as seed-dev advertises the hypervisor nodes; the netns CP reaches the node IP.
smoke_gw_control_endpoint() {
    case "${SMOKE_PLATFORM}" in
        lima)  printf 'https://127.0.0.1:%s' "$((9442 + $1))" ;;
        netns) printf 'https://%s:%s' "$2" "$3" ;;
    esac
}

# smoke_require_node_cmd <cmd> — fail early with an actionable message if a tool a
# smoke runs ON a node is missing. On Linux the smoke runs it inside the netns,
# which shares the host filesystem, so the binary must be on the host PATH; on
# macOS the Lima VM provides it (provisioned in the VM image), so this is a no-op.
smoke_require_node_cmd() {
    [ "${SMOKE_PLATFORM}" = "netns" ] || return 0
    command -v "$1" >/dev/null 2>&1 && return 0
    echo "✗ '$1' not found on the host — required by this smoke (it runs inside the netns)" >&2
    case "$1" in
        wg) echo "  install it: sudo apt-get install -y wireguard-tools" >&2 ;;
    esac
    exit 1
}

# CP_BASE — base URL of the dev control-plane user API. The dev stack serves the
# user /v1 API over TLS (dev/config/api.yaml server.tls.enabled), so the default
# is https. The cluster cert is signed by the self-generated dev cluster CA, so
# the readiness helpers below pass -k: a liveness probe is not a trust check, and
# it runs before any CA has been pinned. The operator-facing CLI path (the seeded
# `dev` cluster) pins the real CA inline and does verify.
CP_BASE="${CP_BASE:-https://localhost:8080}"

# cp_ready — succeed when the CP liveness endpoint answers, fail otherwise. Used
# by smoke preflights in place of a raw curl so the scheme/flags live in one spot.
cp_ready() { curl -fsSk "${CP_BASE}/healthz" >/dev/null 2>&1; }

# cp_version — print the CP build version from /healthz (best-effort; empty on
# failure). Smokes use it only for a banner line.
cp_version() { curl -fsSk "${CP_BASE}/healthz" | jq -r '.version' 2>/dev/null; }

# --- orphaned-VM hygiene -------------------------------------------------
#
# A force-delete removes the control-plane VM row without instructing the agent
# to tear the VM down, so the agent keeps the qemu process and replays it from
# its own meta.json on every restart. Those orphans accumulate across runs and
# actively corrupt later ones: they hold vCPU and memory the scheduler then
# refuses to allocate (a pinned create silently stays pending), and a VM created
# with the same name collides with the orphan on the agent's name-addressed
# surface. Smokes therefore reap them BEFORE they create anything - at that
# point any VM the agent runs but the CP does not know is unambiguously stale,
# so there is no race with a create that is still in flight.

# smoke_cp_vm_ids - the VM ids the control plane currently knows, one per line.
smoke_cp_vm_ids() {
    "${OTX:-./bin/otherix}" vm list --output json 2>/dev/null | jq -r '.data[]?.id // empty' 2>/dev/null
}

# smoke_node_vm_uuids IDX - the uuids of qemu processes running on that node.
smoke_node_vm_uuids() {
    run_on "$(smoke_handle "$1")" sh -c \
        "pgrep -a qemu-system 2>/dev/null | grep -oE '\-uuid [0-9a-f-]+' | awk '{print \$2}'" 2>/dev/null
}

# smoke_reap_orphan_vms - stop every qemu the CP does not know about and drop
# the on-node state that would otherwise replay it. Prints what it reaped.
# Killing alone is not enough: the agent rebuilds its registry from
# <state>/vms/<uuid>/meta.json at startup and restarts the VM, so the state
# directory and the pool disk must go too, with the agent stopped across the
# removal so it cannot race the reap.
smoke_reap_orphan_vms() {
    local known idx handle uuids u reaped=0
    known="$(smoke_cp_vm_ids)"
    for idx in 1 2 3; do
        handle="$(smoke_handle "$idx")"
        uuids="$(smoke_node_vm_uuids "$idx")"
        [ -n "$uuids" ] || continue
        for u in $uuids; do
            printf '%s\n' "$known" | grep -qx "$u" && continue
            echo "   reaping orphan vm $u on node-$idx (no control-plane row)"
            smoke_stop_agent "$idx" >/dev/null 2>&1 || true
            run_on "$handle" sudo sh -c "pkill -f 'qemu-system.*$u' || true" >/dev/null 2>&1 || true
            run_on "$handle" sudo sh -c "rm -rf '$(smoke_state "$idx")/vms/$u' $(smoke_state "$idx")/pools/*/vms/$u" >/dev/null 2>&1 || true
            reaped=1
        done
        [ "$reaped" = 1 ] && smoke_start_agent "$idx" >/dev/null 2>&1 || true
    done
    [ "$reaped" = 1 ] && sleep 5
    return 0
}
