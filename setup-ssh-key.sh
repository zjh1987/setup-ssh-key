#!/usr/bin/env bash
# =============================================================================
# 一键配置 Linux -> Linux/NAS 的 SSH 密钥免密登录（幂等，可重复执行）
# 与 Windows 版 setup-ssh-key.ps1 功能对齐：
#   1. 检查/生成 ed25519 SSH 密钥对（默认 ~/.ssh/id_ed25519，已有则跳过）
#   2. 将公钥安全追加到远端 ~/.ssh/authorized_keys（自动去重、自动设置权限）
#   3. 可选写入 ~/.ssh/config 别名（如 --alias nas，之后直接 ssh nas 即可连接）
#   4. 自动验证免密登录是否生效（BatchMode 测试，不会卡在密码提示）
#   5. --remove 反向清除：从远端移除本机公钥断开免密，可选清理别名
#   0. 不带参数运行：进入交互式向导
# 适用：Debian/Ubuntu/CentOS/Arch/树莓派 -> 任何 OpenSSH 服务端（含 NAS）
#
# 用法：
#   ./setup-ssh-key.sh                                   # 交互式向导
#   ./setup-ssh-key.sh admin@192.168.1.100
#   ./setup-ssh-key.sh admin@192.168.1.100 -a nas        # 写入别名 nas
#   ./setup-ssh-key.sh admin@192.168.1.100 -r            # 断开免密
#   ./setup-ssh-key.sh admin@192.168.1.100 -r -a nas     # 断开免密并删除别名
#   ./setup-ssh-key.sh admin@192.168.1.100 -f            # 重新生成密钥对
#   ./setup-ssh-key.sh admin@192.168.1.100 -P "口令"     # 用口令保护私钥
#
# 选项：
#   -p, --port <端口>        SSH 端口（默认 22）
#   -k, --key <路径>         私钥路径（默认 ~/.ssh/id_ed25519）
#   -P, --passphrase <口令>  私钥口令（可选，保护私钥本身）
#   -a, --alias <别名>       SSH config 别名（可选）
#   -f, --force              强制删除旧密钥并重新生成
#   -r, --remove             断开免密：从远端移除本机公钥
#   -h, --help               显示本帮助
# =============================================================================

set -u

# ------------------------- 输出着色（非终端时自动关闭） -------------------------
if [ -t 1 ]; then
    C_STEP=$'\033[36m'; C_OK=$'\033[32m'; C_ERR=$'\033[31m'
    C_WARN=$'\033[33m'; C_DIM=$'\033[90m'; C_WHITE=$'\033[37m'; C_OFF=$'\033[0m'
else
    C_STEP=''; C_OK=''; C_ERR=''; C_WARN=''; C_DIM=''; C_WHITE=''; C_OFF=''
fi

step()  { printf '%s[..]%s %s\n'  "$C_STEP" "$C_OFF" "$1"; }
ok()    { printf '%s[OK]%s %s\n'  "$C_OK"   "$C_OFF" "$1"; }
err()   { printf '%s[X ]%s %s\n'  "$C_ERR"  "$C_OFF" "$1"; }
dim()   { printf '%s     %s%s\n'  "$C_DIM"  "$1"     "$C_OFF"; }
warnln(){ printf '%s     %s%s\n'  "$C_WARN" "$1"     "$C_OFF"; }

usage() {
    sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

# ------------------------- 参数解析 -------------------------
TARGET='' PORT=22 KEYPATH='' PASSPHRASE='' ALIAS='' FORCE=0 REMOVE=0

while [ $# -gt 0 ]; do
    case "$1" in
        -p|--port)        PORT="$2"; shift 2 ;;
        -k|--key)         KEYPATH="$2"; shift 2 ;;
        -P|--passphrase)  PASSPHRASE="$2"; shift 2 ;;
        -a|--alias)       ALIAS="$2"; shift 2 ;;
        -f|--force)       FORCE=1; shift ;;
        -r|--remove)      REMOVE=1; shift ;;
        -h|--help)        usage ;;
        -*)               err "未知选项：$1（-h 查看帮助）"; exit 1 ;;
        *)                TARGET="$1"; shift ;;
    esac
done

# ------------------------- 0. 交互式向导（无目标账号时给出友好提示） ---------
if [ -z "$TARGET" ]; then
    printf '\n'
    printf '%s============== SSH 密钥免密管理向导 ==============%s\n' "$C_STEP" "$C_OFF"
    printf '  [1] 配置免密登录（默认，可重复执行不会重复添加）\n'
    printf '  [2] 断开免密登录（从远端移除本机公钥，恢复密码登录）\n\n'
    printf '请选择操作 [1/2]（直接回车默认 1）: '
    read -r mode
    [ "${mode:-}" = "2" ] && REMOVE=1
    printf '\n'
    printf '请输入目标账号（格式：用户名@IP，例如 admin@192.168.1.100）: '
    read -r TARGET
