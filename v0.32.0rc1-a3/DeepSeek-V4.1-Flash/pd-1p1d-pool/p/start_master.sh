#!/usr/bin/env bash
# =============================================================================
# mooncake_master 启动（P 节点 192.168.0.11，端口 50099）
#
# ⚠ 端口必须与两台节点 mooncake.json / mooncake_d.json 里的
#   master_server_address 完全一致（现场 50099，官方示例 50088——
#   两边不一致的表现是引擎 init 挂死、master 日志 Clients=0）
#
# 池子容量账：P 侧 16 worker × mooncake.json 的 global_segment_size(1GB)
# = 16GB 注册量，引擎侧 fabric_memory.max_capacity=32GB 有余量；
# 加大 segment 时同步上调引擎脚本里的 max_capacity，永远留 20%+ 余量
# =============================================================================
set -euo pipefail

BIN=/usr/local/python3.12.16/lib/python3.12/site-packages/mooncake/mooncake_master
PORT=50099

# 已在跑就不重复起（重复起第二个实例是排障大坑）
if ss -tlnp | grep -q ":${PORT}"; then
    echo "master 已在监听 ${PORT}，不重复启动（ps -ef | grep mooncake_master 查看）"
    exit 0
fi

nohup "$BIN" \
    --port ${PORT} \
    --default_kv_lease_ttl 11000 \
    --eviction_high_watermark_ratio 0.9 \
    --eviction_ratio 0.1 \
    > /data/logs/mooncake_master.log 2>&1 &

sleep 2
if ss -tlnp | grep -q ":${PORT}"; then
    echo "master 已启动，日志: /data/logs/mooncake_master.log"
    echo "就绪标志: role=leader, state=serving, service_ready=true"
else
    echo "master 启动失败，查看日志:"; tail -20 /data/logs/mooncake_master.log
    exit 1
fi
