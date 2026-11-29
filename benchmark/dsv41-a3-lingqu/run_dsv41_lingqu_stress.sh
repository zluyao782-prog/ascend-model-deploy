#!/bin/bash
# ============================================================
# DeepSeek-V4.1-Flash A3 灵衢组网（4P8D）aisbench 压测一键脚本
#
# 拓扑（对应 config.py 的 POD_INFO）:
#   Prefill: 4 引擎  192.168.0.11:7100-7103（4 DP）
#   Decode : 8 引擎  192.168.0.21:7100-7107（8 DP）
#   代理   : 192.168.0.11:8900
#
# 流程: 读 config.py → 服务/模型名/后端/冒烟检查 → 调 aisbench_auto_tools_prefix 压测 → 汇总
#
# 用法:
#   bash run_dsv41_lingqu_stress.sh                    # 按 config.py 默认模式压测（default_perf）
#   bash run_dsv41_lingqu_stress.sh stable_stage       # 稳态测试
#   bash run_dsv41_lingqu_stress.sh default_perf --xxx # 后面的参数原样透传给压测工具
#   CONFIG_PY=/path/to/config.py bash run_dsv41_lingqu_stress.sh
#   HOST_IP=192.168.0.11 HOST_PORT=8900 bash run_dsv41_lingqu_stress.sh
#
# 需要改本文件时看这里:
#   1) 工具目录/入口不对   → TOOL_DIR / ENTRY_PY（找不到入口时脚本会把目录里的 .py 列出来）
#   2) 传参方式不一样      → run_tool 里那一条 python3 命令，改完直接跑
#   3) 只想跳过检查直接压  → SKIP_CHECKS=1
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- 可调项
# 压测工具目录（aisbench_auto_tools_prefix，config.py 就在里面）
# 默认用仓库内副本 benchmark/aisbench_auto_tools_prefix；现场在 /data/model 有老拷贝时 TOOL_DIR= 覆盖
_REPO_TOOL_DIR="$(cd "${SCRIPT_DIR}/../aisbench_auto_tools_prefix" 2>/dev/null && pwd)"
TOOL_DIR="${TOOL_DIR:-${_REPO_TOOL_DIR:-/data/model/AISbench/aisbench_auto_tools_prefix}}"
# config.py 路径，默认取工具目录下的
CONFIG_PY="${CONFIG_PY:-${TOOL_DIR}/config.py}"
# 工具入口脚本；留空则按候选名单自动找
ENTRY_PY="${ENTRY_PY:-}"

# 压测模式: default_perf（默认）/ stable_stage（稳态）
# 命令行第一个参数可覆盖；config.py 里 DEFAULT_PERFORMANCE_TEST 只作兜底默认值
MODE="${MODE:-}"

# 整轮硬超时（秒），0 = 不限。卡死时保证机器能交出去
PERF_TIMEOUT="${PERF_TIMEOUT:-0}"

# 1 = 跳过服务/后端/冒烟检查直接压（服务刚验过想省时间时用）
SKIP_CHECKS="${SKIP_CHECKS:-0}"

# ---------------------------------------------------------------- 日志
LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "${LOG_DIR}"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
MAIN_LOG="${LOG_DIR}/dsv41_lingqu_stress_${TIMESTAMP}.log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "${MAIN_LOG}"
}

die() {
    log "ERROR: $*"
    log "主日志: ${MAIN_LOG}"
    exit 1
}