fi

if ! printf '%s' "$TARGET" | grep -Eq '^[^@[:space:]]+@[^@[:space:]]+$'; then
    err "参数格式应为 用户名@IP，例如 admin@192.168.1.100"
    exit 1
fi
if ! command -v ssh >/dev/null 2>&1; then
    err "未找到 ssh 命令。请先安装 OpenSSH 客户端（如：sudo apt install openssh-client）后重试。"
    exit 1
fi

USER_NAME=${TARGET%%@*}

# ------------------------- 统一封装 ssh 远程调用 -------------------------
# 1) stderr 一并捕获（首次连接必有的 "Warning: Permanently added ..." 不影响判断）
# 2) 兼容极老版本 OpenSSH：不支持 StrictHostKeyChecking=accept-new 时自动降级重试
# 结果存入全局 SSH_OUT / SSH_RC
SSH_OUT=''; SSH_RC=0
EXTRA_OPTS=()

ssh_call() {
    # 用法: ssh_call "远程命令"   （额外选项放在数组 EXTRA_OPTS 中）
    local cmd="$1"
    SSH_OUT=$(ssh "${EXTRA_OPTS[@]}" -p "$PORT" -o 'StrictHostKeyChecking=accept-new' "$TARGET" "$cmd" 2>&1)
    SSH_RC=$?
    if [ "$SSH_RC" -ne 0 ] && printf '%s' "$SSH_OUT" | grep -qE 'Bad configuration option|unknown option'; then
        SSH_OUT=$(ssh "${EXTRA_OPTS[@]}" -p "$PORT" -o 'StrictHostKeyChecking=no' "$TARGET" "$cmd" 2>&1)
        SSH_RC=$?
    fi
}

# 从 ~/.ssh/config 中删除指定 Host 别名区块（幂等：别名不存在则不做任何修改）
remove_ssh_config_alias() {
    local cfg="$HOME/.ssh/config"
    [ -f "$cfg" ] || return 0
    local tmp
    tmp=$(mktemp)
    awk -v alias="$ALIAS" '
        $1 == "Host" && $2 == alias && NF == 2 { skip = 1; changed = 1; next }
        skip && $1 == "Host" { skip = 0 }
        !skip { print }
        END { exit !changed }
    ' "$cfg" > "$tmp" || { rm -f "$tmp"; return 0; }
    cat "$tmp" > "$cfg" && rm -f "$tmp"
    ok "SSH config 别名已删除：ssh $ALIAS 不再可用"
}

# 家目录缺失/不可写的精准提示（最常见于未启用"用户家目录"的 NAS）
hint_home_dir() {
    warnln "★ 检测到远端家目录缺失/不可写：请先用 NAS 管理员账号执行（一次性）："
    warnln "  sudo mkdir -p /home/$USER_NAME/.ssh; sudo chown -R $USER_NAME /home/$USER_NAME; sudo chmod 700 /home/$USER_NAME/.ssh"
}

# ------------------------- 1. 生成/复用本地密钥（幂等） -------------------------
SSH_DIR="$HOME/.ssh"
mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
[ -n "$KEYPATH" ] || KEYPATH="$SSH_DIR/id_ed25519"
PUB_PATH="$KEYPATH.pub"

if [ -f "$KEYPATH" ] && [ "$FORCE" -eq 0 ]; then
    ok "本地密钥已存在：$KEYPATH（跳过生成，幂等）"
elif [ "$REMOVE" -eq 0 ]; then
    if [ "$FORCE" -eq 1 ] && [ -f "$KEYPATH" ]; then
        step "--force：删除旧密钥对并重新生成"
        rm -f "$KEYPATH" "$PUB_PATH"
    fi
    step "生成 ed25519 密钥对：$KEYPATH"
    # bash 下空口令用 -N '' 可正确传递，无 Windows PowerShell 5.1 的空参数丢失问题
    if ! ssh-keygen -q -t ed25519 -N "$PASSPHRASE" -C "$(whoami)@$(hostname)" -f "$KEYPATH"; then
        err "配置中止：ssh-keygen 生成密钥失败"
        exit 1
    fi
    ok "密钥对生成完成"
fi

# 解析公钥内容（取 keyType 与 keyMaterial，二者均不含空格/引号，可安全拼入远程命令）
if [ ! -f "$PUB_PATH" ]; then
    if [ "$REMOVE" -eq 1 ]; then
        err "配置中止：本机不存在公钥 $PUB_PATH，远端不可能配置过本机免密，无需断开"
    else
        err "配置中止：公钥文件不存在：$PUB_PATH"
    fi
    exit 1
