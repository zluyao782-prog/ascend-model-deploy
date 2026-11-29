#!/bin/bash
# ============================================================
# DeepSeek-V4.1-Flash 1P1D（2 台 A3、灵衢组网）性能 + 精度一键测试
#
# 流程: 环境自检 → 单请求冒烟 → 性能矩阵(全量) → 精度(AIME2025 等)
#
# 用法:
#   bash test_dsv41_pd_perf_accuracy.sh              # 性能 + 精度
#   bash test_dsv41_pd_perf_accuracy.sh perf         # 只压性能
#   bash test_dsv41_pd_perf_accuracy.sh accuracy     # 只跑精度（默认 aime2025）
#   bash test_dsv41_pd_perf_accuracy.sh accuracy aime2025 gpqa
#   HOST_PORT=8900 bash test_dsv41_pd_perf_accuracy.sh perf   # 临时改目标
#
# 依赖（都在 config.py / 性能矩阵脚本里配，本文件只读不写它们）:
#   config.py                        MODEL_NAME / MODEL_PATH / HOST_IP / HOST_PORT / POD_INFO
#   run_dsv41_pd_perf_matrix.py      RESULT_ROOT / TOOLS_DIR / TEST_CASES / CONCURRENCY ...
#
# 需要改本文件时看这里:
#   1) 精度 generation_kwargs → 下面 ACC_* 环境变量（默认 64k/8/1.0/0.95）
#   2) 数据集路径             → DATA_SRC_ROOT / DATA_DST_ROOT
#   3) aisbench model 配置     → ACCURACY_MODEL_CONFIG
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------- 可调项
# 默认用仓库内工具副本里的 config.py；现场在别的位置放了 config.py 时 CONFIG_PY= 覆盖
if [ -z "${CONFIG_PY:-}" ]; then
    if [ -f "${SCRIPT_DIR}/../aisbench_auto_tools_prefix/config.py" ]; then
        CONFIG_PY="${SCRIPT_DIR}/../aisbench_auto_tools_prefix/config.py"
    else
        CONFIG_PY="${SCRIPT_DIR}/config.py"
    fi
fi
# 性能矩阵脚本：留空则按候选名单自动找，找到第一个就用
PERF_MATRIX_PY="${PERF_MATRIX_PY:-}"

# aisbench 的 model 配置（每次跑精度前由本脚本重写）
ACCURACY_MODEL_CONFIG="${ACCURACY_MODEL_CONFIG:-/benchmark/ais_bench/benchmark/configs/models/vllm_api/vllm_api_stream_chat.py}"

# 数据集：宿主机路径 → 容器内 aisbench 路径
DATA_SRC_ROOT="${DATA_SRC_ROOT:-/data/dataset}"
DATA_DST_ROOT="${DATA_DST_ROOT:-/benchmark/ais_bench/datasets}"
SKIP_DATASET_PREP="${SKIP_DATASET_PREP:-0}"

# 精度参数（DSV4.1 推理模型：采样按官方 1.0/0.95，关 ignore_eos）
ACC_MAX_OUT_LEN="${ACC_MAX_OUT_LEN:-65536}"   # 只是上限；1P1D 上别开太大，失败重试代价高
ACC_BATCH_SIZE="${ACC_BATCH_SIZE:-8}"         # 并发请求数；P 侧 4 引擎 × 16 槽，8 足够稳
ACC_TEMPERATURE="${ACC_TEMPERATURE:-1.0}"
ACC_TOP_P="${ACC_TOP_P:-0.95}"
ACC_RETRY="${ACC_RETRY:-2}"

# ---------------------------------------------------------------- 数据集清单
# 宿主机上要有的目录名（跟 aisbench dataset 名不是一回事）
DATA_DIRS=(
    "aime2025"
    # "aime2026"
    # "gpqa"
    # "code_generation_lite"
    # "cmmlu"
)

# aisbench dataset 名（默认跑 aime2025；命令行传参可覆盖）
ACCURACY_DATASETS=(
    "aime2025_gen_0_shot_chat_prompt"
    # "aime2026_gen_0_shot_chat_prompt"
    # "gpqa_gen_0_shot_cot_chat_prompt"
    # "livecodebench_0_shot_chat_v6"
)

