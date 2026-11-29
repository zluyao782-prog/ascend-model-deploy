# 07 · 学习路线（深度方向）

> 给把模型部署当长期方向的人。主线永远是：**现场问题 → 归因 → 原理补课 → 沉淀回本仓库**。
> 现场有真机器、真模型，这是最大的优势——别人刷论文，我们能验证论文。
>
> 用法：按阶段推进，学一项勾一项；每个阶段的"练手课题"都来自本仓库的遗留项，
> 不是凭空编的学习任务。

## 方向定位

```
第三层  平台/架构：推理平台、调度、多租户、成本工程        ← 2-3 年后
第二层  性能工程：能定位到算子/通信层，能改参数也能改代码   ← 6-18 个月
第一层  现场交付：能起服务、能压测、能排错                 ← 本仓库已具备大半
```

行业名字叫 **AI Infra / LLM 推理优化**，当前稀缺方向。

---

## 阶段 1：把手头的"半成品"变成深度（现在～3 个月）

### 练手课题（都是本仓库的遗留项，机会成本最低）

- [ ] **DSpark 投机解码接受率 0**（基线里 Drafted=5 / Accepted=0，decode 一直裸跑）
      → 弄懂 draft 模型、接受率公式、为什么猜测全军覆没；修好 TPOT 预计再降 20-40%。
      起点见 [benchmark 基线](../v0.32.0rc1-a3/DeepSeek-V4.1-Flash/pd-1p1d-pool/BASELINE.md) 的"未落地的增益项"
- [ ] **池化稳态基线**（首轮冷启动干扰不作数，待池子预热后重测）
      → 弄懂 KV Cache 生命周期、外部缓存命中率与 TTFT 的定量关系
- [ ] **监控三件套**（Prometheus + Grafana + DCMI Exporter）
      → 建立 SLO 语言：P99 TTFT / TPOT、NPU 水位和软件指标的归因

### 配套理论（每天 1 小时，带着现场问题读）

- [ ] **vLLM 架构**：PagedAttention 论文 → scheduler 源码（continuous batching、
      chunked prefill、`--max-num-batched-tokens`——调过它的值，去读它为什么这样工作）
- [ ] **PD 分离**：DistServe 论文（TTFT 和 TPOT 的矛盾为什么必须拆开优化）
- [ ] **DeepSeek 系列技术报告**：MLA、TPC 等词在启动参数里见过，读完回头逐个看懂
      `run_p.sh` / `run_d.sh` 里的每个参数
- [ ] **CANN 工具链**：msprof / torch_npu profiler 算子级分析、HCCL 通信分析
      （已有经验：P 侧 BUFFSIZE 1024、D 侧 4096，下一步是看 HCCL 日志算通信占比）

---

## 阶段 2：性能工程能力（3～6 个月）

目标：从"会调参数"到"能用数据证明该调哪个参数"。

- [ ] **性能分解方法论**：TTFT = queue + prefill compute；TPOT = compute + overlap + 通信。
      每一项用 profiling 工具测出来，不靠猜。aisbench 的 CSV 里已有结果数据，缺的是归因
- [ ] **并行度的数学**：TP/EP/DP/PCP 各自的通信量公式。为什么 W8A8 用 P TP4 / D TP2
      而官方 W4A8 用 PCP4——能算出来，新硬件上就能自己推拓扑
- [ ] **量化**：W4A8/W8A8 的 ascend 量化原理、算子支持、精度回归方法
      （精度测试雏形在 `benchmark/dsv41-1p1d/test_dsv41_pd_perf_accuracy.sh`）
- [ ] **K8s + 推理服务化**：Volcano / MindX DL 的 NPU 调度、vLLM operator 模式、扩缩容。
      这是从"现场交付"跨向"平台"的桥
- [ ] **横向对比**：装一次 SGLang 和 TensorRT-LLM，同模型同卡对比 TTFT/TPOT 曲线，
      理解不同引擎的设计取舍（方案评审和面试的硬通货）

---

## 阶段 3：建立影响力（6～12 个月+）

- [ ] **给 vllm-ascend 提 PR**：openEuler/Ubuntu 构建差异、pydantic 参数校验、
      KV 端口冲突这些踩过的坑，很多能变成 issue / PR——推理优化圈最快的名片
- [ ] **内部布道**：把 `docs/` 的经验做成内部分享（例："一次 256k 压测的完整归因"）。
      讲得清楚 = 真懂了
- [ ] **昇腾认证**：HCIP / HCIE-Ascend，华为生态项目有实际加分
- [ ] **跟上游动向**：DeepSeek 官方推理优化（DeepEP、DeepGEMM）、Mooncake 池化标准、
      vLLM V2 runner（现在用 `VLLM_USE_V2_MODEL_RUNNER=0` 绕过，去弄清为什么）

---

## 优先级

| 优先级 | 事项 | 理由 |
|---|---|---|
| ⭐⭐⭐ | DSpark 接受率 + 池化稳态基线 | 现场就有机器和问题 |
| ⭐⭐⭐ | vLLM scheduler 源码 + PagedAttention / DistServe 论文 | 一切调优的底座 |
| ⭐⭐ | 监控三件套 + 算子级 profiling（msprof） | 从结果数据进到归因数据 |
| ⭐⭐ | 并行度数学 + 量化原理 | 换硬件/换模型时的迁移能力 |
| ⭐ | K8s 平台化、vllm-ascend PR、认证 | 第二层站稳后再投入 |

## 检验标准

每个阶段用同一把尺子：**能不能把一个性能数字从"是什么"讲到"为什么"**。

- 阶段 1 过关：能解释基线 A 里 TTFT 15.8s 的每一毫秒花在哪
- 阶段 2 过关：给一个新拓扑（比如 2P2D），能先算出理论吞吐再上机验证
- 阶段 3 过关：别人遇到昇腾部署问题会先来问你
