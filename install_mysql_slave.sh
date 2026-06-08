#!/bin/bash
#==================================================
# MySQL 8.0 从库安装脚本（不初始化，从主库导入数据）
#==================================================

# ---------- 颜色定义 ----------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

INFO="[${BLUE}INFO${NC}]"
OK="[${GREEN} OK ${NC}]"
FAIL="[${RED}FAIL${NC}]"
WARN="[${YELLOW}WARN${NC}]"

# ---------- 版本变量 ----------
PKG="mysql-8.0.20-linux-glibc2.12-x86_64.tar.xz"
VER="8.0"
INSTALL_DIR="/data/soft"
CNF_DIR="/usr/local"

#==================================================
# 开始安装
#==================================================

echo ""
echo "========================================"
echo "    开始安装 MySQL 从库 ${VER}"
echo "========================================"

# 1. 检查安装包
if [ ! -f "$PKG" ]; then
    echo -e "${FAIL} 未找到安装包: ${PKG}"
    exit 1
fi

# 2. 检查依赖
echo -e "${INFO} 检查依赖..."
yum -y install libaio numactl-libs ncurses-compat-libs &> /dev/null
echo -e "${OK} 依赖检查完成"

# 3. 卸载 MariaDB
echo -e "${INFO} 检查并卸载 MariaDB..."
rpm -qa | grep -i mariadb | xargs -r yum -y remove &> /dev/null
[ -f /etc/my.cnf ] && rm -rf /etc/my.cnf
echo -e "${OK} MariaDB 清理完成"

# 4. 创建用户
echo -e "${INFO} 创建 mysql 用户..."
id mysql &> /dev/null || useradd -r -s /sbin/nologin mysql
echo -e "${OK} mysql 用户就绪"

# 5. 解压安装包
echo -e "${INFO} 解压 ${PKG}..."
mkdir -p "$INSTALL_DIR"
tar -xf "$PKG" -C "$INSTALL_DIR/"

extracted_dir=$(ls -d "$INSTALL_DIR"/mysql-${VER}* 2>/dev/null | head -1)
if [ -z "$extracted_dir" ]; then
    echo -e "${FAIL} 解压后未找到目录"
    exit 1
fi
echo -e "${OK} 解压完成: ${extracted_dir}"

# 6. 创建软链接
rm -f "${INSTALL_DIR}/mysql${VER}"
ln -s "$extracted_dir" "${INSTALL_DIR}/mysql${VER}"
base="${INSTALL_DIR}/mysql${VER}"
echo -e "${OK} 软链接创建: ${base}"

# 7. 创建数据目录（不初始化！）
echo -e "${INFO} 创建数据目录..."
mkdir -p "${base}/data"
chown -R mysql:mysql "${base}"
echo -e "${OK} 数据目录创建完成"

# 8. 创建日志目录
echo -e "${INFO} 创建日志目录..."
mkdir -p "${base}/logbin"
chown -R mysql:mysql "${base}/logbin"
echo -e "${OK} 日志目录创建完成"

# 9. 配置 my.cnf（从库配置）
echo -e "${INFO} 生成从库 my.cnf..."

cat > "${CNF_DIR}/mysql8.0-slave.cnf" << EOF
[mysqld]
port=3306
basedir=${base}
datadir=${base}/data
socket=/tmp/mysql80-slave.sock
pid-file=${base}/data/mysqld80-slave.pid
character_set_server=utf8mb4
collation_server=utf8mb4_unicode_ci
default_authentication_plugin=mysql_native_password

# 从库配置
bind-address = 0.0.0.0
server-id = 20
relay_log = ${base}/logbin/mysql-relay-bin
read_only = ON
max_binlog_size = 100M

[client]
port=3306
socket=/tmp/mysql80-slave.sock

[mysql]
port=3306
socket=/tmp/mysql80-slave.sock
EOF

echo -e "${OK} my.cnf 生成: ${CNF_DIR}/mysql8.0-slave.cnf"

# 10. 配置 systemd 服务
echo -e "${INFO} 创建 systemd 服务 (mysqld80-slave)..."

cat > /etc/systemd/system/mysqld80-slave.service << EOF
[Unit]
Description=MySQL 8.0 Slave Server
After=network.target

[Service]
User=mysql
Group=mysql
Type=forking
ExecStart=${base}/bin/mysqld --defaults-file=${CNF_DIR}/mysql8.0-slave.cnf --daemonize
ExecStop=${base}/bin/mysqladmin --defaults-file=${CNF_DIR}/mysql8.0-slave.cnf shutdown
PIDFile=${base}/data/mysqld80-slave.pid
TimeoutSec=600
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable mysqld80-slave
echo -e "${OK} 服务已创建"

# 11. 配置环境变量
echo -e "${INFO} 配置环境变量..."
cat > /etc/profile.d/mysql8.0-slave.sh << EOF
export PATH=\$PATH:${base}/bin
EOF
chmod +x /etc/profile.d/mysql8.0-slave.sh
source /etc/profile.d/mysql8.0-slave.sh
echo -e "${OK} 环境变量已配置"

# 12. 修复兼容库
[ ! -f /lib64/libtinfo.so.5 ] && ln -sf /lib64/libtinfo.so.6 /lib64/libtinfo.so.5 2>/dev/null
[ ! -f /lib64/libncurses.so.5 ] && ln -sf /lib64/libncurses.so.6 /lib64/libncurses.so.5 2>/dev/null

echo ""
echo "========================================"
echo -e "${OK} MySQL 从库安装完成！"
echo "========================================"
echo "  安装路径: ${base}"
echo "  数据目录: ${base}/data"
echo "  配置文件: ${CNF_DIR}/mysql8.0-slave.cnf"
echo "  服务名:   mysqld80-slave"
echo "  Socket:   /tmp/mysql80-slave.sock"
echo ""
echo "【重要】从库不初始化，需要手动导入主库数据："
echo ""
echo "  1. 从主库复制备份文件到本机："
echo "     scp root@主库IP:/root/all.sql /root/"
echo ""
echo "  2. 启动从库服务："
echo "     systemctl start mysqld80-slave"
echo ""
echo "  3. 导入主库数据："
echo "     mysql -S /tmp/mysql80-slave.sock -uroot < /root/all.sql"
echo ""
echo "  4. 配置主从连接："
echo "     mysql -S /tmp/mysql80-slave.sock -uroot"
echo ""
echo "     CHANGE MASTER TO"
echo "         MASTER_HOST='主库IP',"
echo "         MASTER_USER='repl',"
echo "         MASTER_PASSWORD='ReplPass123!',"
echo "         MASTER_LOG_FILE='mysql-bin.000001',"
echo "         MASTER_LOG_POS=156;"
echo ""
echo "     START SLAVE;"
echo "     SHOW SLAVE STATUS\G;"
echo ""
echo "========================================"
