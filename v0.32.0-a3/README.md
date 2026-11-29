# v0.32.0-a3

> **状态：占位（内容未填充）。** 目录刚建，还没有跑通任何形态。
> 骨架参考 [v0.30.0-a3/README.md](../v0.30.0-a3/README.md)，实测差异记录见
> [v0.32.0rc1-a3/DeepSeek-V4.1-Flash/pd-1p1d-pool/BASELINE.md](../v0.32.0rc1-a3/DeepSeek-V4.1-Flash/pd-1p1d-pool/BASELINE.md)。

计划用这一版收录 vLLM Ascend 0.32.0（A3，quay.io 官方 Ubuntu 构建）：

| | |
|---|---|
| 镜像 | `quay.io/ascend/vllm-ascend:v0.32.0-a3`（内网先 `docker load`） |
| 硬件 | Atlas 800 A3，64G × 16 逻辑设备每台 |

## 与 v0.30.0-a3 的已知差异（来自 1P1D 现场实测，迁脚本时逐条核）

- `additional_config` 里的 `enable_dsa_cp` 不被 0.32 的 VllmConfig 接受（0.30 可用）
- `--swa-bounded-replay` / `--no-swa-bounded-replay` 0.32 认
- 官方 0.32 A3 教程 D 侧用 `VLLM_USE_V2_MODEL_RUNNER=1`（V2 runner）
- Mooncake 池化（pool）启动形态：P/D 的 mooncake.json 内容不同（P 注册段，D 全 0 纯消费）
- TPOT 14.0ms（-13%）、解码秒级停顿消失——见 BASELINE.md 基线 B

## 待办

- [ ] `cp -r ../v0.30.0-a3/DeepSeek-V4.1-Flash .` 后按上表逐条改，跑通至少一个形态再删占位说明
- [ ] 换镜像前跑能力探测：`docker run --rm $IMAGE vllm serve -h | grep -E "swa|pcp|engram|speculative"`，结论贴回本文件
- [ ] launcher 路径确认：`docker run --rm $IMAGE find /vllm-workspace -name launch_online_dp.py`
- [ ] 镜像 digest / CANN / vllm-ascend 实测版本信息（按根 README「版本信息要锁死」一节补全）
