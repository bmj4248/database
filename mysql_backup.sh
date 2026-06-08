#!/bin/bash
#===============================================================
# MySQL XtraBackup 全量热备自动化脚本
# 功能：本地备份 → 解压 → Prepare → 传输到 Backup 服务器 → 清理旧备份
# 运行位置：slave2（从库）
# 定时：crontab -e -> 0 2 * * * /usr/local/sbin/mysql_backup.sh
#===============================================================

set -euo pipefail

# ------------------- 配置区（请根据实际情况修改） -------------------

# MySQL 连接信息
MYSQL_USER="backup"
MYSQL_PASS="BackupPass123!"          # 建议改为更安全的密码
MYSQL_SOCKET="/tmp/mysql.sock"       # 源码安装 MySQL 的 socket 路径

# 备份路径
LOCAL_BACKUP_BASE="/backup/full"      # 本地备份根目录
BACKUP_SERVER="192.168.1.20"         # backup 服务器 IP
REMOTE_BACKUP_BASE="/backup/full"    # backup 服务器备份根目录
SSH_USER="root"                      # 连接 backup 的用户

# 备份参数
PARALLEL=4                           # 并行线程
COMPRESS_THREADS=4                   # 压缩线程
USE_MEMORY="2G"                    # prepare 时使用的内存

# 保留策略
KEEP_DAYS=7                          # 本地和远程保留最近 N 天备份

# 日志
LOG_DIR="/var/log/mysql_backup"
MAIL_TO=""                           # 填写邮箱可接收告警，空则关闭

# ------------------- 函数区 -------------------

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "${LOG_FILE}"
}

error_exit() {
    log "[ERROR] $1"
    if [[ -n "${MAIL_TO}" ]]; then
        echo "MySQL 备份失败：$1\n主机：$(hostname)\n时间：$(date)" | mail -s "[ALERT] MySQL Backup Failed" "${MAIL_TO}" 2>/dev/null || true
    fi
    exit 1
}

check_space() {
    local needed_gb=$1
    local avail_kb=$(df "${LOCAL_BACKUP_BASE}" | tail -1 | awk '{print $4}')
    local avail_gb=$((avail_kb / 1024 / 1024))
    if [[ ${avail_gb} -lt ${needed_gb} ]]; then
        error_exit "磁盘空间不足：需要 ${needed_gb}G，可用 ${avail_gb}G"
    fi
    log "磁盘空间检查通过：可用 ${avail_gb}G"
}

check_mysql() {
    if ! mysql -u"${MYSQL_USER}" -p"${MYSQL_PASS}" -S "${MYSQL_SOCKET}" -e "SELECT 1;" >/dev/null 2>&1; then
        error_exit "无法连接 MySQL，请检查用户、密码、socket 路径"
    fi
    log "MySQL 连接正常"
}

cleanup_old_backups() {
    log "清理 ${KEEP_DAYS} 天前的旧备份..."
    # 本地清理
    find "${LOCAL_BACKUP_BASE}" -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true
    # 远程清理
    ssh "${SSH_USER}@${BACKUP_SERVER}" "find ${REMOTE_BACKUP_BASE} -maxdepth 1 -type d -mtime +${KEEP_DAYS} -exec rm -rf {} + 2>/dev/null || true" || log "远程清理失败或无需清理"
}

# ------------------- 主流程 -------------------

# 初始化
BACKUP_TIME=$(date +%Y%m%d_%H%M%S)
LOCAL_BACKUP_DIR="${LOCAL_BACKUP_BASE}/${BACKUP_TIME}/full"
REMOTE_BACKUP_DIR="${REMOTE_BACKUP_BASE}/${BACKUP_TIME}/full"
LOG_FILE="${LOG_DIR}/backup_${BACKUP_TIME}.log"

mkdir -p "${LOCAL_BACKUP_DIR}" "${LOG_DIR}"

log "========================================"
log "备份任务开始: ${BACKUP_TIME}"
log "本地目录: ${LOCAL_BACKUP_DIR}"
log "远程目录: ${REMOTE_BACKUP_DIR}"
log "========================================"

# 1. 检查环境
check_mysql
check_space 5

