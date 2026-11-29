#!/usr/bin/env bash
# =============================================================================
# DeepSeek-V4.1-Flash 1P1D —— P 节点单引擎启动模板（DP4 × TP4）
#
# ⚠ 这是「0.30 无池化 + W8A8」压测环境（192.168.0.11/32）的引擎模板快照，
#   也是 BASELINE 基线 A 那套引擎配置的唯一副本（硬编码现场调优值）。
#   与部署侧 v0.30.0-a3/.../pd-1p1d/run_p.sh（W4A8、config.env 参数化）不是同一套；
#   0.32 池化模板在 v0.32.0rc1-a3/.../pd-1p1d-pool/{p,d}/，本目录不留副本。
#   注：本套只有 P 侧模板，0.30 压测环境的 D 侧模板当时未归档。
#
# 由 launch_online_dp.py 调用，固定传 8 个位置参数：
#   $1 ASCEND_RT_VISIBLE_DEVICES   $2 引擎端口
#   $3 --data-parallel-size        $4 --data-parallel-rank
#   $5 --data-parallel-address     $6 --data-parallel-rpc-port
#   $7 --tensor-parallel-size      $8 --prefill-context-parallel-size
#
# 相对原版的改动（2026-11-22，256k 压测分析后）：
#   1. --max-num-batched-tokens 8192 → 16384
#      256k 请求每步吃满 8192 预算，同引擎第二个请求的 chunk 挤不进来，
#      实测每引擎同时只能算 1 个长请求（Running:1, Waiting:3~5）。
#      提到 16384 后单步搬更多 token，且允许两个请求的 chunk 并行在飞。
#      NPU 内存不够或单步超时再降回来；一次只改这一项，跑完 con24/256k 对比聚合吞吐。
#   2. kv_port 由写死 "30000" 改为 30000+DP rank（数值型）
#      四个引擎进程各自的 Mooncake 传输端口必须不同，否则端口冲突或只有
#      一个引擎真正在传 KV。D 侧对应 30100+rank，同样检查。
#   3. 日志按 rank 分文件：dsv41_flash_p${4}.log，四引擎不再互写。
#   4. 补 unset 大写代理变量。
#
# 没动的项（有意保留）：
#   - VLLM_USE_V2_MODEL_RUNNER=0：仓库基线是 1，但你现场 0 已跑通，别顺手改
#   - additional_config 里 enable_fused_mc2:1 / enable_flashcomm1:true /
#     enable_dsa_cp:true / enable_shared_expert_dp:true：现场已验证的组合，
#     和仓库基线（fused_mc2:2 / flashcomm1:false / multistream_overlap:false）不同。
#     调优一次只 A/B 一项，不要和 batched-tokens 一起改。
# =============================================================================
set -u

unset https_proxy
unset http_proxy
unset HTTPS_PROXY
unset HTTP_PROXY
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/usr/local/lib/"

NIC_NAME="bond4"
LOCAL_IP="192.168.0.11"
MODEL_PATH="/data/model/DeepSeek-V4.1-Flash-1017-w8a8"

export HCCL_IF_IP="$LOCAL_IP"
export GLOO_SOCKET_IFNAME="$NIC_NAME"
export TP_SOCKET_IFNAME="$NIC_NAME"
export HCCL_SOCKET_IFNAME="$NIC_NAME"
export VLLM_USE_V2_MODEL_RUNNER=0
export VLLM_ENGINE_READY_TIMEOUT_S=36000
export PYTORCH_NPU_ALLOC_CONF=expandable_segments:True
export HCCL_BUFFSIZE=1024          # P 侧偏小是对的：prompt 吞吐优先，D 侧才是 4096
export HCCL_OP_EXPANSION_MODE="AIV"
export ASCEND_RT_VISIBLE_DEVICES=$1

RANK=$4                            # 本引擎的 DP rank，KV 端口和日志名都用它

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
--max-num-seqs 24 \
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
"enable_dsa_cp":true,
"enable_flashcomm1":true,
"enable_shared_expert_dp":true
}' \
--kv-transfer-config "{
\"kv_connector\":\"MooncakeHybridConnector\",
\"kv_role\":\"kv_producer\",
\"kv_port\":$((30000 + RANK)),
\"kv_connector_extra_config\":{
\"prefill\":{\"dp_size\":4,\"tp_size\":4},
\"decode\":{\"dp_size\":8,\"tp_size\":2}
}
}" \
2>&1 | tee "/data/logs/dsv41_flash_p${RANK}.log"
