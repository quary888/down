#!/bin/bash
# 每行一个任务, 如果第一字符为 '#' 则跳过该任务

Q_script_dir=$(dirname "$0")
if ! Q_path=$(cd "$Q_script_dir" 2>/dev/null && pwd -P); then
    echo "获取脚本目录失败: $Q_script_dir" >&2
    exit 1
fi
Q_path="${Q_path%/}/"
Q_path_ini="${Q_path}进程守护.txt"
Q_lock="${Q_path}进程守护.lock"

# 多空格压缩成一个空格
# 函数说明:
#   标准化配置命令和进程命令行中的空白字符。
# 参数：
#   $1 (string): 待标准化的命令行。
# 返回：
#   标准化后的命令行字符串。
normalize_cmd() {
    local cmd="$1"
    printf '%s\n' "$cmd" | sed 's/^[ \t]*//;s/[ \t]*$//;s/[ \t][ \t]*/ /g'
}

# 函数说明:
#   获取本次执行的非阻塞互斥锁，避免同一时间重复扫描并启动任务。
# 参数：
#   无。
# 返回：
#   0 表示获取成功；1 表示获取锁失败；2 表示已有其他实例持有锁。
获取互斥锁() {
    if ! command -v flock >/dev/null 2>&1; then
        echo "获取进程守护锁失败：未找到 flock" >&2
        return 1
    fi

    if ! exec 9>"$Q_lock"; then
        echo "创建进程守护锁失败: $Q_lock" >&2
        return 1
    fi

    if ! flock -n 9; then
        return 2
    fi

    return 0
}

# 函数说明:
#   读取配置文件并清理 Windows 换行符。
# 参数：
#   无。
# 返回：
#   0 表示读取成功；非 0 表示配置文件创建或读取失败。
数据处理() {
    if [[ ! -f "$Q_path_ini" ]]; then
        if ! touch "$Q_path_ini"; then
            echo "创建配置文件失败: $Q_path_ini" >&2
            return 1
        fi
    fi

    if ! mapfile -t lines < "$Q_path_ini"; then
        echo "读取配置文件失败: $Q_path_ini" >&2
        return 1
    fi

    # 去除 Windows 回车符
    for i in "${!lines[@]}"; do
        lines[$i]="${lines[$i]%$'\r'}"
    done

    return 0
}

# 函数说明:
#   扫描一次当前进程，并启动配置中尚未运行的任务。
# 参数：
#   无。
# 返回：
#   0 表示本次扫描完成；非 0 表示扫描前置操作失败。
主函数() {
    # 统一运行环境，避免守护启动与手工 SSH 启动环境不一致
    if [[ -n "${PATH:-}" ]]; then
        export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"
    else
        export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    fi
    if [[ -z "${HOME}" ]]; then
        HOME=$(getent passwd "$(id -u)" | awk -F: '{print $6}')
        export HOME
    fi

    获取互斥锁
    local lock_status=$?
    if [[ $lock_status -eq 2 ]]; then
        return 0
    fi
    if [[ $lock_status -ne 0 ]]; then
        return 1
    fi

    if ! 数据处理; then
        return 1
    fi

    # 取得 ps 输出（带参数）
    if ! PS_RAW=$(ps -eo pid,ppid,user,args 2>/dev/null); then
        echo "获取进程信息失败" >&2
        return 1
    fi

    # 校验标题行，避免把错误输出或非预期格式当成进程列表
    PS_HEADER=$(printf '%s\n' "$PS_RAW" | awk 'NR == 1 { print $1; exit }')
    if [[ "$PS_HEADER" != "PID" ]]; then
        echo "获取信息失败" >&2
        return 1
    fi

    # 去掉标题行
    if ! PS_RAW=$(printf '%s\n' "$PS_RAW" | sed '1d'); then
        echo "处理进程信息失败" >&2
        return 1
    fi

    # 只保留 args（最后部分）
    if ! PS_ARGS=$(printf '%s\n' "$PS_RAW" | awk '{ $1=""; $2=""; $3=""; sub(/^[[:space:]]+/, ""); print }'); then
        echo "处理进程参数失败" >&2
        return 1
    fi

    # 将多空格标准化
    if ! PS_NORMALIZED=$(printf '%s\n' "$PS_ARGS" | sed 's/[ \t][ \t]*/ /g'); then
        echo "标准化进程参数失败" >&2
        return 1
    fi
    #echo $PS_NORMALIZED

    # 当前执行期间去重，避免重复配置项在同一份进程快照下重复启动。
    local seen_tasks=""

    for raw in "${lines[@]}"; do
        [[ "$raw" =~ ^#.* || -z "$raw" ]] && continue

        # 标准化配置项
        task_norm=$(normalize_cmd "$raw")
        [[ -z "$task_norm" ]] && continue

        # 配置中相同的标准化命令只处理一次。
        if grep -Fqx -- "$task_norm" <<< "$seen_tasks"; then
            continue
        fi
        seen_tasks+="$task_norm"$'\n'

        # 查找任务是否已存在
        if grep -Fqx -- "$task_norm" <<< "$PS_NORMALIZED"; then
            continue
        fi

        echo "启动任务: $raw"
        # 在脚本所在目录执行，确保相对路径与手工启动一致；不写日志文件
        nohup bash -lc "cd \"$Q_path\" && $raw" >/dev/null 2>&1 &
    done

    return 0
}

主函数
exit $?