MODE="all"
[ $# -gt 0 ] && MODE="$1" && shift
case "${MODE}" in
    all | perf | accuracy) ;;
    *)
        echo "用法: bash $0 [all|perf|accuracy] [dataset ...]"
        exit 1
        ;;
esac
# 命令行给了 dataset 名就替换默认清单
if [ $# -gt 0 ]; then
    ACCURACY_DATASETS=("$@")
fi

# ---------------------------------------------------------------- 日志（先定路径再定义 log）
mkdir -p "${SCRIPT_DIR}/logs"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
MAIN_LOG="${SCRIPT_DIR}/logs/dsv41_full_test_${TIMESTAMP}.log"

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
    [ -f "${CONFIG_PY}" ] || die "找不到 ${CONFIG_PY}（用 CONFIG_PY=... 指定）"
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
PY
) || die "解析 config.py 失败"

    eval "${out}"

    MODEL_NAME="${CONF_MODEL_NAME}"
    MODEL_PATH="${CONF_MODEL_PATH}"
    HOST_IP="${HOST_IP:-${CONF_HOST_IP}}"       # 允许环境变量覆盖
    HOST_PORT="${HOST_PORT:-${CONF_HOST_PORT}}"
    POD_INFO="${CONF_POD_INFO}"
    DATASET_PATH="${CONF_DATASET_PATH}"

    log "config.py: MODEL_NAME=${MODEL_NAME}  MODEL_PATH=${MODEL_PATH}"
    log "目标服务: ${HOST_IP}:${HOST_PORT}   POD_INFO 条目: $(echo ${POD_INFO} | wc -w)"
}

# ---------------------------------------------------------------- 读矩阵脚本顶部常量
# 只 import 取属性；给 30s 上限，防止有人在模块级写 sleep/发请求把这里挂住
_dump_matrix_cfg() {
    local py="$1" summary="$2" guard=""
    command -v timeout >/dev/null 2>&1 && guard="timeout 30"
    ${guard} python3 - "${py}" "${summary}" <<'PY'
import importlib.util, os, shlex, sys
p = os.path.abspath(sys.argv[1])
summary_path = sys.argv[2]
sys.path.insert(0, os.path.dirname(p))
spec = importlib.util.spec_from_file_location("perf_matrix", p)
m = importlib.util.module_from_spec(spec)
err = None
try:
    spec.loader.exec_module(m)
except Exception as e:
    # 有些矩阵脚本在 import 阶段就干活，导不进来也不该让一键脚本挂掉
    err = e
    m = None

d = os.path.dirname(p)
root = getattr(m, "RESULT_ROOT", os.path.join(d, "outputs", "perf")) if m else os.path.join(d, "outputs", "perf")
tools = getattr(m, "TOOLS_DIR", d) if m else d
print("PERF_RESULT_DIR=" + shlex.quote(str(root)))
print("PERF_TOOL_DIR=" + shlex.quote(str(tools)))
print("PERF_MODEL_NAME=" + shlex.quote(str(getattr(m, "MODEL_NAME", "") if m else "")))

# 配置摘要写文件：多行 dict 也能完整展开，同时避免把源码行 grep 得七零八落
keys = ("MODEL_NAME", "TEST_TYPE", "DP", "PREFIX_CACHE", "DATASET_TYPE", "PREFIX_NUM",
        "REPEAT_RATE", "PREFIX_WARMUP", "TEST_CASES", "CONCURRENCY",
        "DATA_NUM_PER_CONCURRENCY", "REQUEST_RATE", "RESULT_ROOT")
try:
    with open(summary_path, "w") as f:
        if err is not None:
            f.write("# 加载 %s 失败: %r\n" % (p, err))
        else:
            for k in keys:
                if hasattr(m, k):
                    f.write("%-24s = %s\n" % (k, getattr(m, k)))
except Exception:
    pass
PY
}

