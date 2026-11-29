# DeepSeek-V4.1-Flash 1P1D 性能基线（2×Atlas 800I A3）

> 测试工具：aisbench（vllm-api-stream-chat）。所有数字为现场自测，
> 无官方公开基线可对标（官方教程只给配置不给吞吐；W4A8+PCP4 的数字与
> 本环境的 W8A8+TP4 不同源，不可直接对比）。

## 环境

| 项 | 值 |
|---|---|
| 硬件 | 2 × Atlas 800I A3（每台 16 NPU），灵衢组网 |
| 部署 | 1P1D：P 4 引擎×TP4（7100-7103），D 8 引擎×TP2（7100-7107） |
| 权重 | DeepSeek-V4.1-Flash-1017-w8a8 |
| 代理 | 8900（load_balance_proxy） |

## 基线 A：0.30 无池化（2026-11-21 22:47，目前最可信的一份）

镜像 v0.30.0-a3；131102 in / 1024 out / 64 请求 / 平均并发 14.6（上限 16）/ 143.8s 跑完 / 0 失败

| 指标 | 均值 | Min | Max |
|---|---|---|---|
| E2EL | 32335.5 ms | — | — |
| TTFT | 15831.5 ms | 9952.3 ms | 38079 ms |
| TPOT | 16.1 ms | — | — |
| ITL | 68.4 ms | — | 1605 ms（解码有秒级停顿） |

派生指标：

- Prefill 单引擎 **13.1k tok/s**（TP4），≈3.3k tok/s/卡；4 引擎合计 **52.4k tok/s**
- 单请求 prefill 速度 131k÷10s ≈ 13.2k tok/s（与引擎吞吐自洽）
- Decode 单流 ≈62 tok/s（TPOT 16.1ms，含 DSpark）
- 系统级：0.445 req/s，输入 58.4k tok/s

## 基线 B：0.32 + Mooncake 池化（待补稳态值）

镜像 v0.32.0（pool 启动）；同 case 首轮（00:58）TTFT 36.5s / prefill 3588 tok/s
——**疑似池子冷启动干扰，不作数**；01:05 后的活动日志显示引擎速度回到
13.1k tok/s/引擎，262k 输入、池子命中 131072、后续请求 need to load: 0。

已确认的 0.32 收益（与池化无关）：
- TPOT 14.0 ms（-13%）、ITL 均值 46.1 ms / 最大 278 ms（0.30 的解码停顿消失）
- 无失败请求

待补：池子预热后重跑同 case 的完整表格。

## 未落地的增益项（落地后须重测并更新本文件）

1. P 侧 `--max-num-batched-tokens` 8192 → 16384：每引擎同时算 2 条 chunk，
   prefill 上限 52.4k → 理论 ~100k tok/s，长输入 TTFT 均值有望近减半
2. DSpark 接受率修复（当前 Accepted=0/Drafted=5，decode 裸跑）：
   修好后 TPOT 预计再降 20-40%；检查 spec-config 是否需带 model 指向同权重
3. 池子容量调优：fabric_memory.max_capacity=32 vs P 侧 16 worker×segment，
   顶格会挂（实测教训），留 20%+ 余量；容量加大后池子可缓存更多长前缀

## 待实测：256k 输入 / con24 的 TTFT 基线

尚无实测值（首轮 63-case 矩阵未完成）。基于已验证速度的推算（batched-tokens=8192 时）：

| TTFT | 推算值 | 依据 |
|---|---|---|
| Min | ≈20s | 单请求 262144÷13110 tok/s（该速度已被 262k 请求日志验证） |
| Avg | ≈70s | con24 → 4 流水线 × 每条排 6 个，平均排队 2.5 个位置 |
| Max | ≈120s | 队尾 |

系统 prefill 吞吐 ≈52.4k tok/s；64~96 条全部完成 ≈3.5-4 分钟。
开池化且 131k 前缀命中（need load 0）时低于此表；首批需从池子加载时首条更高。
batched-tokens 提到 16384 后 Avg 预计降至 ~45s（排队减半）。
**实测后用真实值覆盖本节。**

## 历史踩坑（复现环境时必读）

- mooncake.json 的 master_server_address 必须与 master 实际端口一致（现场 50099，
  官方示例 50088，错配表现为引擎 init 挂死、master Clients=0）
- fabric 容量顶格（16 worker×2GB=32GB=上限）导致后注册的 worker 无限等待，
  表现为 P 侧只有 rank0 起来、其余 shm 超时；segment 总量留 20%+ 余量
- 0.32 的 VllmConfig 不接受 additional_config 里的 enable_dsa_cp（0.30 可用）
- P/D 的 mooncake json 内容不同：P 注册段（global_segment_size>0），D 全 0 纯消费