fi
read -r KEY_TYPE KEY_MATERIAL _ < "$PUB_PATH"
if [ -z "$KEY_MATERIAL" ]; then
    err "配置中止：公钥内容异常：$PUB_PATH"
    exit 1
fi

# ------------------------- 1b. --remove：断开免密（预检 -> 移除 -> 复检 三段式验证） ---------
if [ "$REMOVE" -eq 1 ]; then
    # 预检：当前免密是否生效（BatchMode 模式，不输密码、不会卡住）
    step "预检当前免密状态（BatchMode 模式，不会要求密码）..."
    EXTRA_OPTS=(-o 'BatchMode=yes' -o 'ConnectTimeout=8')
    ssh_call 'echo SSH_OK'
    WAS_WORKING=0; [ "$SSH_RC" -eq 0 ] && WAS_WORKING=1
    if [ "$WAS_WORKING" -eq 1 ]; then
        ok "当前免密登录生效中，开始移除公钥（无需密码）"
    else
        printf '%s[..]%s 当前免密未生效（此前公钥可能未安装成功）。如需清理远端公钥可继续（将要求输入一次密码）\n' "$C_STEP" "$C_OFF"
        printf '%s\n' "$SSH_OUT" | while IFS= read -r line; do dim "$line"; done
    fi

    step "从 $TARGET 移除本机公钥"
    EXTRA_OPTS=()
    ssh_call "umask 077; if [ -f ~/.ssh/authorized_keys ] && grep -qF $KEY_MATERIAL ~/.ssh/authorized_keys; then grep -vF $KEY_MATERIAL ~/.ssh/authorized_keys > ~/.ssh/authorized_keys.tmp; mv -f ~/.ssh/authorized_keys.tmp ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; echo RESULT=KEY_REMOVED; else echo RESULT=KEY_NOT_FOUND; fi"
    printf '%s\n' "$SSH_OUT" | while IFS= read -r line; do dim "$line"; done
    if [ "$SSH_RC" -ne 0 ]; then
        err "远端移除失败（exit=$SSH_RC）"
        if printf '%s' "$SSH_OUT" | grep -qE 'Could not chdir to home directory|Permission denied|No such file or directory'; then
            hint_home_dir
        fi
        warnln "其他常见原因：IP/端口/账号错误、NAS 不在线、密码输入错误"
        exit 1
    fi
    if printf '%s' "$SSH_OUT" | grep -q 'RESULT=KEY_REMOVED'; then
        # 复检：移除后免密应当失效
        step "复检免密是否已断开（BatchMode 模式）..."
        EXTRA_OPTS=(-o 'BatchMode=yes' -o 'ConnectTimeout=8')
        ssh_call 'echo SSH_OK'
        if [ "$SSH_RC" -eq 0 ]; then
            err "公钥已从默认位置移除，但免密仍然生效！可能原因："
            warnln "- NAS 的 sshd 使用自定义 AuthorizedKeysFile 路径（检查远端 /etc/ssh/sshd_config）"
            warnln "- 远端还配置了本机的其他公钥（如 authorized_keys2）"
        else
            ok "已验证：免密登录已断开（BatchMode 预检不再通过），后续 SSH 将恢复密码登录"
        fi
    else
        if [ "$WAS_WORKING" -eq 1 ]; then
            err "默认位置未找到本机公钥，但免密仍生效：公钥可能配置在 NAS 的自定义位置"
            warnln "请检查远端 /etc/ssh/sshd_config 中 AuthorizedKeysFile 的设置"
        else
            ok "远端没有本机公钥，且免密本来未生效——无需断开，当前已是密码登录"
        fi
    fi
    [ -n "$ALIAS" ] && remove_ssh_config_alias
    printf '\n%s  补充说明：%s\n' "$C_WHITE" "$C_OFF"
    printf '%s    - 本机密钥对已保留（可能被其他服务器使用）。如确认不再需要，可手动删除：%s\n' "$C_DIM" "$C_OFF"
    printf '%s      rm -f "%s" "%s"%s\n' "$C_DIM" "$KEYPATH" "$PUB_PATH" "$C_OFF"
    exit 0
fi