# ---------------------------------------------------------------- 生成补丁副本
# 只覆盖 MODEL_NAME / RESULT_ROOT 两个模块级常量，原文件一个字不动；
# 副本放在源文件同目录（同名 .dsv41run.py），这样它的相对 import、__file__ 都还成立。
_patch_matrix() {
    local src="$1" model="$2" root="$3"
    local dst="${src%.py}.dsv41run.py"
    python3 - "${src}" "${dst}" "${model}" "${root}" <<'PY'
import os, re, sys
src, dst, model, root = sys.argv[1:5]
text = open(src, encoding="utf-8").read()
lines = text.splitlines(True)

# 结果目录尽量写成相对 TOOLS_DIR 的形式，脚本目录整体搬家时不会指回老路径
root_expr = repr(root)
try:
    rel = os.path.relpath(root, os.path.dirname(os.path.abspath(src)))
    if not rel.startswith("..") and "TOOLS_DIR" in text and re.search(r"^\s*import os\b", text, re.M):
        root_expr = "os.path.join(TOOLS_DIR, %r)" % rel.replace(os.sep, "/")
except Exception:
    pass

def keep_comment(old, new):
    # 原行尾有注释就带上，避免补丁副本看起来像被乱改
    i = old.find("#")
    return new + "  " + old[i:].strip() if i > 0 else new

done = set()
out = []
pat_model = re.compile(r"^(\s*)MODEL_NAME\s*=")
pat_root = re.compile(r"^(\s*)RESULT_ROOT\s*=")
for ln in lines:
    mm = pat_model.match(ln)
    if mm and "MODEL_NAME" not in done:
        out.append(keep_comment(ln, '%sMODEL_NAME = %r' % (mm.group(1), model)) + "\n")
        done.add("MODEL_NAME")
        continue
    mr = pat_root.match(ln)
    if mr and "RESULT_ROOT" not in done:
        out.append(keep_comment(ln, '%sRESULT_ROOT = %s' % (mr.group(1), root_expr)) + "\n")
        done.add("RESULT_ROOT")
        continue
    out.append(ln)

body = "".join(out)
for name, expr in (("RESULT_ROOT", root_expr), ("MODEL_NAME", repr(model))):
    if name not in done:
        # 原脚本里没有这个常量，追加到末尾（模块级，import 时就生效）
        body = body.rstrip("\n") + "\n\n%s = %s\n" % (name, expr)
        done.add(name + "+")

compile(body, dst, "exec")          # 生成后立刻语法自检，坏脚本不带进压测
open(dst, "w", encoding="utf-8", newline="\n").write(body)
print(dst)
PY
}

