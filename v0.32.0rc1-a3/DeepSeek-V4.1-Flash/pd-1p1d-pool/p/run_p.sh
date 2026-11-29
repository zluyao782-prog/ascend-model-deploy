#!/usr/bin/env bash
# =============================================================================
# DeepSeek-V4.1-Flash 1P1D —— P 节点单引擎启动模板（KV Cache Pool 版）
# 镜像：quay.io/ascend/vllm-ascend:v0.32.0rc1-a3（Ubuntu 构建）
#
# 由 launch_online_dp.py 调用，固定传 8 个位置参数（现场部署时放置为
# launcher 认的 run_dp_template.sh，或由 start_model.sh 包装调用）：
#   $1 ASCEND_RT_VISIBLE_DEVICES   $2 引擎端口
#   $3 --data-parallel-size        $4 --data-parallel-rank
#   $5 --data-parallel-address     $6 --data-parallel-rpc-port
#   $7 --tensor-parallel-size      $8 --prefill-context-parallel-size（本配置不启用）
#
# 与官方 0.32 DSV4.1-Flash 模板的差异及原因（2026-11-22 联调结论）：
#   1. additional_config 不带 enable_dsa_cp——0.32 的 VllmConfig 无此字段，
#      pydantic 直接 ValidationError（pydantic 一次只报第一个坏键，
#      其余键换镜像时要用 grep 逐个确认）
#   2. --max-num-batched-tokens 16384（官方 8192）：256k 输入下 8192 被单请求
#      吃满，每引擎同时只能算 1 条；16384 允许两请求 chunk 并行
#   3. engine_id=p${RANK} / lookup_rpc_port=38000+rank：多引擎进程各自唯一
#      （官方示例写死 "0" 是单实例演示；多引擎共用会串）
#   4. VLLM_MOONCAKE_ABORT_REQUEST_TIMEOUT=1800：默认 480s 对 256k 偏短，
#      P/D 两端必须同值（D 脚本同参数）
#   5. VLLM_USE_V2_MODEL_RUNNER=0：官方 0.32 用 1；现场 0 已验证跑通，
#      切 1 属行为变更，单独 A/B 后再定
#
# 已知坑（详见 RESTART.md）：
#   - mooncake.json 的 master_server_address 必须与 master 实际端口一致
#     （现场 50099，官方示例 50088，错配 = 引擎 init 挂死 + master Clients=0）
#   - fabric segment 总量（worker 数 × global_segment_size）必须低于
#     fabric_memory.max_capacity 且留 20%+ 余量，顶格会让后注册的 worker 无限等待
# =============================================================================
set -euo pipefail

unset https_proxy
unset http_proxy
unset HTTPS_PROXY
unset HTTP_PROXY
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/usr/local/lib/"

export no_proxy="127.0.0.1,localhost,192.168.0.11,192.168.0.21"

NIC_NAME="bond4"
LOCAL_IP="192.168.0.11"
MODEL_PATH="/data/model/DeepSeek-V4.1-Flash-1017-w8a8"
MOONCAKE_CONFIG_DIR="/etc/mooncake"

export HCCL_IF_IP="$LOCAL_IP"
export GLOO_SOCKET_IFNAME="$NIC_NAME"
export TP_SOCKET_IFNAME="$NIC_NAME"
export HCCL_SOCKET_IFNAME="$NIC_NAME"
export VLLM_USE_V2_MODEL_RUNNER=0
export VLLM_ENGINE_READY_TIMEOUT_S=360000
export HCCL_CONNECT_TIMEOUT=1200
export HCCL_BUFFSIZE=1024               # P 侧偏小：prompt 吞吐优先（官方 A3 同值）
export VLLM_EXECUTE_MODEL_TIMEOUT_SECONDS=30000
export HCCL_EXEC_TIMEOUT=2048
export HCCL_OP_EXPANSION_MODE="AIV"
export PYTORCH_NPU_ALLOC_CONF=expandable_segments:True
export ASCEND_RT_VISIBLE_DEVICES=$1

RANK=$4                                 # 本引擎 DP rank

# Mooncake KV Cache Pool（P/D 成对参数：ABORT timeout 与 PYTHONHASHSEED 必须同值）
export PYTHONHASHSEED=0
# P/D 两节点的 mooncake 配置是两份不同文件：P 注册存储段（global_segment_size>0），
# D 全 0 纯消费。本文件 = P 节点用；D 节点见 mooncake_d.json。
export MOONCAKE_CONFIG_PATH="$MOONCAKE_CONFIG_DIR/mooncake.json"
export VLLM_MOONCAKE_ABORT_REQUEST_TIMEOUT=1800
export ASCEND_ENABLE_USE_FABRIC_MEM=1
export ACL_OP_INIT_MODE=1               # A3 必加（官方模型教程要求）
export ASCEND_AUTO_CONNECT=1
# fabric 内存上限：必须 ≥ 所有 worker 的 global_segment_size 总和且留 20% 余量
# （当前 16 worker × 1GB = 16GB < 32；加大 segment 时同步上调这里）
export ASCEND_GLOBAL_RESOURCE_CONFIG='{"fabric_memory.max_capacity": "32"}'

vllm serve "$MODEL_PATH" \
    --host 0.0.0.0 \
    --port $2 \
    --data-parallel-size $3 \
    --data-parallel-rank $4 \
    --data-parallel-address $5 \
    --data-parallel-rpc-port $6 \
    --tensor-parallel-size $7 \
    --enable-expert-parallel \
    --seed 1024 \
    --served-model-name deepseek-v4-flash \
    --max-model-len 1048576 \
    --max-num-batched-tokens 16384 \
    --max-num-seqs 16 \
    --speculative-config '{"num_speculative_tokens":5,"method":"dspark"}' \
    --trust-remote-code \
    --block-size 128 \
    --tokenizer-mode deepseek_v41 \
    --reasoning-parser deepseek_v41 \
    --tool-call-parser deepseek_v41 \
    --enable-auto-tool-choice \
    --safetensors-load-strategy lazy \
    --gpu-memory-utilization 0.9 \
    --quantization ascend \
    --enforce-eager \
    --enable-prefix-caching \
    --engram-config '{"cpu_offload":true,"dp_shared_memory":true}' \
    --additional-config '{
        "enable_cpu_binding":true,
        "enable_fused_mc2":1,
        "enable_flashcomm1":true,
        "enable_shared_expert_dp":true
    }' \
    --kv-transfer-config "{
        \"kv_connector\":\"MultiConnector\",
        \"kv_role\":\"kv_producer\",
        \"kv_port\":\"30000\",
        \"engine_id\":\"p${RANK}\",
        \"kv_connector_extra_config\":{
            \"connectors\":[
                {
                    \"kv_connector\":\"MooncakeHybridConnector\",
                    \"kv_role\":\"kv_producer\",
                    \"kv_port\":\"30000\",
                    \"kv_connector_extra_config\":{
                        \"prefill\":{\"dp_size\":4,\"tp_size\":4},
                        \"decode\":{\"dp_size\":8,\"tp_size\":2}
                    }
                },
                {
                    \"kv_connector\":\"AscendStoreConnector\",
                    \"kv_role\":\"kv_producer\",
                    \"kv_connector_extra_config\":{
                        \"lookup_rpc_port\":$((38000 + RANK)),
                        \"backend\":\"mooncake\",
                        \"use_layerwise\":false
                    }
                }
            ]
        }
    }" \
2>&1 | tee "/data/logs/dsv41_flash_p${RANK}_pool.log"
