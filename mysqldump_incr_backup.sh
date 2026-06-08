#!/bin/bash
#===============================================================
# MySQL 增量备份脚本（binlog 复制）
# 执行频率：每天 02:00（非周日）
#===============================================================

set -euo pipefail

MYSQL_USER="backup"
MYSQL_PASS="BackupPass123!"
MYSQL_SOCKET="/tmp/mysql.sock"

LOCAL_BASE="/backup/mysqldump"
BACKUP_SERVER="backup"
REMOTE_BASE="/backup/mysqldump"
SSH_USER="root"

BINLOG_DIR="/data/soft/mysql/logbin"
KEEP_DAYS=28
LOG_DIR="/var/log/mysql_backup"

mkdir -p ${LOG_DIR} ${LOCAL_BASE}/incr

BACKUP_TIME=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="${LOCAL_BASE}/incr/${BACKUP_TIME}"
LOG_FILE="${LOG_DIR}/mysqldump_incr_${BACKUP_TIME}.log"

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "========================================"
echo "[$(date '+%F %T')] 增量备份开始: ${BACKUP_TIME}"
echo "========================================"

# 检查位点记录
POS_FILE="${LOCAL_BASE}/incr/last_full_position.txt"
if [[ ! -f "${POS_FILE}" ]]; then
    echo "[ERROR] 未找到位点记录 ${POS_FILE}，请先执行全量备份"
    exit 1
fi

LAST_FILE=$(grep "File:" "${POS_FILE}" | awk '{print $2}')
echo "[$(date '+%F %T')] 上次备份位点文件: ${LAST_FILE}"

mkdir -p ${BACKUP_DIR}

echo "[$(date '+%F %T')] 开始复制新增 binlog 文件..."
FOUND=0
COPIED=0

for binlog in $(ls -1 ${BINLOG_DIR}/mysql-bin.* | sort); do
    BASENAME=$(basename ${binlog})
    if [[ "${FOUND}" == "1" ]]; then
        cp ${binlog} ${BACKUP_DIR}/
        echo "[$(date '+%F %T')] 复制: ${BASENAME}"
        ((COPIED++)) || true
    fi
    if [[ "${BASENAME}" == "${LAST_FILE}" ]]; then
        FOUND=1
    fi
done

if [[ ${COPIED} -eq 0 ]]; then
    echo "[WARNING] 没有新的 binlog 文件需要备份"
else
    echo "[$(date '+%F %T')] 共复制 ${COPIED} 个 binlog 文件"
fi

echo "[$(date '+%F %T')] 更新位点记录..."
mysql -u${MYSQL_USER} -p"${MYSQL_PASS}" -S ${MYSQL_SOCKET} -e "SHOW MASTER STATUS\G" \
    | grep -E "File:|Position:" > "${POS_FILE}"

echo "[$(date '+%F %T')] 最新位点:"
cat "${POS_FILE}"

# rsync 传输
echo "[$(date '+%F %T')] 开始 rsync 传输到 backup 服务器..."
ssh ${SSH_USER}@${BACKUP_SERVER} "mkdir -p ${REMOTE_BASE}/incr/${BACKUP_TIME}" || {
    echo "[ERROR] 无法连接 backup 服务器"
    exit 1
}

rsync -avz --progress \
    ${BACKUP_DIR}/ \
    ${SSH_USER}@${BACKUP_SERVER}:${REMOTE_BASE}/incr/${BACKUP_TIME}/

if [[ $? -ne 0 ]]; then
    echo "[ERROR] rsync 传输失败"
    exit 1
fi
echo "[$(date '+%F %T')] rsync 传输完成"

# 清理旧备份
echo "[$(date '+%F %T')] 清理 ${KEEP_DAYS} 天前的旧增量备份..."
find ${LOCAL_BASE}/incr -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true
ssh ${SSH_USER}@${BACKUP_SERVER} "find ${REMOTE_BASE}/incr -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true"

echo "========================================"
echo "[$(date '+%F %T')] 增量备份任务全部完成"
echo "本地目录: ${BACKUP_DIR}"
echo "远程目录: ${REMOTE_BASE}/incr/${BACKUP_TIME}"
echo "========================================"