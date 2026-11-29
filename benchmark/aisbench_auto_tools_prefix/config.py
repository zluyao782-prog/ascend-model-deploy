# 数据集文件夹路径，需可访问(请使用绝对路径)
# 脚本会自动往这里生成合成数据集，先建好目录
DATASET_PATH = "/data/dataset"

# aisbench 工作路径, 为 git clone aisbench 后得到的 benchmark 目录的绝对路径
# 可通过命令 `pip show ais-bench-benchmark` 查询location
WORK_PATH = "/benchmark"

# 服务化配置的模型名称（= 部署侧 --served-model-name，见对应形态 config.env 的 SERVED_MODEL_NAME）
MODEL_NAME = "dsv41"
# 模型权重路径, 用于读取 tokenizer（与部署侧 MODEL_PATH 同一绝对路径）
MODEL_PATH = "/data/weights/DeepSeek-V4.1-Flash-1017-w4a8"
# 请求目的 IP（load_balance_proxy 所在节点）
HOST_IP = "192.168.0.11"
# 请求目的端口
HOST_PORT = "8900"

## 鉴权信息
API_KEY = ""

# 如果使用稳态测试请将该字段设置为 "stable_stage"
DEFAULT_PERFORMANCE_TEST = "default_perf"

# aisbench输出日志保存路径
OUTPUT_DIR = "./outputs/default"

# 各节点信息，格式为 ["{ip}:{port}"]
# 用于查询vllm metrics计算各个dp域的prefix cache命中率，不配置默认为HOST_IP:HOST_PORT
# ⚠ 以下是示例值，换现场必改：
#   PD 分离单开 prefix cache：只填 P 侧各 dp 域端口
#   开池化（Mooncake pool）：P、D 两侧的引擎都填
# POD_INFO = ["192.168.0.11:7100","192.168.0.11:7101","192.168.0.11:7102","192.168.0.11:7103"]
POD_INFO = []
