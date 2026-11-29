# v0.30.0-a3

vLLM Ascend 的 v0.30.0，A3 硬件。这个目录下一个模型一个文件夹，共用同一套镜像和端口约定。

**本目录的前提镜像是 quay.io 官方 Ubuntu 构建**，tag 不带后缀。这点很关键：`v0.30.0-a3` 这个版本号下有多个构建（`-openeuler`、`-ubx` 等），examples 路径和 vllm 参数集都不一样，混着用会连环报错。

| | |
|---|---|
| 镜像 | `quay.io/ascend/vllm-ascend:v0.30.0-a3`（官方 Ubuntu 构建） |
| 硬件 | Atlas 800 A3，64G × 16 逻辑设备每台 |
| vLLM Ascend | v0.30.0rc1（Ubuntu 构建，examples 在 `disaggregated_prefill_v1/`） |
| 端口 | 引擎 7100 起，DP 协调 12321，KV 30000 / 30100，代理 1999 |

A2 和 A3 的 tag 不能混用。要跑 A2 就新建一个 `v0.30.0-a2/`，别在同一个目录里换 tag 凑合。

## 构建变体：版本号一样，内容不一定一样

同一个 `0.30.0-a3` 有两个构建，**路径和参数集都不同**。本仓库按左边这一栏（Ubuntu）配：

| | Ubuntu 官方构建（本仓库用这个） | openEuler 构建 |
|---|---|---|
| 镜像 tag | `quay.io/ascend/vllm-ascend:v0.30.0-a3` | `quay.io/ascend/vllm-ascend:v0.30.0-a3-openeuler` |
| launcher / 代理路径 | `examples/disaggregated_prefill_v1/` | `examples/external_online_dp/` |
| `--pcp-size` | 有，PCP 按 TP×PCP 分卡 | **没有**，P 侧用不了 PCP |
| SWA 重放开关 | 有 | **没有**，`--swa-bounded-replay` 两个方向都会 unrecognized |
| P 侧占卡 | 本仓库仍用 `TP4 × DP4`（官方示例是 `TP1 × PCP4 × DP4`） | `TP4 × DP4` |

`config.env` 里已经按 Ubuntu 构建配好，正常不用动：

```bash
IMAGE="quay.io/ascend/vllm-ascend:v0.30.0-a3"
IMAGE_DIR="/vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1"
```

**P 侧保持 `TP4 × DP4`，和换镜像前一致**，现场不用重调参数。官方示例走 `TP1 × PCP4 × DP4`——长 prompt 的序列并行更省显存，但等于换一套 P 侧参数，要重跑一遍验证。真要切，改两处（`PREFILL_TP=1`、`PREFILL_PCP=4`），connector 的 `tp_size` 会跟着变，P/D 两侧一起重启。

因为两个构建在 `TP4 × DP4` 下都能跑，**换构建其实只改两行**：`IMAGE` 和 `IMAGE_DIR`。路径忘了改也不会卡死——`start.sh` 找不到时会自己在镜像里搜，搜到直接用，并把实际路径打出来。

换镜像前先跑这两条确认，别照抄表格：

```bash
docker run --rm $IMAGE vllm serve -h 2>&1 | grep -E "swa|pcp|engram|speculative"
docker run --rm $IMAGE find /vllm-workspace -name launch_online_dp.py
```

## 收录的模型

| 模型 | 形态 | 硬件 | 备注 |
|---|---|---|---|
| [DeepSeek-V4.1-Flash](DeepSeek-V4.1-Flash/) | 单机 / 1P1D / 2P2D / 3P2D | A3 ×1 / ×2 / ×4 / ×5 | 552B MoE，w4a8，1M 上下文；**3P2D 用 RoCE 组网（非灵衢）** + rank 组网 + Mooncake KV 传输 |

## 加一个模型

复制一个跑通的，改配置和模型参数：

```bash
cp -r DeepSeek-V4.1-Flash ./Qwen3-32B
vim ./Qwen3-32B/single/config.env      # 权重路径、拓扑、端口
vim ./Qwen3-32B/single/serve.sh        # tokenizer、parser、量化这些模型参数
```

只要单机就把两个 pd 目录都删掉，只要组网就把 `single/` 删掉。别留空目录占位。

每个形态目录里有一张 `README.md` 速查卡，写的是这个拓扑下改哪几项、起停顺序、要放开的端口。

组网按机器数量选目录：两台 `pd-1p1d/`，四台 `pd-2p2d/`，五台 `pd-3p2d-roce/`。三个目录的脚本基本一样，只有 `config.env` 的节点列表、`*_DP_LOCAL` 不同；3P2D 的模板多一段 rank 组网变量——所以真要改逻辑，几份得一起改。

## 官方脚本

`launch_online_dp.py` 和 `load_balance_proxy_server_example.py` 都随镜像分发，不进仓库——放进来过几个月就跟镜像版本对不上了。`start.sh` 直接从镜像里执行：

```
/vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1/launch_online_dp.py
/vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1/load_balance_proxy_server_example.py
```

**把 launcher 的能力记下来**，它是版本的硬属性：

```bash
docker run --rm quay.io/ascend/vllm-ascend:v0.30.0-a3 \
  python3 /vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1/launch_online_dp.py -h
```

Ubuntu 构建的 launcher 有 `--pcp-size`，给模板传 8 个位置参数（第 8 个就是 PCP）；openEuler 构建只到 `--vllm-start-port`，传 7 个、没有 PCP。本仓库 P 侧仍按 TP4 占卡，`PREFILL_PCP=1` 时模板整条 PCP 参数不传，所以两个构建都能用同一份模板。`start.sh` 启动前仍会跑一次 `-h` 协商，换镜像不用改脚本，但**新镜像的结论要贴回这里**，否则下一个人还得重新试。

换镜像版本后如果路径变了，`start.sh` 不会直接退出，而是去镜像里 `find` 一遍：搜到就用搜索到的目录，并把实际路径打出来（想固定就填进 `config.env` 的 `IMAGE_DIR`）。镜像里确实没有这个文件时，才报错退出。
