#!/bin/bash
# 固定参数矩阵批量压测示例（上游脚本的仓库内适配版：目录不再写死，跟着脚本走）
# 直接用仓库封装时不必跑这个，run_dsv41_lingqu_stress.sh / test_dsv41_pd_perf_accuracy.sh 更全

#-------------------------以下内容要修改------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
loca_dir="${SCRIPT_DIR}"
#结果存放
res_dir="${SCRIPT_DIR}/synthetic_dsv4"

#--------------------------------------------------


# 定义数组 (请求数 并发数 输入长度 输出长度 命中率),按照实际测试需求修改
param_size=(
"64 16 131072 1024 0.5"
"256 64 131072 1024 0.9"
"64 16 204800 1024 0.5"
"128 32 204800 1024 0.9"
)

# 测试结果目录
mkdir -p "$res_dir"
cd "$loca_dir"


# 遍历所有参数组合
for params in "${param_size[@]}"; do
    read -r all_size bat_size Input_lenth Output_lenth  repeat_rate <<< "$params"

    # 1、合成配置数据
	cd "$loca_dir"
    python3 aisbench_test.py --input_len $Input_lenth --output_len $Output_lenth --data_num $all_size --concurrency  $bat_size  --dataset_type prefix_cache --repeat_rate $repeat_rate --prefix_test  \
	 2>&1 | tee "${res_dir}/aisbench_results_${all_size}_${bat_size}_${Input_lenth}_${Output_lenth}_${repeat_rate}".log
	
    
    # 2、检查测试结果
    if [ $? -eq 0 ]; then
        echo "测试完成: 并发数 $bat_size 请求数: $all_size 输入: $Input_lenth 输出: $Output_lenth 命中率： $repeat_rate"
    else
        echo "测试失败: 并发数 $bat_size 请求数: $all_size 输入: $Input_lenth 输出: $Output_lenth 命中率： $repeat_rate"
    fi
done
