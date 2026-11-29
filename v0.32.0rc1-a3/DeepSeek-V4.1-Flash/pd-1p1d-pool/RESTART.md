# DSV4.1 1P1D 模型重启手册（KV Cache Pool 版）

> 环境：2×A3，P=192.168.0.11（4 引擎×TP4，端口 7100-7103，代理 8900，master 50099）
> D=192.168.0.21（8 引擎×TP2，端口 7100-7107）
> 铁律：**启动顺序永远是 master → D → P → proxy**，顺序反了表现为卡死而非报错。

## 1. 先判断哪层挂了（别盲目全重启）

```bash
# P 节点执行：四层各探一下
ss -tlnp | grep 50099                          # master
for p in 192.168.0.11:{7100..7103}; do echo -n "$p -> "; curl -s -o /dev/null -w "%{http_code}\n" --max-time 3 http://$p/health; done
for p in 192.168.0.21:{7100..7107}; do echo -n "$p -> "; curl -s -o /dev/null -w "%{http_code}\n" --max-time 3 http://$p/health; done
curl -s -o /dev/null -w "proxy: %{http_code}\n" --max-time 3 http://192.168.0.11:8900/healthcheck

# 引擎是否真正就绪（APIServer 起了不代表 EngineCore 好了）
grep -c "Application startup complete" /data/logs/dsv41_flash_p*_pool.log
# D 节点（88.32）上：
grep -c "Application startup complete" /data/logs/dsv41_flash_d*_pool.log
```

| 现象 | 只需处理 |
|---|---|
| 只有代理挂（8900 不通，后端都 200） | 第 5 步 |
| 个别引擎挂 | 该层全部重启（DP 组/同组引擎要整组重入，别只补一台） |
| master 挂（50099 不通） | 第 2 步起全走 |
| 全挂 / 改了配置 | 全流程 |

## 2. 清理残留（重启前必做，残留进程是二分之一故障的来源）

```bash
# 各节点：看还有没有 vllm/引擎进程
ps -ef | grep -E "vllm serve|EngineCore|APIServer" | grep -v grep
# 容器化部署则：
docker ps -a | grep -iE "dsv41|vllm"
# 端口残留
ss -tlnp | grep -E ':(7100|7101|7102|7103|8900)'
```

有残留就 kill（引擎由 launcher 拉起的，杀 launcher 主进程即可带走 worker）；确认上述端口全部释放再往下。

## 3. mooncake master（P 节点，88.31）

```bash
ps -ef | grep mooncake_master | grep -v grep
ss -tlnp | grep 50099

# 没有才启动（注意端口是 50099，不是官方示例的 50088）
nohup /usr/local/python3.12.16/lib/python3.12/site-packages/mooncake/mooncake_master \
    --port 50099 \
    --default_kv_lease_ttl 11000 \
    --eviction_high_watermark_ratio 0.9 \
    --eviction_ratio 0.1 \
    > /data/logs/mooncake_master.log 2>&1 &
```

就绪标志：日志出现 `role=leader, state=serving, service_ready=true`。
（重启 master = 清空池子，属正常；改过 json 才需要动 master，平时不用重启它。）

## 4. 起 Decode（88.32，8 个引擎）

```bash
bash start_model.sh        # 按现场实际脚本名；确认是 pool 版模板（MOONCAKE_CONFIG_PATH=mooncake_d.json）
```

等待全绿（约 10-20 分钟，8 条 startup complete）：

```bash
grep -c "Application startup complete" /data/logs/dsv41_flash_d*_pool.log   # 每个 ≥1
for p in 192.168.0.21:{7100..7107}; do curl -s -o /dev/null -w "$p %{http_code}\n" --max-time 3 http://$p/health; done
# master 日志里 Clients 应涨到 8
```

## 5. 起 Prefill（88.31，4 个引擎）

```bash
bash start_model.sh        # pool 版模板（MOONCAKE_CONFIG_PATH=mooncake.json，master=192.168.0.11:50099）
```

等待全绿 + master 仪表盘：

```bash
grep -c "Application startup complete" /data/logs/dsv41_flash_p*_pool.log   # 4 个文件各 ≥1
for p in 192.168.0.11:{7100..7103}; do curl -s -o /dev/null -w "$p %{http_code}\n" --max-time 3 http://$p/health; done
tail -f /data/logs/mooncake_master.log    # Clients 涨到 24、Mem Storage 非 0 = 池子接通
```

## 6. 代理（8900，只允许一个实例）

```bash
ss -tlnp | grep 8900        # 已有就不起（新起会报 address already in use）
bash start_proxy.sh         # 没有才执行
```

## 7. 冒烟（必须过，代理 200 ≠ 模型通）

```bash
curl -s http://192.168.0.11:8900/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"deepseek-v4-flash","messages":[{"role":"user","content":"你好"}],"max_tokens":16}' \
  -w "\nhttp=%{http_code} time=%{time_total}s\n"
```

正常：秒级返回、有 content。7ms 空响应 = 后端没通；分钟级超时 = KV 端口/挂载问题，看第 8 节。

## 8. 启动卡住时的速查表（按日志关键词）

| 日志关键词 | 根因 | 处理 |
|---|---|---|
| `FileNotFoundError: mooncake(-d/-p).json` | 配置文件没放/没挂进容器 | 补文件，核对挂载 |
| `Address already in use`（zmq 或 8900） | 端口被占：残留进程/重复代理/kv_port 撞 RDMA 区间 | `ss -tlnp` 找占用者；kv_port 撞车挪 36000+ |
| `No available shared memory broadcast block` 连续刷 | worker 卡在初始化：master 连不上或 fabric 容量顶格 | 查 master 50099 + mooncake.json 的 master 地址 + segment 总量是否顶满 max_capacity |
| `Connection closed by peer`（gloo） | DP 组成员不一致（有 rank 没起来/已死） | 整组重启该层全部引擎 |
| master `Clients: 0` 长时间不动 | json 的 master_server_address 与实际端口不符 | 逐台核对 json（现配 50099） |
| `Worker failed with error '...'` | 取引号里的内容对上表 | — |

## 9. 启动顺序错了的表现（对照自查）

- 先 P 后 D：P 的请求在 KV 传输上挂住，180 秒超时、不报错 → 停 P，起完 D 再起 P
- 引擎先于 master：store 初始化静默重试 → 引擎表现为卡死 → 起 master 后整组重启引擎
- 两个代理并存：8900 报 address already in use 的是新起的，旧的还在服务 → 杀旧起新