# ---------------------------------------------------------------- 读 config.py
load_config() {
    [ -f "${CONFIG_PY}" ] || die "找不到 ${CONFIG_PY}（用 CONFIG_PY=... 或 TOOL_DIR=... 指定）"
    command -v python3 >/dev/null 2>&1 || die "没有 python3"

    local out
    out=$(python3 - "${CONFIG_PY}" <<'PY'
import shlex, sys, os
cfg = os.path.abspath(sys.argv[1])
sys.path.insert(0, os.path.dirname(cfg))

def emit(k, v):
    print("CONF_%s=%s" % (k, shlex.quote(str(v))))

try:
    import importlib.util
    spec = importlib.util.spec_from_file_location("bench_cfg", cfg)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
except Exception as e:
    sys.stderr.write("读取 config.py 失败: %r\n" % (e,))
    sys.exit(1)

for k in ("MODEL_NAME", "MODEL_PATH", "HOST_IP"):
    if not hasattr(m, k):
        sys.stderr.write("config.py 缺 %s\n" % k)
        sys.exit(1)
    emit(k, getattr(m, k))

emit("HOST_PORT", getattr(m, "HOST_PORT", 8900))
emit("POD_INFO", " ".join(getattr(m, "POD_INFO", []) or []))
emit("DATASET_PATH", getattr(m, "DATASET_PATH", ""))
emit("WORK_PATH", getattr(m, "WORK_PATH", ""))
emit("OUTPUT_DIR", getattr(m, "OUTPUT_DIR", ""))
emit("DEFAULT_PERF", getattr(m, "DEFAULT_PERFORMANCE_TEST", "default_perf"))
PY
) || die "解析 config.py 失败"

    eval "${out}"

    MODEL_NAME="${CONF_MODEL_NAME}"
    MODEL_PATH="${CONF_MODEL_PATH}"
    HOST_IP="${HOST_IP:-${CONF_HOST_IP}}"           # 环境变量优先
    HOST_PORT="${HOST_PORT:-${CONF_HOST_PORT}}"
    POD_INFO="${CONF_POD_INFO}"
    DATASET_PATH="${CONF_DATASET_PATH}"
    WORK_PATH="${CONF_WORK_PATH}"
    OUTPUT_DIR="${CONF_OUTPUT_DIR}"
    [ -z "${MODE}" ] && MODE="${1:-${CONF_DEFAULT_PERF}}"

    log "config.py: MODEL_NAME=${MODEL_NAME}"
    log "           MODEL_PATH=${MODEL_PATH}"
    log "目标服务: ${HOST_IP}:${HOST_PORT}   POD_INFO 条目: $(echo ${POD_INFO} | wc -w)"
    log "压测模式: ${MODE}   数据集: ${DATASET_PATH}"
}

