#!/usr/bin/env bash
# =============================================================================
# P 节点 PD 代理启动：负载均衡 4 个 Prefill + 8 个 Decode，对外 8900
#
# 实际执行的 py 是镜像里的 load_balance_proxy_server_example.py（随镜像分发，
# 不在宿主机）——本脚本只负责找到它、复用引擎容器的 python 环境把它拉起来。
#
# ⚠ 8900 只允许一个代理实例：重复启动会报 address already in use，
#   旧代理还活着时新起的会失败退出——这是正常保护，不是故障。
# =============================================================================
set -euo pipefail

IMAGE="quay.io/ascend/vllm-ascend:v0.32.0rc1-a3"
PROXY_PORT=8900
P_IP="192.168.0.11"
D_IP="192.168.0.21"
EXAMPLES_DIR="/vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1"
LOG="/data/logs/start_proxy.log"

# 代理需要 vllm 的 python 环境，复用 P 节点引擎容器（引擎容器是 --net=host，
# 容器里绑 8900 等于绑宿主机）。容器名按现场实际填，或用环境变量覆盖。
CONTAINER="${PROXY_CONTAINER:?请设置 PROXY_CONTAINER=<P节点引擎容器名>，例如 dsv41-prefill}"

# ---- 前置检查 -------------------------------------------------------------
if ss -tlnp | grep -q ":${PROXY_PORT}"; then
    echo "8900 已有代理在跑（ss -tlnp | grep 8900 查看 PID），不重复启动"
    exit 0
fi

# ---- 找镜像里的代理脚本：先按已知路径，找不到就全盘搜 ----------------------
PROXY_PY=$(docker exec "$CONTAINER" bash -c "
    test -f ${EXAMPLES_DIR}/load_balance_proxy_server_example.py \
      && echo ${EXAMPLES_DIR}/load_balance_proxy_server_example.py \
      || find / -name load_balance_proxy_server_example.py 2>/dev/null | head -1")
[ -n "${PROXY_PY}" ] || { echo "镜像里没有 load_balance_proxy_server_example.py，确认镜像是否为 PD 版"; exit 1; }
echo "代理脚本: ${PROXY_PY}"

# ---- 后台拉起（-d 分离执行，日志落在容器内 /data/logs，需该路径已挂载）------
docker exec -d "$CONTAINER" bash -c "
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY
    python3 ${PROXY_PY} \
        --host 0.0.0.0 --port ${PROXY_PORT} \
        --prefiller-hosts ${P_IP} ${P_IP} ${P_IP} ${P_IP} \
        --prefiller-ports 7100 7101 7102 7103 \
        --decoder-hosts ${D_IP} ${D_IP} ${D_IP} ${D_IP} ${D_IP} ${D_IP} ${D_IP} ${D_IP} \
        --decoder-ports 7100 7101 7102 7103 7104 7105 7106 7107 \
        > ${LOG} 2>&1
"

sleep 3
if ss -tlnp | grep -q ":${PROXY_PORT}"; then
    echo "代理已启动: http://${P_IP}:${PROXY_PORT}（日志: 容器内 ${LOG}）"
    echo "就绪标志: 日志里 'Initialized 4 prefill clients and 8 decode clients'"
else
    echo "代理未监听，查日志："
    docker exec "$CONTAINER" tail -20 "${LOG}" || true
    exit 1
fi
