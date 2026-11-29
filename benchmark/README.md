# benchmark/ 压测与精度

内嵌 aisbench 前缀压测工具 + 各压测环境的一键脚本和基线记录。换现场整包拷 `benchmark/` 就够，不用再去 `/data/model/AISbench` 找老拷贝。

## 目录

| 位置 | 内容 |
|---|---|
| `aisbench_auto_tools_prefix/` | **aisbench 前缀压测工具（内嵌副本）**，来源：华为 aisbench_auto_tools_prefix。`config.py` 是唯一要改的配置 |
| `dsv41-1p1d/` | 1P1D（2×A3）性能矩阵 + 精度一键脚本；`run_p_engine_030_w8a8.sh` 是 0.30 无池化 W8A8 压测环境的 P 引擎模板快照（基线 A 的配置唯一副本，只有 P 侧） |
| `dsv41-a3-lingqu/` | 灵衢 4P8D 压测一键脚本（调内嵌工具） |

## 内嵌工具是干嘛的

进 `aisbench_auto_tools_prefix/`，`aisbench_test.py` 是入口，用 GSM8K 种子数据自动合成指定长度/前缀重复率的数据集，走 OpenAI 接口打真实服务，产出 TTFT/TPOT/E2E/吞吐 CSV，`--prefix_test` 时并发抓各引擎 `/metrics` 算 prefix cache 命中率。参数详解、数据集生成逻辑、FAQ 见它自带的 [README.md](aisbench_auto_tools_prefix/README.md)。

## 换现场要改的（都在 `aisbench_auto_tools_prefix/config.py`）

| 字段 | 说明 | 示例值（换现场必改） |
|---|---|---|
| `MODEL_NAME` | = 部署侧 `--served-model-name`，对不上必 404 | `dsv41` |
| `MODEL_PATH` | 权重绝对路径，读 tokenizer 用 | `/data/weights/DeepSeek-V4.1-Flash-1017-w4a8` |
| `HOST_IP` / `HOST_PORT` | load_balance_proxy 的地址 | `192.168.0.11` / `8900` |
| `POD_INFO` | 各引擎 `ip:port`，算 prefix 命中率用；PD 分离单开 prefix cache 只填 P 侧，开池化 P、D 都填 | P 侧 `192.168.0.11:7100-7103`（示例） |
| `DATASET_PATH` | 合成数据集落盘目录，先建好 | `/data/dataset` |
| `WORK_PATH` | 容器内 aisbench 包路径（`pip show ais-bench-benchmark` 查） | `/benchmark` |
| `OUTPUT_DIR` | 结果目录 | `./outputs/default` |

改完不用重启服务，两个一键脚本直接读这份 config：

```bash
# 灵衢 4P8D 压测（默认用仓库内工具副本）
bash benchmark/dsv41-a3-lingqu/run_dsv41_lingqu_stress.sh

# 1P1D 性能+精度一键
bash benchmark/dsv41-1p1d/test_dsv41_pd_perf_accuracy.sh        # all / perf / accuracy
```

两个脚本仍支持环境变量覆盖：`TOOL_DIR=`（现场有老拷贝时指过去）、`CONFIG_PY=`、`HOST_IP=/HOST_PORT=`。

## 跑出来的东西

- `aisbench_auto_tools_prefix/aisbench_result.csv`：性能汇总（每行一条命令的结果）
- `aisbench_all.log` / `outputs/<时间戳>/aisbench.log`：aisbench 完整日志
- 命中率打在打屏日志里（只有 `--prefix_test` 才算）
- 两个一键脚本自己的日志在各自 `logs/`（已 gitignore）

## 踩过的坑（接手先看）

1. 前缀数据集报 `生成数据集失败，请清空 picked ids`：删 `picked_ids.txt` 重跑（该文件已 gitignore）
2. `--num-warmups` 报 unrecognized arguments：镜像内 aisbench 版本旧，按工具 README FAQ 3 删掉这个参数
3. `POD_INFO` 不配或配错 → 打屏没有命中率：PD 分离配 P 节点各 dp 域端口，开池化配全部节点
4. tokenizer 加载报错：容器内 transformers 版本与模型不适配（GLM 系要升级镜像内 transformers）