# 2. 执行全量备份
log "[Step 1/6] 开始全量热备..."
xtrabackup --backup \
    --user="${MYSQL_USER}" \
    --password="${MYSQL_PASS}" \
    --socket="${MYSQL_SOCKET}" \
    --target-dir="${LOCAL_BACKUP_DIR}" \
    --parallel=${PARALLEL} \
    --compress=zstd \
    --compress-threads=${COMPRESS_THREADS} \
    2>"${LOG_DIR}/xb_backup_${BACKUP_TIME}.log"

if ! grep -q "completed OK!" "${LOG_DIR}/xb_backup_${BACKUP_TIME}.log"; then
    error_exit "备份阶段失败，请查看日志: ${LOG_DIR}/xb_backup_${BACKUP_TIME}.log"
fi
log "备份阶段完成"

# 3. 验证备份元数据
if [[ ! -f "${LOCAL_BACKUP_DIR}/xtrabackup_info.zst" ]]; then
    error_exit "备份元数据 xtrabackup_info.zst 不存在，备份不完整"
fi
log "备份元数据检查通过"

# 4. 解压备份集（prepare 前必须解压）
log "[Step 2/6] 开始解压备份集..."
xtrabackup --decompress \
    --target-dir="${LOCAL_BACKUP_DIR}" \
    --parallel=${PARALLEL} \
    2>"${LOG_DIR}/xb_decompress_${BACKUP_TIME}.log"

if ! grep -q "completed OK!" "${LOG_DIR}/xb_decompress_${BACKUP_TIME}.log"; then
    error_exit "解压阶段失败，请查看日志"
fi
log "解压完成"

# 5. 执行 Prepare
log "[Step 3/6] 开始 Prepare（应用日志使备份集一致）..."
xtrabackup --prepare \
    --target-dir="${LOCAL_BACKUP_DIR}" \
    --use-memory="${USE_MEMORY}" \
    2>"${LOG_DIR}/xb_prepare_${BACKUP_TIME}.log"

if ! grep -q "completed OK!" "${LOG_DIR}/xb_prepare_${BACKUP_TIME}.log"; then
    error_exit "Prepare 阶段失败，请查看日志: ${LOG_DIR}/xb_prepare_${BACKUP_TIME}.log"
fi
log "Prepare 完成，备份集已处于一致状态"

# 6. 在 Backup 服务器创建目录并传输
log "[Step 4/6] 传输到 Backup 服务器..."
ssh "${SSH_USER}@${BACKUP_SERVER}" "mkdir -p ${REMOTE_BACKUP_DIR}" || error_exit "无法连接 Backup 服务器或创建目录失败"

rsync -avz --delete --progress \
    "${LOCAL_BACKUP_DIR}/" \
    "${SSH_USER}@${BACKUP_SERVER}:${REMOTE_BACKUP_DIR}/" \
    2>"${LOG_DIR}/rsync_${BACKUP_TIME}.log"

if [[ $? -ne 0 ]]; then
    error_exit "rsync 传输失败"
fi
log "传输完成"

# 7. 远程验证
log "[Step 5/6] 远程验证备份集完整性..."
REMOTE_CHECK=$(ssh "${SSH_USER}@${BACKUP_SERVER}" "test -f ${REMOTE_BACKUP_DIR}/xtrabackup_info && echo 'OK' || echo 'MISSING'")
if [[ "${REMOTE_CHECK}" != "OK" ]]; then
    error_exit "远程备份集验证失败：xtrabackup_info 不存在"
fi
log "远程验证通过"

# 8. 清理旧备份
log "[Step 6/6] 清理旧备份..."
cleanup_old_backups

# 9. 输出备份摘要
log "========================================"
log "备份任务全部完成！"
log "备份时间: ${BACKUP_TIME}"
log "本地路径: ${LOCAL_BACKUP_DIR}"
log "远程路径: ${REMOTE_BACKUP_DIR}"
log "日志目录: ${LOG_DIR}"
log "========================================"

# 打印关键元数据到日志
log "--- 备份元数据摘要 ---"
zstd -d "${LOCAL_BACKUP_DIR}/xtrabackup_info.zst" -c 2>/dev/null | grep -E "^(tool_version|server_version|binlog_pos|uuid)" | while read line; do
    log "  ${line}"
done || cat "${LOCAL_BACKUP_DIR}/xtrabackup_info" | grep -E "^(tool_version|server_version|binlog_pos|uuid)" | while read line; do
    log "  ${line}"
done

exit 0
