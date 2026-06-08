#!/bin/bash
#==================================================
# MySQL 8.0 自动安装脚本（systemd 优化版）
# 修复：
# 1. 初始化前清理旧数据，避免残留
# 2. 临时密码写入 /tmp/mysqlpasswd.txt
# 3. 启动后 socket 循环检测
# 4. 自动改密码失败时提示手动修改
# 5. systemd 服务文件自带环境变量，无需 source 即可启动
# 6. 优化停止命令，避免密码交互
#==================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

INFO="[${BLUE}INFO${NC}]"
OK="[${GREEN} OK ${NC}]"
FAIL="[${RED}FAIL${NC}]"
WARN="[${YELLOW}WARN${NC}]"

INSTALL_DIR="/data/soft"
CNF_DIR="/usr/local"
PKG="mysql-8.0.20-linux-glibc2.12-x86_64.tar.xz"
VER="8.0"

log_info()  { echo -e "${INFO} $*" >&2; }
log_ok()    { echo -e "${OK} $*" >&2; }
log_fail()  { echo -e "${FAIL} $*" >&2; }
log_warn()  { echo -e "${WARN} $*" >&2; }

check_deps() {
    log_info "检查依赖..."
    yum -y install libaio numactl-libs ncurses-compat-libs wget &> /dev/null
    log_ok "依赖检查完成"
}

remove_mariadb() {
    log_info "检查并卸载 MariaDB..."
    rpm -qa | grep -i mariadb | xargs -r yum -y remove &> /dev/null
    [ -f /etc/my.cnf ] && rm -rf /etc/my.cnf
    [ -d /etc/my.cnf.d ] && rm -rf /etc/my.cnf.d
    log_ok "MariaDB 清理完成"
}

create_user() {
    log_info "创建 mysql 用户..."
    id mysql &> /dev/null || useradd -r -s /sbin/nologin mysql
    log_ok "mysql 用户就绪"
}

fix_libs() {
    log_info "修复兼容库..."
    [ ! -f /lib64/libtinfo.so.5 ] && ln -sf /lib64/libtinfo.so.6 /lib64/libtinfo.so.5 2>/dev/null
    [ ! -f /lib64/libncurses.so.5 ] && ln -sf /lib64/libncurses.so.6 /lib64/libncurses.so.5 2>/dev/null
    log_ok "兼容库修复完成"
}

extract_package() {
    log_info "解压 ${PKG}..."
    mkdir -p "$INSTALL_DIR"

    if [[ "$PKG" == *.tar.gz ]]; then
        tar -zxf "$PKG" -C "$INSTALL_DIR/"
    elif [[ "$PKG" == *.tar.xz ]]; then
        tar -xf "$PKG" -C "$INSTALL_DIR/"
    else
        log_fail "不支持的压缩格式"
        exit 1
    fi

    local extracted_dir=$(ls -d "$INSTALL_DIR"/mysql-${VER}* 2>/dev/null | head -1)
    if [ -z "$extracted_dir" ]; then
        log_fail "解压后未找到目录"
        exit 1
    fi

    log_ok "解压完成: ${extracted_dir}"
    echo "$extracted_dir"
}

create_symlink() {
    local target=$1
    log_info "创建软链接..."
    rm -f "${INSTALL_DIR}/mysql"
    ln -s "$target" "${INSTALL_DIR}/mysql"
    log_ok "软链接创建: ${INSTALL_DIR}/mysql -> ${target}"
}