# ---------------------------------------------------------------- 找性能矩阵脚本并读它导出的路径
load_perf_script() {
    MATRIX_PATCHED=0
    if [ -z "${PERF_MATRIX_PY}" ]; then
        local f
        for f in run_dsv41_pd_perf_matrix.py run_dsv41_1p1d_perf_matrix.py \
            run_dsv41_pd1p1d_perf_matrix.py run_glm51_pd8_perf_matrix.py; do
            if [ -f "${SCRIPT_DIR}/${f}" ]; then
                PERF_MATRIX_PY="${SCRIPT_DIR}/${f}"
                break
            fi
        done
    fi
    if [ -z "${PERF_MATRIX_PY}" ] || [ ! -f "${PERF_MATRIX_PY}" ]; then
        # 只跑精度时不该因为缺矩阵脚本被拦住
        if [ "${MODE}" = "perf" ] || [ "${MODE}" = "all" ]; then
            die "找不到性能矩阵脚本（run_dsv41_pd_perf_matrix.py 之类），或用 PERF_MATRIX_PY=... 指定"
        fi
        PERF_RESULT_DIR="${SCRIPT_DIR}/outputs/perf"
        PERF_TOOL_DIR="${SCRIPT_DIR}"
        PERF_LOG_DIR="${SCRIPT_DIR}/logs"
        log "未找到性能矩阵脚本，仅精度模式继续"
        return 0
    fi

    local out
    out=$(_dump_matrix_cfg "${PERF_MATRIX_PY}" "${SCRIPT_DIR}/logs/matrix_config_${TIMESTAMP}.txt")

    if [ -z "${out}" ]; then
        log "WARNING: 读不出矩阵脚本的常量（导入超时或报错），按默认目录继续"
        PERF_RESULT_DIR="${SCRIPT_DIR}/outputs/perf"
        PERF_TOOL_DIR="${SCRIPT_DIR}"
        PERF_LOG_DIR="${SCRIPT_DIR}/logs"
        PERF_MODEL_NAME=""
        MATRIX_RUN_PY="${PERF_MATRIX_PY}"
        return 0
    fi

    eval "${out}"
    PERF_LOG_DIR="${SCRIPT_DIR}/logs"
    mkdir -p "${PERF_LOG_DIR}"
    MATRIX_RUN_PY="${PERF_MATRIX_PY}"

    # 只跑精度时不碰矩阵脚本（它的 MODEL_NAME 精度用不上）
    if [ "${MODE}" = "accuracy" ]; then
        log "性能矩阵: ${PERF_MATRIX_PY}"
        log "性能结果目录: ${PERF_RESULT_DIR}"
        return 0
    fi

    # ---------------------------------------------------------------- 这个矩阵脚本是给 DSV4.1 用的吗
    # 矩阵里的 MODEL_NAME 就是请求的 model 字段，vLLM 会校验；对不上就 404，请求全失败。
    local why=""
    if [ -n "${PERF_MODEL_NAME}" ] && [ "${PERF_MODEL_NAME}" != "${MODEL_NAME}" ]; then
        why="MODEL_NAME=${PERF_MODEL_NAME}，应为 ${MODEL_NAME}"
    fi
    case "${PERF_RESULT_DIR}" in
        *glm* | *GLM*)
            why="${why:+${why}；}RESULT_ROOT 还指向 GLM 的老目录"
            ;;
    esac

    if [ -z "${why}" ]; then
        log "性能矩阵: ${MATRIX_RUN_PY}"
        log "性能结果目录: ${PERF_RESULT_DIR}"
        return 0
    fi

    log "矩阵脚本和当前服务不匹配：${why}"

    if [ "${AUTO_PATCH_MATRIX:-1}" != "1" ]; then
        log "       改 ${PERF_MATRIX_PY##*/} 顶部的 MODEL_NAME=\"${MODEL_NAME}\" 与 RESULT_ROOT，"
        log "       或去掉 AUTO_PATCH_MATRIX=0 让脚本自己生成补丁副本"
        [ "${SKIP_MODEL_CHECK:-0}" = "1" ] && {
            log "       SKIP_MODEL_CHECK=1，按原样继续（大概率 404）"
            log "性能矩阵: ${MATRIX_RUN_PY}"
            log "性能结果目录: ${PERF_RESULT_DIR}"
            return 0
        }
        die "矩阵脚本未适配 DSV4.1，已中止"
    fi

    # 结果目录默认放到 results/dsv41-1p1d，可用 MATRIX_RESULT_ROOT 覆盖
    local new_root="${MATRIX_RESULT_ROOT:-${PERF_TOOL_DIR}/results/dsv41-1p1d}"
    local dst
    dst=$(_patch_matrix "${PERF_MATRIX_PY}" "${MODEL_NAME}" "${new_root}")
    if [ -z "${dst}" ] || [ ! -f "${dst}" ]; then
        die "生成补丁副本失败（${PERF_MATRIX_PY%.py}.dsv41run.py 写不进去？）"
    fi
    log "已生成补丁副本: ${dst}（原文件没动）"
    log "  MODEL_NAME → \"${MODEL_NAME}\"，RESULT_ROOT → \"${new_root}\""

    # 用补丁后的脚本重读一遍，日志和结果目录与实际跑的脚本保持一致
    MATRIX_RUN_PY="${dst}"
    MATRIX_PATCHED=1
    out=$(_dump_matrix_cfg "${dst}" "${SCRIPT_DIR}/logs/matrix_config_${TIMESTAMP}.txt")
    if [ -n "${out}" ]; then
        eval "${out}"
    fi
    log "性能矩阵: ${MATRIX_RUN_PY}"
    log "性能结果目录: ${PERF_RESULT_DIR}"
}