# ---------------------------------------------------------------- 找工具入口
find_entry() {
    [ -d "${TOOL_DIR}" ] || die "压测工具目录不存在: ${TOOL_DIR}"

    if [ -z "${ENTRY_PY}" ]; then
        local f
        for f in main.py run.py aisbench_auto.py auto_tools.py run_auto.py benchmark.py; do
            if [ -f "${TOOL_DIR}/${f}" ]; then
                ENTRY_PY="${TOOL_DIR}/${f}"
                break
            fi
        done
    fi
    if [ -z "${ENTRY_PY}" ] || [ ! -f "${ENTRY_PY}" ]; then
        log "ERROR: 在 ${TOOL_DIR} 里没找到工具入口（试过 main.py / run.py / aisbench_auto.py 等）"
        log "目录下的 .py 文件:"
        ls -1 "${TOOL_DIR}"/*.py 2>/dev/null | sed 's/^/  /' | tee -a "${MAIN_LOG}"
        log "确认入口后用 ENTRY_PY=/绝对路径/xxx.py bash $0 重跑"
        exit 1
    fi
    log "工具入口: ${ENTRY_PY}"
}

# ---------------------------------------------------------------- 环境自检（一次做完）
check_env() {
    log "========== 环境自检 =========="
    local miss=0
    [ -d "${DATASET_PATH}" ] || { log "WARNING: 数据集目录不存在: ${DATASET_PATH}"; miss=1; }
    [ -d "${WORK_PATH}" ] || { log "WARNING: aisbench 工作路径不存在: ${WORK_PATH}"; miss=1; }
    [ -d "${MODEL_PATH}" ] || { log "WARNING: 模型权重路径不存在: ${MODEL_PATH}（读 tokenizer 用）"; miss=1; }
    [ "${miss}" -eq 0 ] && log "数据集 / aisbench / 权重路径都在"
}

# ---------------------------------------------------------------- HTTP（不走代理）
http_get() {
    local url="$1" timeout="${2:-5}"
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        curl -s --max-time "${timeout}" -o /dev/null -w '%{http_code}' "${url}" 2>/dev/null
}

# ---------------------------------------------------------------- 服务可用性
check_service() {
    log "========== 检查代理服务 ${HOST_IP}:${HOST_PORT} =========="
    local code
    for path in /health /healthcheck /v1/models; do
        code=$(http_get "http://${HOST_IP}:${HOST_PORT}${path}" 5)
        if [ "${code}" = "200" ]; then
            log "服务可用（${path} → 200）"
            return 0
        fi
    done
    log "ERROR: ${HOST_IP}:${HOST_PORT} 不可达（/health、/healthcheck、/v1/models 都没有 200）"
    log "       灵衢 4P8D 起服务顺序: 先 D 那台 decode，再 P 那台 prefill，最后 proxy"
    return 1
}

# ---------------------------------------------------------------- 模型名对得上吗
check_model_name() {
    local body ids
    body=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        curl -s --max-time 5 "http://${HOST_IP}:${HOST_PORT}/v1/models" 2>/dev/null)
    ids=$(printf '%s' "${body}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(" ".join(m.get("id", "") for m in d.get("data", [])))
except Exception:
    print("")
' 2>/dev/null)

    if [ -z "${ids}" ]; then
        log "WARNING: /v1/models 没返回模型列表，跳过模型名校验（代理可能不透传）"
        return 0
    fi
    log "服务端注册的模型名: ${ids}"
    case " ${ids} " in
        *" ${MODEL_NAME} "*)
            log "模型名匹配: ${MODEL_NAME}"
            return 0
            ;;
    esac
    log "ERROR: config.py 的 MODEL_NAME=${MODEL_NAME} 不在服务端列表里（${ids}）"
    log "       请求会 404 model does not exist，压测必失败。改 config.py 的 MODEL_NAME"
    return 1
}

# ---------------------------------------------------------------- 各引擎就绪（PD 专用）
check_backends() {
    [ -n "${POD_INFO}" ] || {
        log "WARNING: config.py 没配 POD_INFO，跳过引擎逐个探测"
        return 0
    }
    log "========== 逐个探测后端引擎 =========="
    local ok=0 bad=0 total=0 hp code
    for hp in ${POD_INFO}; do
        total=$((total + 1))
        code=$(http_get "http://${hp}/health" 3)
        if [ "${code}" = "200" ]; then
            ok=$((ok + 1))
        else
            bad=$((bad + 1))
            log "  未就绪: ${hp} (http ${code:-timeout})"
        fi
    done
    log "后端就绪 ${ok}/${total}（P 侧 4 + D 侧 8 = 12 个引擎）"
    if [ "${ok}" -eq 0 ]; then
        log "ERROR: 一个引擎都没起来，先看 docker logs <容器> | grep 'Application startup complete'"
        return 1
    fi
    [ "${bad}" -gt 0 ] && log "WARNING: 有 ${bad} 个引擎未就绪，压测结果会偏低（D 侧掉一个就少一路 decode）"
    return 0
}

# ---------------------------------------------------------------- 冒烟：证明 KV 通了
smoke_test() {
    log "========== 冒烟请求（验证 P→D KV 传输，不只是代理 200） =========="
    local body resp code t file
    file="$(mktemp)"
    body=$(python3 -c 'import json,sys;print(json.dumps({"model":sys.argv[1],"prompt":"你好，简单介绍一下你自己","max_tokens":16},ensure_ascii=False))' "${MODEL_NAME}")
    resp=$(env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        curl -sS --max-time 180 -o "${file}" -w '%{http_code} %{time_total}' \
        -H 'Content-Type: application/json' -d "${body}" \
        "http://${HOST_IP}:${HOST_PORT}/v1/completions" 2>&1)
    code="${resp%% *}"
    t="${resp##* }"

    if [ "${code}" = "200" ]; then
        log "冒烟通过，耗时 ${t}s"
        head -c 400 "${file}" >>"${MAIN_LOG}"
        echo "" >>"${MAIN_LOG}"
        rm -f "${file}"
        return 0
    fi
    log "ERROR: 冒烟失败 http=${code} 耗时=${t}s"
    log "响应片段: $(head -c 400 "${file}")"
    log "请求挂住/超时基本是 KV 端口没放开：P/D 之间 7100-7115、12321、30000-30003、30100-30115"
    rm -f "${file}"
    return 1
}

# ---------------------------------------------------------------- 压测
run_tool() {
    log "========== 压测开始（mode=${MODE}） =========="
    local perf_log="${LOG_DIR}/stress_${MODE}_${TIMESTAMP}.log"
    log "日志: ${perf_log}"
    log "输出目录（config.py OUTPUT_DIR）: ${OUTPUT_DIR}"

    cd "${TOOL_DIR}" || return 1
    set +e
    # -u：不加的话 stdout 被 tee 接走就是块缓冲，进度攒满 4KB 才落盘，看着像卡死
    # 传参方式按现场工具实际为准；不是 --test-type 就改这一条命令
    local runner=""
    if [ "${PERF_TIMEOUT}" -gt 0 ] 2>/dev/null; then
        runner="timeout -k 10 ${PERF_TIMEOUT}"
        log "已设置硬超时 ${PERF_TIMEOUT}s，超时会中断并保留已有结果"
    fi
    # shellcheck disable=SC2086
    ${runner} python3 -u "${ENTRY_PY}" --test-type "${MODE}" ${EXTRA_ARGS:-} 2>&1 | tee "${perf_log}"
    local ret=${PIPESTATUS[0]}
    cd "${SCRIPT_DIR}" || true

    if [ "${ret}" -eq 124 ] || [ "${ret}" -eq 130 ]; then
        log "ERROR: 压测被超时中断（${PERF_TIMEOUT}s），日志最后一条停在这里："
        tail -n 3 "${perf_log}" | tee -a "${MAIN_LOG}"
        return 1
    fi
    if [ "${ret}" -ne 0 ]; then
        log "ERROR: 压测返回 ${ret}（日志尾部见下）"
        tail -n 20 "${perf_log}" | tee -a "${MAIN_LOG}"
        if grep -qiE 'model.*(not exist|not found)|404|Connection refused|Max retries' "${perf_log}"; then
            log "提示: 日志里有 404/连接失败，先核对 config.py 的 MODEL_NAME=${MODEL_NAME} 与服务端是否一致"
        fi
        return 1
    fi
    log "压测完成，结果目录: ${OUTPUT_DIR}"
    return 0
}

# ---------------------------------------------------------------- 汇总
show_summary() {
    log "========== 汇总 =========="
    local sum
    sum=$(ls -t "${OUTPUT_DIR}"/*summary* "${OUTPUT_DIR}"/*/*.md 2>/dev/null | head -1)
    if [ -n "${sum}" ]; then
        log "结果汇总（${sum}）:"
        tail -n 30 "${sum}" | tee -a "${MAIN_LOG}"
    else
        log "没找到汇总文件，去 ${OUTPUT_DIR} 下找最新一次的结果"
    fi
    log "主日志: ${MAIN_LOG}"
    log "压测日志: ${LOG_DIR}/stress_${MODE}_${TIMESTAMP}.log"
}

# ================================================================
# 主流程
# ================================================================
main() {
    log "========== DeepSeek-V4.1-Flash 灵衢 4P8D 压测开始 =========="
    load_config "$@"
    EXTRA_ARGS=""
    if [ "$#" -gt 1 ]; then
        shift 1
        EXTRA_ARGS="$*"   # 第一个参数是模式，其余原样透传给压测工具
    fi

    find_entry
    check_env

    if [ "${SKIP_CHECKS}" != "1" ]; then
        check_service   || die "服务不可用，先起 PD 再压"
        check_model_name || die "模型名对不上，压测必 404，先改 config.py 的 MODEL_NAME"
        check_backends  || die "后端未就绪"
        smoke_test      || die "冒烟失败，别继续压测"
    else
        log "SKIP_CHECKS=1，跳过服务/后端/冒烟检查"
    fi

    local t0 t1 rc=0
    t0=$(date +%s)
    run_tool || rc=$?
    t1=$(date +%s)
    log "压测阶段耗时 $((t1 - t0))s"

    show_summary
    [ "${rc}" -ne 0 ] && log "压测阶段: 失败(${rc})" || log "压测阶段: 成功"
    exit "${rc}"
}

main "$@"
