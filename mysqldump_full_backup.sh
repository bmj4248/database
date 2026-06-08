#!/bin/bash
#===============================================================
# MySQL 全量备份脚本（mysqldump）
# 执行频率：每周日 02:00
#===============================================================

set -euo pipefail

MYSQL_USER="backup"
MYSQL_PASS="BackupPass123!"
MYSQL_SOCKET="/tmp/mysql.sock"

LOCAL_BASE="/backup/mysqldump"
BACKUP_SERVER="backup"          # 改成 backup 服务器实际 IP
REMOTE_BASE="/backup/mysqldump"
SSH_USER="root"

BINLOG_DIR="/data/soft/mysql/logbin"
KEEP_DAYS=28
LOG_DIR="/var/log/mysql_backup"

mkdir -p ${LOG_DIR} ${LOCAL_BASE}/full ${LOCAL_BASE}/incr

BACKUP_TIME=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="${LOCAL_BASE}/full/${BACKUP_TIME}"
LOG_FILE="${LOG_DIR}/mysqldump_full_${BACKUP_TIME}.log"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "========================================"
echo "[$(date '+%F %T')] 全量备份开始: ${BACKUP_TIME}"
echo "========================================"

# 检查 MySQL
if ! mysql -u${MYSQL_USER} -p"${MYSQL_PASS}" -S ${MYSQL_SOCKET} -e "SELECT 1;" >/dev/null 2>&1; then
    echo "[ERROR] MySQL 连接失败"
    exit 1
fi

# 检查 binlog（修正：用 awk 取 Value 列）
LOG_BIN=$(mysql -u${MYSQL_USER} -p"${MYSQL_PASS}" -S ${MYSQL_SOCKET} -e "SHOW VARIABLES LIKE 'log_bin';" 2>/dev/null | grep "log_bin" | awk '{print $2}')
if [[ "${LOG_BIN}" != "ON" ]]; then
    echo "[ERROR] slave2 未开启 binlog，当前值: ${LOG_BIN}"
    exit 1
fi

mkdir -p ${BACKUP_DIR}

echo "[$(date '+%F %T')] 开始 mysqldump 全量备份..."
mysqldump --single-transaction \
    --flush-logs \
    --master-data=2 \
    --all-databases \
    --routines \
    --triggers \
    --events \
    --hex-blob \
    -u ${MYSQL_USER} \
    -p"${MYSQL_PASS}" \
    -S ${MYSQL_SOCKET} \
    | gzip > ${BACKUP_DIR}/full_backup.sql.gz

if [[ $? -ne 0 ]]; then
    echo "[ERROR] mysqldump 执行失败"
    exit 1
fi

echo "[$(date '+%F %T')] 记录 binlog 位点..."
mysql -u${MYSQL_USER} -p"${MYSQL_PASS}" -S ${MYSQL_SOCKET} -e "SHOW MASTER STATUS\G" \
    | grep -E "File:|Position:" > ${BACKUP_DIR}/metadata.txt

echo "[$(date '+%F %T')] 位点信息:"
cat ${BACKUP_DIR}/metadata.txt

# 更新增量起点
cp ${BACKUP_DIR}/metadata.txt ${LOCAL_BASE}/incr/last_full_position.txt

BACKUP_SIZE=$(du -sh ${BACKUP_DIR}/full_backup.sql.gz | awk '{print $1}')
echo "[$(date '+%F %T')] 全量备份完成，大小: ${BACKUP_SIZE}"

# rsync 传输
echo "[$(date '+%F %T')] 开始 rsync 传输到 backup 服务器..."
ssh ${SSH_USER}@${BACKUP_SERVER} "mkdir -p ${REMOTE_BASE}/full/${BACKUP_TIME}" || {
    echo "[ERROR] 无法连接 backup 服务器"
    exit 1
}

rsync -avz --progress \
    ${BACKUP_DIR}/ \
    ${SSH_USER}@${BACKUP_SERVER}:${REMOTE_BASE}/full/${BACKUP_TIME}/

if [[ $? -ne 0 ]]; then
    echo "[ERROR] rsync 传输失败"
    exit 1
fi
echo "[$(date '+%F %T')] rsync 传输完成"

# 清理旧备份
echo "[$(date '+%F %T')] 清理 ${KEEP_DAYS} 天前的旧全量备份..."
find ${LOCAL_BASE}/full -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true
ssh ${SSH_USER}@${BACKUP_SERVER} "find ${REMOTE_BASE}/full -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true"

echo "========================================"
echo "[$(date '+%F %T')] 全量备份任务全部完成"
echo "本地目录: ${BACKUP_DIR}"
echo "远程目录: ${REMOTE_BASE}/full/${BACKUP_TIME}"
echo "========================================"