# ---------------------------------------------------------------- HTTP（不走代理）
http_get() {
    local url="$1" timeout="${2:-5}"
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
        curl -s --max-time "${timeout}" -o /dev/null -w '%{http_code}' "${url}" 2>/dev/null
}

# ---------------------------------------------------------------- 1. 服务可用性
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
    log "       1P1D 起服务顺序: 先 D 那台 decode，再 P 那台 prefill，最后 proxy"
    return 1
}

# ---------------------------------------------------------------- 1.5 服务端到底注册了什么模型名
# 压测和精度的 model 字段都取自 config.py；和 /v1/models 对不上时 vLLM 直接 404，
# 请求全失败但脚本不一定报错，所以在这里拦一道。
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
    log "       请求会 404 model does not exist。改 config.py 或矩阵脚本的 MODEL_NAME，"
    log "       或者核对启动命令里的 --served-model-name"
    [ "${SKIP_MODEL_CHECK:-0}" = "1" ] && {
        log "SKIP_MODEL_CHECK=1，忽略继续"
        return 0
    }
    return 1
}

# ---------------------------------------------------------------- 2. 各引擎就绪情况（PD 专用）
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
    log "后端就绪 ${ok}/${total}"
    if [ "${ok}" -eq 0 ]; then
        log "ERROR: 一个引擎都没起来，先看 docker logs <容器> | grep 'Application startup complete'"
        return 1
    fi
    [ "${bad}" -gt 0 ] && log "WARNING: 有 ${bad} 个引擎未就绪，压测结果会偏低（尤其 D 侧掉一个就少一路）"
    return 0
}

