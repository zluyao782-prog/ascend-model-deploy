#!/usr/bin/env bash
# =============================================================================
# DeepSeek-V4.1-Flash 1P1D —— D 节点单引擎启动模板（KV Cache Pool 版）
# 镜像：quay.io/ascend/vllm-ascend:v0.32.0rc1-a3（Ubuntu 构建）
#
# 由 launch_online_dp.py 调用，固定传 8 个位置参数（P 脚本同款，$8 恒为 1）
#
# 与 P 脚本的差异（其余参数见 run_p.sh 头部说明）：
#   - VLLM_USE_V2_MODEL_RUNNER=1（官方 0.32 A3 值；D 侧已验证，P 侧暂为 0）
#   - HCCL_BUFFSIZE=4096（D 侧偏大：解码小包多）
#   - --max-num-batched-tokens 512 / --max-num-seqs 72 / --async-scheduling
#   - --no-swa-bounded-replay：0.32 认该参数，D 侧显式关闭
#   - --no-enable-prefix-caching：D 侧关本地前缀缓存（PD 分离标准配法）
#   - --compilation-config FULL_DECODE_ONLY + npugraph_ex：解码图模式
#   - kv_role=kv_consumer、kv_port=30100、engine_id=d${RANK}、
#     lookup_rpc_port=38200+rank、mooncake_d.json（不注册存储段）
#
# ⚠ 与 P 脚本必须成对一致的参数：PYTHONHASHSEED、
#   VLLM_MOONCAKE_ABORT_REQUEST_TIMEOUT、kv_connector_extra_config 里的
#   prefill/decode 拓扑（一字不差，握手依据）
# =============================================================================
set -euo pipefail

unset https_proxy
unset http_proxy
unset HTTPS_PROXY
unset HTTP_PROXY
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/usr/local/lib/"

export no_proxy="127.0.0.1,localhost,192.168.0.11,192.168.0.21"

NIC_NAME="bond4"
LOCAL_IP="192.168.0.21"
MODEL_PATH="/data/model/DeepSeek-V4.1-Flash-1017-w8a8"
MOONCAKE_CONFIG_DIR="/etc/mooncake"

export HCCL_IF_IP="$LOCAL_IP"
export GLOO_SOCKET_IFNAME="$NIC_NAME"
export TP_SOCKET_IFNAME="$NIC_NAME"
export HCCL_SOCKET_IFNAME="$NIC_NAME"
export VLLM_USE_V2_MODEL_RUNNER=1
export VLLM_ENGINE_READY_TIMEOUT_S=360000
export HCCL_CONNECT_TIMEOUT=1200
export HCCL_BUFFSIZE=4096
export VLLM_EXECUTE_MODEL_TIMEOUT_SECONDS=30000
export HCCL_EXEC_TIMEOUT=204
export PYTORCH_NPU_ALLOC_CONF=expandable_segments:True
export ASCEND_RT_VISIBLE_DEVICES=$1

RANK=$4                                 # 本引擎 DP rank

# Mooncake KV Cache Pool（P/D 成对参数：ABORT timeout 与 PYTHONHASHSEED 必须同值）
export PYTHONHASHSEED=0
# D 节点配置文件名是 mooncake_d.json（下划线），内容全 0：不注册存储段，纯消费
export MOONCAKE_CONFIG_PATH="$MOONCAKE_CONFIG_DIR/mooncake_d.json"
export VLLM_MOONCAKE_ABORT_REQUEST_TIMEOUT=1800
export ASCEND_ENABLE_USE_FABRIC_MEM=1
export ASCEND_AUTO_CONNECT=1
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
    --max-num-batched-tokens 512 \
    --max-num-seqs 72 \
    --async-scheduling \
    --no-swa-bounded-replay \
    --block-size 128 \
    --no-enable-prefix-caching \
    --trust-remote-code \
    --tokenizer-mode deepseek_v41 \
    --reasoning-parser deepseek_v41 \
    --tool-call-parser deepseek_v41 \
    --enable-auto-tool-choice \
    --safetensors-load-strategy lazy \
    --gpu-memory-utilization 0.95 \
    --quantization ascend \
    --speculative-config '{"num_speculative_tokens":5,"method":"dspark"}' \
    --compilation-config '{"cudagraph_mode":"FULL_DECODE_ONLY"}' \
    --kv-transfer-config "{
        \"kv_connector\":\"MultiConnector\",
        \"kv_role\":\"kv_consumer\",
        \"kv_port\":\"30100\",
        \"engine_id\":\"d${RANK}\",
        \"kv_connector_extra_config\":{
            \"connectors\":[
                {
                    \"kv_connector\":\"MooncakeHybridConnector\",
                    \"kv_role\":\"kv_consumer\",
                    \"kv_port\":\"30100\",
                    \"kv_connector_extra_config\":{
                        \"prefill\":{\"dp_size\":4,\"tp_size\":4},
                        \"decode\":{\"dp_size\":8,\"tp_size\":2}
                    }
                },
                {
                    \"kv_connector\":\"AscendStoreConnector\",
                    \"kv_role\":\"kv_consumer\",
                    \"kv_connector_extra_config\":{
                        \"lookup_rpc_port\":$((38200 + RANK)),
                        \"backend\":\"mooncake\",
                        \"use_layerwise\":false
                    }
                }
            ]
        }
    }" \
    --engram-config '{"cpu_offload":true,"dp_shared_memory":true}' \
    --additional-config '{
        "ascend_compilation_config":{
            "enable_npugraph_ex":true,
            "enable_static_kernel":false
        },
        "enable_cpu_binding":true,
        "multistream_overlap_shared_expert":true,
        "recompute_scheduler_enable":true
    }' \
2>&1 | tee "/data/logs/dsv41_flash_d${RANK}_pool.log"