init_mysql() {
    local base=$1
    log_info "初始化 MySQL 数据库..."

    mkdir -p "${base}/data"
    chown -R mysql:mysql "${base}"

    # 关键：如果数据目录已有旧数据，先清空，避免初始化失败
    if [ "$(ls -A ${base}/data 2>/dev/null)" ]; then
        log_warn "数据目录非空，清理旧数据..."
        rm -rf ${base}/data/*
    fi

    "${base}/bin/mysqld" --initialize --user=mysql \
        --basedir="${base}" \
        --datadir="${base}/data" \
        2>&1 | tee /tmp/mysqld_init.log | grep "temporary password" | awk '{print $NF}' > /tmp/mysqlpasswd.txt

    "${base}/bin/mysql_ssl_rsa_setup" --datadir="${base}/data" &> /dev/null

    # 验证密码是否抓到
    if [ ! -s /tmp/mysqlpasswd.txt ]; then
        log_fail "未获取到临时密码，初始化可能失败"
        log_info "查看日志：cat /tmp/mysqld_init.log"
        exit 1
    fi

    log_ok "初始化完成，临时密码已保存到 /tmp/mysqlpasswd.txt"
}

config_cnf() {
    local base=$1
    log_info "生成 my.cnf..."

    cat > "${CNF_DIR}/mysql.cnf" << EOF
[mysqld]
port=3306
basedir=${base}
datadir=${base}/data
socket=/tmp/mysql.sock
pid-file=${base}/data/mysqld.pid
character_set_server=utf8mb4
collation_server=utf8mb4_unicode_ci
default_authentication_plugin=mysql_native_password

[client]
port=3306
socket=/tmp/mysql.sock

[mysql]
port=3306
socket=/tmp/mysql.sock
EOF

    log_ok "my.cnf 生成: ${CNF_DIR}/mysql.cnf"
}

config_service() {
    local base=$1
    log_info "创建 systemd 服务 (mysqld)..."

    # 关键修复：Environment 直接写入服务文件，systemctl 启动无需 source
    cat > /etc/systemd/system/mysqld.service << EOF
[Unit]
Description=MySQL 8.0 Server
After=network.target
After=syslog.target

[Install]
WantedBy=multi-user.target

[Service]
Type=forking
User=mysql
Group=mysql

# 环境变量直接写入服务文件，彻底告别 source /etc/profile.d/mysql.sh
Environment="PATH=${base}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
Environment="MYSQL_HOME=${base}"
Environment="LD_LIBRARY_PATH=${base}/lib"

# 启动命令
ExecStart=${base}/bin/mysqld --defaults-file=${CNF_DIR}/mysql.cnf --daemonize

# 停止命令（使用 kill，避免 mysqladmin 密码交互问题）
ExecStop=/bin/kill -TERM \$MAINPID
ExecReload=/bin/kill -HUP \$MAINPID

# PID 文件路径，必须和 my.cnf 中 pid-file 完全一致
PIDFile=${base}/data/mysqld.pid

# 资源限制
LimitNOFILE=65535
LimitNPROC=65535

# 故障自动重启
Restart=on-failure
RestartPreventExitStatus=1
PrivateTmp=false
TimeoutSec=600
RestartSec=5
EOF

    systemctl daemon-reload
    systemctl enable mysqld
    log_ok "服务 mysqld 已创建并启用开机自启"
}

start_service() {
    log_info "启动 mysqld..."
    systemctl start mysqld

    # 循环检测 socket，最多等 30 秒
    local count=0
    while [ ! -S /tmp/mysql.sock ] && [ $count -lt 30 ]; do
        sleep 1
        count=$((count + 1))
    done

    if ! systemctl is-active --quiet mysqld; then
        log_fail "mysqld 启动失败"
        log_info "排查：journalctl -u mysqld -n 50"
        exit 1
    fi

    if [ ! -S /tmp/mysql.sock ]; then
        log_fail "socket 文件未创建，启动异常"
        exit 1
    fi

    log_ok "mysqld 启动成功"
}

reset_password() {
    local base=$1
    log_info "尝试自动重置 root 密码..."

    local tmp_pass=$(cat /tmp/mysqlpasswd.txt)
    log_info "临时密码: ${tmp_pass}"

    # 关键修复：--connect-expired-password 处理首次登录密码过期
    # 先关密码策略，再改密码，错误输出到日志
    "${base}/bin/mysql" --defaults-file=${CNF_DIR}/mysql.cnf \
        -uroot -p"${tmp_pass}" \
        --connect-expired-password \
        -e "SET GLOBAL validate_password.policy=LOW; SET GLOBAL validate_password.length=4; ALTER USER 'root'@'localhost' IDENTIFIED BY '123456'; FLUSH PRIVILEGES;" \
        2>&1 | tee /tmp/reset_pass.log

    if [ ${PIPESTATUS[0]} -eq 0 ]; then
        log_ok "密码已重置为: 123456"
        return 0
    else
        log_warn "自动密码重置失败"
        return 1
    fi
}

config_env() {
    local base=$1
    log_info "配置永久环境变量..."

    local env_file="/etc/profile.d/mysql.sh"
    cat > "$env_file" << EOF
export PATH=\$PATH:${base}/bin
export MYSQL_HOME=${base}
export LD_LIBRARY_PATH=${base}/lib:\$LD_LIBRARY_PATH
EOF
    chmod +x "$env_file"
    source "$env_file" 2>/dev/null || true

    log_ok "环境变量已配置: ${env_file}"
}

#==================================================
# 主程序
#==================================================

echo ""
echo "========================================"
echo "    开始安装 MySQL 8.0"
echo "========================================"

if [ ! -f "$PKG" ]; then
    log_fail "未找到安装包: ${PKG}"
    log_info "请将压缩包放到脚本同级目录"
    exit 1
fi

START_TIME=$(date +%s)

check_deps
remove_mariadb
create_user
fix_libs

extracted=$(extract_package)
log_info "捕获到的安装目录: ${extracted}"

if [ ! -d "$extracted" ] || [ ! -f "$extracted/bin/mysqld" ]; then
    log_fail "安装目录无效或缺少 mysqld: ${extracted}"
    exit 1
fi

create_symlink "$extracted"

base="${INSTALL_DIR}/mysql"
init_mysql "$base"
config_cnf "$base"
config_service "$base"
start_service

# 尝试自动改密码，失败则提示手动修改
if ! reset_password "$base"; then
    echo ""
    echo -e "${YELLOW}【请手动修改密码】${NC}"
    echo "  临时密码文件: /tmp/mysqlpasswd.txt"
    echo "  初始化日志:   /tmp/mysqld_init.log"
    echo ""
    echo "  执行以下命令登录："
    echo "    mysql --defaults-file=${CNF_DIR}/mysql.cnf -uroot -p\"\$(cat /tmp/mysqlpasswd.txt)\" --connect-expired-password"
    echo ""
    echo "  登录后执行："
    echo "    SET GLOBAL validate_password.policy=LOW;"
    echo "    SET GLOBAL validate_password.length=4;"
    echo "    ALTER USER 'root'@'localhost' IDENTIFIED BY '123456';"
    echo "    FLUSH PRIVILEGES;"
    echo "    exit"
    echo ""
    echo "  然后验证："
    echo "    mysql -uroot -p123456 -e \"SELECT 1;\""
    echo ""
fi

config_env "$base"

END_TIME=$(date +%s)
RUN_TIME=$((END_TIME - START_TIME))

echo ""
echo "========================================"
echo -e "${OK} MySQL 8.0 安装完成！"
echo "========================================"
echo "  安装路径: ${base}"
echo "  数据目录: ${base}/data"
echo "  配置文件: ${CNF_DIR}/mysql.cnf"
echo "  服务名:   mysqld"
echo "  Socket:   /tmp/mysql.sock"
echo "  耗时:     ${RUN_TIME} 秒"
echo "========================================"
echo ""
echo "  启动: systemctl start mysqld"
echo "  停止: systemctl stop mysqld"
echo "  重启: systemctl restart mysqld"
echo "  状态: systemctl status mysqld"
echo ""
echo "  登录: mysql -uroot -p123456"
echo "  或:   mysql --defaults-file=${CNF_DIR}/mysql.cnf -uroot -p123456"
echo ""
echo "  【systemd 服务已自带环境变量，无需 source 即可启动】"
echo "  【shell 环境变量已写入 /etc/profile.d/mysql.sh，新终端自动生效】"
echo ""
echo "========================================"
echo ""