# ---------------------------------------------------------------- 3. 冒烟：证明 KV 通了
smoke_test() {
    log "========== 冒烟请求（验证 KV 传输，不只是代理 200） =========="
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

# ---------------------------------------------------------------- 4. 数据集
prepare_datasets() {
    [ "${SKIP_DATASET_PREP}" = "1" ] && {
        log "SKIP_DATASET_PREP=1，跳过数据集拷贝"
        return 0
    }
    log "========== 准备精度数据集 =========="
    local ds src dst
    for ds in "${DATA_DIRS[@]}"; do
        dst="${DATA_DST_ROOT}/${ds}"
        if [ -d "${dst}" ]; then
            log "已存在: ${dst}"
            continue
        fi
        src="${DATA_SRC_ROOT}/${ds}"
        if [ ! -d "${src}" ] && [ -n "${DATASET_PATH}" ] && [ -d "${DATASET_PATH}/${ds}" ]; then
            src="${DATASET_PATH}/${ds}"
        fi
        if [ -d "${src}" ]; then
            cp -r "${src}" "${dst}" && log "已拷贝: ${src} → ${dst}"
        else
            log "WARNING: 找不到数据集源目录（试过 ${DATA_SRC_ROOT}/${ds}），精度测试会因缺数据失败"
        fi
    done
}

# ================================================================
# Step 1: 性能矩阵
# ================================================================
run_performance_test() {
    log "========== 性能测试（全量矩阵） =========="
    local matrix_cfg="${SCRIPT_DIR}/logs/matrix_config_${TIMESTAMP}.txt"
    if [ -f "${matrix_cfg}" ]; then
        log "矩阵配置（${matrix_cfg}）:"
        tee -a "${MAIN_LOG}" <"${matrix_cfg}"
    else
        log "WARNING: 没拿到矩阵配置摘要（模块 import 失败？），直接跑，看日志"
    fi

    local perf_log="${PERF_LOG_DIR}/perf_matrix_${TIMESTAMP}.log"
    log "日志: ${perf_log}"

    cd "${PERF_TOOL_DIR}" || return 1
    set +e
    # -u：不加的话 stdout 被 tee 接走就是块缓冲，进度攒满 4KB 才落盘，看着像卡死
    # PERF_ARGS 透传，矩阵脚本支持 --case 之类参数时能挑子集跑
    # PERF_TIMEOUT>0 时给整轮加硬超时，卡在某个 case 上不会一直占着机器
    local runner=""
    if [ "${PERF_TIMEOUT:-0}" -gt 0 ] 2>/dev/null; then
        # TERM 先给一次机会收尾；-k 10 再没退就 KILL（Linux 上 python 能正常接 TERM 退出）
        runner="timeout -k 10 ${PERF_TIMEOUT}"
        log "已设置硬超时 ${PERF_TIMEOUT}s，超时会中断并保留已有结果"
    fi
    # shellcheck disable=SC2086
    ${runner} python3 -u "${MATRIX_RUN_PY:-${PERF_MATRIX_PY}}" ${PERF_ARGS:-} 2>&1 | tee "${perf_log}"
    local ret=${PIPESTATUS[0]}
    # 不恢复 errexit：本脚本全程自己判返回码，中途把 -e 打开会让后面的
    # `[ x ] && log ...` 这类单行判断意外中断脚本
    cd "${SCRIPT_DIR}" || true

    if [ "${ret}" -eq 124 ] || [ "${ret}" -eq 130 ]; then
        log "ERROR: 性能测试被超时中断（${PERF_TIMEOUT}s），日志最后一条停在这里："
        tail -n 3 "${perf_log}" | tee -a "${MAIN_LOG}"
        return 1
    fi
    if [ "${ret}" -ne 0 ]; then
        log "ERROR: 性能测试返回 ${ret}（日志尾部见下）"
        tail -n 20 "${perf_log}" | tee -a "${MAIN_LOG}"
        # 名字对不上导致的 404、连不上代理，都在这两行里露出来
        if grep -qiE 'model.*(not exist|not found)|404|Connection refused|Max retries' "${perf_log}"; then
            log "提示: 日志里出现了 404/连接失败，先核对 matrix 的 MODEL_NAME 与 ${MODEL_NAME} 是否一致"
        fi
        return 1
    fi
    log "性能测试完成，结果目录: ${PERF_RESULT_DIR}"
    return 0
}

# ================================================================
# Step 2: 精度
# ================================================================
write_accuracy_config() {
    # DSV4.1 精度模式：temperature/top_p 走采样，ignore_eos=False（推理链要能自己停）
    mkdir -p "$(dirname "${ACCURACY_MODEL_CONFIG}")" 2>/dev/null
    cat >"${ACCURACY_MODEL_CONFIG}" <<EOF
from ais_bench.benchmark.models import VLLMCustomAPIChatStream

models = [
    dict(
        attr="service",
        type=VLLMCustomAPIChatStream,
        abbr="vllm-api-stream-chat",
        path="${MODEL_PATH}",
        model="${MODEL_NAME}",
        request_rate=0,
        retry=${ACC_RETRY},
        host_ip="${HOST_IP}",
        host_port=${HOST_PORT},
        max_out_len=${ACC_MAX_OUT_LEN},
        batch_size=${ACC_BATCH_SIZE},
        generation_kwargs=dict(
            temperature=${ACC_TEMPERATURE},
            top_p=${ACC_TOP_P},
            ignore_eos=False,
        ),
    )
]
EOF
    # Python 语法自检，别等 ais_bench 启动才发现拼错
    python3 -c "import ast,sys;ast.parse(open(sys.argv[1]).read())" "${ACCURACY_MODEL_CONFIG}" ||
        die "生成的 ${ACCURACY_MODEL_CONFIG} 语法不合法"
    log "已写入精度配置: ${ACCURACY_MODEL_CONFIG}（max_out_len=${ACC_MAX_OUT_LEN} batch=${ACC_BATCH_SIZE} T=${ACC_TEMPERATURE} top_p=${ACC_TOP_P}）"
    cat "${ACCURACY_MODEL_CONFIG}" | tee -a "${MAIN_LOG}"
}

run_accuracy_test() {
    command -v ais_bench >/dev/null 2>&1 || {
        log "ERROR: 没有 ais_bench 命令（pip show ais-bench-benchmark 查一下装哪了）"
        return 1
    }
    write_accuracy_config

    local ds acc_log ret failed=0
    for ds in "${ACCURACY_DATASETS[@]}"; do
        log "========== 精度测试: ${ds} =========="
        acc_log="${PERF_LOG_DIR}/accuracy_${ds}_${TIMESTAMP}.log"
        cd "${PERF_TOOL_DIR}" || return 1
        set +e
        ais_bench \
            --models vllm_api_stream_chat \
            --datasets "${ds}" \
            --dump-eval-details \
            --debug 2>&1 | tee "${acc_log}"
        ret=${PIPESTATUS[0]}
        cd "${SCRIPT_DIR}" || true

        if [ "${ret}" -ne 0 ]; then
            failed=$((failed + 1))
            log "WARNING: ${ds} 返回 ${ret}（日志: ${acc_log}）"
        else
            log "${ds} 完成（日志: ${acc_log}）"
            # ais_bench 的汇总在 outputs/default/.../results 下，顺手标出来
            grep -E "accuracy|pass@|score" "${acc_log}" | tail -n 5 | tee -a "${MAIN_LOG}" || true
        fi
    done
    [ "${failed}" -gt 0 ] && return 1
    return 0
}

# ================================================================
# 主流程
# ================================================================
main() {
    log "========== DeepSeek-V4.1-Flash 1P1D 一键测试开始（mode=${MODE}） =========="
    load_config
    log "精度数据集: ${ACCURACY_DATASETS[*]}"
    load_perf_script

    check_service || die "服务不可用，先起 PD 再压"
    check_model_name || die "模型名对不上，压测必 404，先改 config.py 或矩阵脚本的 MODEL_NAME"
    check_backends || die "后端未就绪"
    smoke_test || die "冒烟失败，别继续压测"

    local rc_perf=0 rc_acc=0
    local t0 t1
    t0=$(date +%s)

    if [ "${MODE}" = "all" ] || [ "${MODE}" = "perf" ]; then
        run_performance_test || rc_perf=$?
        t1=$(date +%s)
        log "性能阶段耗时 $((t1 - t0))s"
    fi

    if [ "${MODE}" = "all" ] || [ "${MODE}" = "accuracy" ]; then
        prepare_datasets
        t0=$(date +%s)
        run_accuracy_test || rc_acc=$?
        t1=$(date +%s)
        log "精度阶段耗时 $((t1 - t0))s"
    fi

    log "========== 测试结束 =========="
    log "主日志:   ${MAIN_LOG}"
    log "性能日志: ${PERF_LOG_DIR}/perf_matrix_${TIMESTAMP}.log"
    log "精度日志: ${PERF_LOG_DIR}/accuracy_*_${TIMESTAMP}.log"
    log "性能结果: ${PERF_RESULT_DIR}"
    if [ "${MATRIX_PATCHED:-0}" = "1" ]; then
        log "矩阵补丁: ${MATRIX_RUN_PY}"
        log "          （由 ${PERF_MATRIX_PY##*/} 生成，原脚本没改；不想用就删掉这个 .dsv41run.py）"
    fi
    [ "${rc_perf}" -ne 0 ] && log "性能阶段: 失败(${rc_perf})" || log "性能阶段: 成功"
    [ "${MODE}" = "all" ] || [ "${MODE}" = "accuracy" ] && {
        [ "${rc_acc}" -ne 0 ] && log "精度阶段: 有数据集失败" || log "精度阶段: 成功"
    }

    # 顺手把汇总表尾巴打出来，省一次 find
    local sum
    sum=$(ls -t "${PERF_RESULT_DIR}"/*summary*.md 2>/dev/null | head -1)
    if [ -n "${sum}" ]; then
        log "性能汇总（${sum}）:"
        tail -n 20 "${sum}" | tee -a "${MAIN_LOG}"
    fi

    [ "${rc_perf}" -ne 0 ] || [ "${rc_acc}" -ne 0 ] && exit 1
    exit 0
}

main "$@"
