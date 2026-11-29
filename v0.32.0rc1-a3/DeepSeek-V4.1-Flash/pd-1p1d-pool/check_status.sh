#!/usr/bin/env bash
# =============================================================================
# DSV4.1 1P1D 状态一览：master + 代理 + 12 引擎（健康 / 在跑 / 排队 / KV 占用）
#
# 用法：任意一台能访问两台机器的节点上执行，无参数
# 数据源：各引擎 vLLM 的 /health（存活）与 /metrics（Prometheus 指标），
#         mooncake master 的 50099 端口，代理的 /healthcheck
# =============================================================================
set -u

P_IP="192.168.0.11"
D_IP="192.168.0.21"
PROXY="${P_IP}:8900"
MASTER_LOG="${MASTER_LOG:-/data/logs/mooncake_master.log}"

hc() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://$1$2" 2>/dev/null; }

# 从单个引擎的 /metrics 提取：running、waiting、kv 占用、累计 token
probe_engine() {
    local ip="$1" port="$2"
    local code run wait kv ptok gtok
    code=$(hc "http://${ip}:${port}" /health)
    local m
    m=$(curl -s --max-time 3 "http://${ip}:${port}/metrics" 2>/dev/null)
    if [ -z "$m" ]; then
        printf "%-22s health=%s  metrics 无响应\n" "${ip}:${port}" "$code"
        return
    fi
    run=$(echo "$m"  | grep -E '^vllm:num_requests_running'  | awk '{s+=$NF} END{printf "%.0f", s+0}')
    wait=$(echo "$m" | grep -E '^vllm:num_requests_waiting'  | awk '{s+=$NF} END{printf "%.0f", s+0}')
    kv=$(echo "$m"   | grep -E '^vllm:gpu_cache_usage_perc'  | awk '{s+=$NF; n++} END{if(n>0) printf "%.0f%%", s/n*100; else printf "n/a"}')
    ptok=$(echo "$m" | grep -E '^vllm:prompt_tokens_total'      | awk '{s+=$NF} END{printf "%.1fM", s/1000000}')
    gtok=$(echo "$m" | grep -E '^vllm:generation_tokens_total'  | awk '{s+=$NF} END{printf "%.1fM", s/1000000}')
    printf "%-22s health=%s  running=%-3s waiting=%-3s kv=%-5s prompt累计=%-8s 生成累计=%s\n" \
        "${ip}:${port}" "$code" "${run:-0}" "${wait:-0}" "$kv" "$ptok" "$gtok"
}

echo "======== mooncake master (88.31:50099) ========"
if ss -tlnp 2>/dev/null | grep -q ":50099"; then
    echo "50099 LISTENING"
    if [ -f "$MASTER_LOG" ]; then
        tail -50 "$MASTER_LOG" | grep -oE "Clients: [0-9]+|Mem Storage: [0-9.]+ [A-Z]B / [0-9.]+ [A-Z]B|Keys: [0-9]+" | tail -3
    else
        echo "(本机没有 ${MASTER_LOG}，master 日志在 master 所在节点)"
    fi
else
    echo "50099 DOWN —— 池子不可用，引擎会卡在 store 初始化"
fi

echo ""
echo "======== proxy (${PROXY}:8900) ========"
echo -n "/healthcheck -> "; hc "http://${PROXY}" /healthcheck; echo ""
echo "（注意：代理 200 只代表代理活着，模型是否可用以引擎行为为准）"

echo ""
echo "======== Prefill 引擎（88.31）========"
for port in 7100 7101 7102 7103; do probe_engine "$P_IP" "$port"; done

echo ""
echo "======== Decode 引擎（88.32）========"
for port in $(seq 7100 7107); do probe_engine "$D_IP" "$port"; done

echo ""
echo "======== 判读参考 ========"
echo "健康: 12 个引擎 health 全 200；等待大量堆积属长输入正常排队，看 running 是否打满"
echo "容量: P 侧 KV usage 逼近 100% 会卡 prefill（Delaying free 堆积）；D 侧逼近 100% 限长输入驻留数"
echo "池子: master Clients 应为 24（P16+D8）；掉到 0 说明引擎与 master 的连接断了"
