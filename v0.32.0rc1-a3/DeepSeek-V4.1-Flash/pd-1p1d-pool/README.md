# DeepSeek-V4.1-Flash 1P1D（KV Cache Pool 版，2×Atlas 800I A3）

镜像 `quay.io/ascend/vllm-ascend:v0.32.0rc1-a3`（Ubuntu 构建），Mooncake KV Cache Pool。
基于 pool 工具生成的配置修正而来，2026-11-22 现场联调跑通。

## 拓扑与端口

| 节点 | 角色 | 引擎 | 引擎端口 | KV 传输 | Store lookup | 说明 |
|---|---|---|---|---|---|---|
| 192.168.0.11 | Prefill + master + proxy | 4 × TP4 | 7100-7103 | 30000（连接器按 rank 偏移） | 38000-38003 | 对外 8900 |
| 192.168.0.21 | Decode | 8 × TP2 | 7100-7107 | 30100 | 38200-38207 | |
| 88.31 | mooncake_master | — | 50099 | — | — | 与 json 的 master_server_address 一致 |

防火墙：两台之间放行 7100-7115、12321、30000-30003、30100-30107、38000-38003、38200-38207、50099、8900。

## 文件清单与放置位置

脚本按节点分目录：`p/` 是 Prefill 节点（192.168.0.11）用的，`d/` 是 Decode 节点
（192.168.0.21）用的。两个目录各自整包拷到对应节点即可，不用再挑文件。

| 文件 | 放置位置 |
|---|---|
| `p/run_p.sh` | P 节点，作为 launcher 的引擎模板（现场放置为 run_dp_template.sh 或由 start_model.sh 包装） |
| `p/mooncake.json` | P 节点 `/etc/mooncake/mooncake.json`（注册 1GB/worker 存储段） |
| `p/start_master.sh` | P 节点任意目录（master 跑在 P 节点） |
| `d/run_d.sh` | D 节点，同 run_p.sh 的用法 |
| `d/mooncake_d.json` | D 节点 `/etc/mooncake/mooncake_d.json`（全 0，纯消费） |
| `README.md` / `RESTART.md` / `BASELINE.md` | 两台共用，留上层目录 |
| `start_proxy.sh` | P 节点任意目录（PD 代理启动，复用引擎容器环境，启动前先查 8900 防重复） |
| `check_status.sh` | 任意节点：一行输出 master/代理/12 引擎的健康、running/waiting、KV 占用、池子 Clients |

## 随镜像分发的 py 脚本（不在仓库、不在宿主机）

模型启动依赖的两个 py 都在镜像里，路径随构建变化（Ubuntu 构建在
`/vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1/`，openEuler 构建在
`external_online_dp`），启动脚本应"先探测、找不到就 find 全盘搜"：

| py 脚本 | 作用 | 被谁调用 |
|---|---|---|
| `launch_online_dp.py` | DP 启动器：按 rank 拉起 N 个引擎进程，复制引擎模板为 run_dp_template.sh 并传 8 个位置参数 | start_model.sh / docker run |
| `load_balance_proxy_server_example.py` | PD 代理（负载均衡 4P + 8D，对外 8900） | start_proxy.sh（docker exec 复用引擎容器环境） |

定位命令（换镜像先跑一次）：

```bash
docker run --rm <镜像> bash -c \
  "test -f /vllm-workspace/vllm-ascend/examples/disaggregated_prefill_v1/launch_online_dp.py && echo OK \
   || find / -name launch_online_dp.py 2>/dev/null | head -1"
```

`p/run_p.sh` / `d/run_d.sh` 就是给 launch_online_dp.py 调用的引擎模板
（它会把模板复制成 `run_dp_template.sh` 再传 8 个位置参数），改模板要改源头文件，
改运行副本（`.run/` 下的）会被下次启动覆盖。

## 启动顺序（铁律，反了表现为卡死而非报错）

```
1. bash p/start_master.sh                # P 节点，等 50099 监听
2. D 节点起 8 个 Decode 引擎               # 全部 "Application startup complete" + /health 200
3. P 节点起 4 个 Prefill 引擎              # 同上；master 日志 Clients 涨到 24
4. 起代理（8900，只允许一个实例）
5. 冒烟 curl（RESTART.md 第 7 节）         # 代理 200 ≠ 模型通，必须跑
```

## 与官方 0.32 DSV4.1-Flash 模板的差异（都是现场联调踩出来的）

1. **additional_config 不带 enable_dsa_cp**：0.32 的 VllmConfig 无此字段，pydantic 直接拒；
   换镜像时其余键用 grep 逐个确认（pydantic 一次只报第一个坏键）
2. **P 侧 `--max-num-batched-tokens 16384`**（官方 8192）：256k 输入下 8192 被单请求吃满，
   每引擎同时只能算 1 条；16384 允许两请求 chunk 并行
3. **engine_id / lookup_rpc_port 每引擎唯一**：P 用 `p0-3` / 38000-38003，
   D 用 `d0-7` / 38200-38207（官方示例写死是单实例演示）
4. **D 侧 V2 runner + HCCL_BUFFSIZE 4096 + batched-tokens 512 + no-swa-bounded-replay**：
   对齐官方 0.32 A3 D 模板（0.30 构建不认 --no-swa-bounded-replay）
5. **VLLM_MOONCAKE_ABORT_REQUEST_TIMEOUT=1800**：默认 480s 对 256k 偏短，P/D 必须同值
6. **fabric 内存账**：16 worker × 1GB = 16GB < max_capacity 32GB——
   顶格（曾经 2GB×16=32=上限）会让后注册的 worker 无限等待，永远留 20%+ 余量

## 与官方 A3 基线的关系

官方 A3 教程是 **W4A8 + P DP4/PCP4/TP1 + D DP16/TP1**；本环境是 **W8A8 + P TP4/D TP2**
（官方 W8A8 为 2P2D 四节点，本环境压成 1P1D 两节点）。性能数字与官方不同源，
自建基线见 BASELINE.md。池化官方 A3 推荐 Memcache（device_sdma），本环境用
Mooncake+fabric（能跑，官方未背书），池子层面出怪问题先想到这一点。

## 性能基线摘要（详见 BASELINE.md）

0.30 无池化（131k/1024/con14.6）：TTFT 15.8s、TPOT 16.1ms、prefill 13.1k tok/s/引擎
（4 引擎 52.4k）。0.32+池化：decode 更优（TPOT 14.0ms、ITL 46.1ms），prefill 稳态值
待池子预热后重测。待做增益项：batched-tokens 已改 16384 待验证、DSpark 接受率
（当前 0%，decode 裸跑）、池子容量扩大。