# ------------------------- 2. 将公钥安装到远端（一次 ssh 调用，只需输入一次密码） ---------
step "将公钥安装到 $TARGET（首次会要求输入一次密码）"
EXTRA_OPTS=()
ssh_call "umask 077; mkdir -p ~/.ssh; chmod 700 ~/.ssh; if grep -qF $KEY_MATERIAL ~/.ssh/authorized_keys 2>/dev/null; then echo RESULT=ALREADY_EXISTS; else echo $KEY_TYPE $KEY_MATERIAL >> ~/.ssh/authorized_keys && echo RESULT=KEY_ADDED; fi; chmod 600 ~/.ssh/authorized_keys"
printf '%s\n' "$SSH_OUT" | while IFS= read -r line; do dim "$line"; done
if [ "$SSH_RC" -ne 0 ]; then
    err "公钥安装失败（exit=$SSH_RC）"
    if printf '%s' "$SSH_OUT" | grep -qE 'Could not chdir to home directory|Permission denied|No such file or directory'; then
        hint_home_dir
        warnln "（群晖 DSM：控制面板 -> 用户家目录 -> 启用）然后重新运行本脚本"
    fi
    warnln "常见原因："
    warnln "- NAS 未开启 SSH：群晖/威联通 控制面板 -> 终端机和 SNMP -> 启用 SSH"
    warnln "- 用户家目录未启用：群晖 控制面板 -> 用户家目录 -> 启用"
    warnln "- 用户名/IP/端口错误"
    exit 1
fi
if printf '%s' "$SSH_OUT" | grep -q 'RESULT=ALREADY_EXISTS'; then
    ok "公钥已存在于远端（自动去重，幂等）"
else
    ok "公钥已写入远端 ~/.ssh/authorized_keys"
fi

# ------------------------- 3. 可选：注册私钥口令到 ssh-agent -------------------------
if [ -n "$PASSPHRASE" ]; then
    step "检测到私钥口令，尝试启用 ssh-agent 缓存（避免每次输口令）"
    if [ -n "${SSH_AUTH_SOCK:-}" ] && command -v ssh-add >/dev/null 2>&1; then
        printf '%s     请在下方提示中输入一次私钥口令：%s\n' "$C_WARN" "$C_OFF"
        ssh-add "$KEYPATH"
    else
        warnln "未检测到运行中的 ssh-agent，可稍后手动执行：eval \$(ssh-agent) && ssh-add $KEYPATH"
    fi
fi

# ------------------------- 4. 可选：写入 SSH config 别名（幂等） -------------------------
if [ -n "$ALIAS" ]; then
    CFG_FILE="$SSH_DIR/config"
    if [ -f "$CFG_FILE" ] && grep -Eq "^Host[[:space:]]+$ALIAS[[:space:]]*$" "$CFG_FILE"; then
        ok "SSH config 别名已存在：ssh $ALIAS（跳过，幂等）"
    else
        {
            printf '\nHost %s\n' "$ALIAS"
            printf '    HostName %s\n' "${TARGET#*@}"
            printf '    User %s\n' "$USER_NAME"
            printf '    Port %s\n' "$PORT"
            printf '    IdentityFile %s\n' "$KEYPATH"
        } >> "$CFG_FILE"
        ok "别名已写入：以后可直接 ssh $ALIAS 连接 NAS"
    fi
fi

# ------------------------- 5. 验证免密登录 -------------------------
step "验证免密登录（BatchMode 模式，不会卡在密码提示）..."
EXTRA_OPTS=(-o 'BatchMode=yes' -o 'ConnectTimeout=8')
ssh_call 'echo SSH_OK'
if [ "$SSH_RC" -eq 0 ]; then
    printf '\n'
    ok "免密登录配置成功！"
    printf '\n'
    printf '%s  现在可以直接免密执行远程命令，例如：%s\n' "$C_WHITE" "$C_OFF"
    printf '%s    ssh %s "docker version"%s\n' "$C_WHITE" "$TARGET" "$C_OFF"
    [ -n "$ALIAS" ] && printf '%s    ssh %s "docker version"%s\n' "$C_WHITE" "$ALIAS" "$C_OFF"
    printf '\n%s  可以把下面这段话写进 AI Agent 的提示词（无需包含任何密码）：%s\n' "$C_WHITE" "$C_OFF"
    printf '%s    NAS 的 SSH 访问已配置为免密登录：ssh %s <命令> 即可直接执行，%s\n' "$C_DIM" "$TARGET" "$C_OFF"
    if [ -n "$ALIAS" ]; then
        printf '%s    也可使用别名：ssh %s <命令>。%s\n' "$C_DIM" "$ALIAS" "$C_OFF"
    fi
    exit 0
else
    err "免密验证未通过（exit=$SSH_RC）。ssh 返回信息："
    printf '%s\n' "$SSH_OUT" | while IFS= read -r line; do dim "$line"; done
    warnln "排障建议："
    warnln "1) 确认 NAS 已开启 SSH 且允许密钥登录（部分固件默认禁用 PubkeyAuthentication）"
    warnln "2) 家目录及 ~/.ssh 权限：chmod 755 ~ ; chmod 700 ~/.ssh ; chmod 600 ~/.ssh/authorized_keys"
    warnln "3) 若私钥设有口令，请先执行 ssh-add $KEYPATH 或重跑本脚本查看 ssh-agent 步骤"
    warnln "4) 服务端日志排查：/var/log/auth.log 或 NAS 的 SSH 日志"
    exit 1
fi
