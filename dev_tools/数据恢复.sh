#!/usr/bin/env bash
# ================================================================
# Docmost 数据恢复脚本
# ================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo ""; echo -e "${GREEN}==>${NC} ${BLUE}$*${NC}"; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${PROJECT_ROOT}/.env"

BACKUP_FILE=""
PG_MODE=""
PG_CONTAINER=""
RESTORE_TMP=""

# --help 抢先拦截
for arg in "$@"; do
    if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
        cat << 'EOF'

  数据恢复.sh  ——  Docmost 数据恢复工具

  ── 用途 ─────────────────────────────────────────────────────
  从备份文件（.tar.gz）还原 PostgreSQL 数据库和文件存储。

  ── 用法 ─────────────────────────────────────────────────────
  ./数据恢复.sh                                   交互模式
  ./数据恢复.sh /path/to/backup.tar.gz              指定备份文件
  ./数据恢复.sh --help                             显示此帮助

  ── 备份来源 ─────────────────────────────────────────────────
  由 数据备份.sh 生成的 .tar.gz 文件，内部结构:
    · db.dump          pg_dump 自定义格式
    · storage/         文件存储副本
    · backup-info.txt  备份元数据
    · .env.backup      .env 副本（仅供参考，不会自动覆盖）

  ── 执行流程 ─────────────────────────────────────────────────
  1.  检测环境（原生 / Docker）
  2.  输入或确认备份文件路径
  3.  解压备份包到临时目录
  4.  显示备份元数据（时间、大小、版本等）
  5.  读取当前 .env 的目标数据库配置
  6.  确认恢复（目标库有数据时需输入 YES）
  7.  pg_restore 还原数据库
  8.  还原文件存储（仅当目标 STORAGE_DRIVER=local 时）
  9.  清理临时目录
  10. 提示后续操作

  ── 注意事项 ─────────────────────────────────────────────────
  · 恢复会覆盖目标数据库中的同名表（--clean --if-exists）
  · 导入在单事务中执行，失败会自动回滚
  · 备份中的 .env.backup 不会被自动应用到当前 .env
  · 恢复后需要手动运行 pnpm migration:latest 和清理 Redis

EOF
        exit 0
    fi
done

# ================================================================
# 启动 Banner
# ================================================================
show_banner() {
    echo ""
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}      Docmost 数据恢复工具${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo ""
    echo "  本脚本将从备份文件（.tar.gz）还原 PostgreSQL 数据库和"
    echo "  文件存储。恢复过程中目标数据库会被覆盖。"
    echo ""
    echo "  用法:"
    echo "    ./数据恢复.sh                                    交互模式"
    echo "    ./数据恢复.sh /path/to/backup.tar.gz              指定备份文件"
    echo "    ./数据恢复.sh --help                              查看完整帮助"
    echo ""
}

# Ctrl+C 时清理临时目录
cleanup_on_interrupt() {
    echo ""
    log_warn "用户中断，正在清理..."
    rm -rf "${RESTORE_TMP:-}"
    exit 1
}
trap cleanup_on_interrupt INT TERM

# ================================================================
# 1. 检测环境
# ================================================================
detect_environment() {
    log_step "1. 数据库运行环境"

    echo "PostgreSQL 是直接安装的还是运行在 Docker 容器中？"
    read -r -p "使用 Docker 容器? [y/N] " USE_DOCKER

    if [[ "$USE_DOCKER" =~ ^[Yy]$ ]]; then
        read -r -p "请输入 PostgreSQL 容器名: " PG_CONTAINER
        if [[ -z "$PG_CONTAINER" ]]; then
            log_error "容器名不能为空"
            exit 1
        fi
        PG_MODE="docker"
        log_info "使用 Docker 容器: ${PG_CONTAINER}"
    else
        PG_MODE="native"
        log_info "使用原生 PostgreSQL 客户端"
    fi
}

# ================================================================
# URL 编码工具
# ================================================================
sanitize_db_url() {
    local url="$1"
    url=$(echo "$url" | sed -E 's/[?&]schema=[^&]*//' | sed -E 's/\?$//')

    if [[ "$url" =~ ^postgres(ql)?://([^:]+):([^@]+)@(.+)$ ]]; then
        local user="${BASH_REMATCH[2]}"
        local password="${BASH_REMATCH[3]}"
        local rest="${BASH_REMATCH[4]}"
        password="${password//%/\%25}"
        password="${password//@/\%40}"
        password="${password//#/\%23}"
        password="${password//=/\%3D}"
        echo "postgresql://${user}:${password}@${rest}"
    else
        echo "$url"
    fi
}

# ================================================================
# 命令包装器
# ================================================================
run_psql() {
    if [[ "$PG_MODE" == "docker" ]]; then
        docker exec -i "$PG_CONTAINER" psql "$@"
    else
        psql "$@"
    fi
}

run_pg_restore() {
    if [[ "$PG_MODE" == "docker" ]]; then
        docker exec -i "$PG_CONTAINER" pg_restore "$@"
    else
        pg_restore "$@"
    fi
}

# ================================================================
# 2. 输入备份文件路径
# ================================================================
input_backup_file() {
    log_step "2. 备份文件"

    # 如果命令行传入了路径，直接使用
    if [[ -n "${1:-}" ]]; then
        BACKUP_FILE="$1"
        log_info "使用指定路径: ${BACKUP_FILE}"
    else
        echo "请输入备份文件路径（.tar.gz）。"
        echo "示例: /home/user/backups/docmost_backup_20260801_120000.tar.gz"
        echo ""

        while true; do
            read -r -p "备份文件路径: " BACKUP_FILE

            if [[ -z "$BACKUP_FILE" ]]; then
                log_error "路径不能为空，请重新输入"
                continue
            fi

            break
        done
    fi

    # 转为绝对路径
    if [[ "$BACKUP_FILE" != /* ]]; then
        BACKUP_FILE="$(pwd)/${BACKUP_FILE}"
    fi

    if [[ ! -f "$BACKUP_FILE" ]]; then
        log_error "备份文件不存在: ${BACKUP_FILE}"
        exit 1
    fi

    if [[ "$BACKUP_FILE" != *.tar.gz ]]; then
        log_warn "文件扩展名不是 .tar.gz，但仍将尝试解压"
    fi

    local file_size
    file_size=$(du -h "$BACKUP_FILE" | cut -f1)
    log_info "备份文件: ${BACKUP_FILE} (${file_size})"
    log_ok "备份文件验证通过"
}

# ================================================================
# 3. 解压备份包
# ================================================================
extract_backup() {
    log_step "3. 解压备份包"

    RESTORE_TMP=$(mktemp -d)
    log_info "临时目录: ${RESTORE_TMP}"

    log_info "正在解压..."

    local tar_err
    tar_err=$(mktemp)
    set +e
    tar xzf "$BACKUP_FILE" -C "$RESTORE_TMP" 2>"$tar_err"
    local tar_exit=$?
    set -e

    if [[ $tar_exit -eq 0 ]]; then
        log_ok "解压完成"
    else
        log_error "解压失败！（退出码: ${tar_exit}）"
        echo "--- 错误输出 ---"
        cat "$tar_err"
        rm -f "$tar_err"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi
    rm -f "$tar_err"

    # 找到解压后的实际目录（通常是 backup_xxx/）
    local dirs
    dirs=$(find "$RESTORE_TMP" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
    BACKUP_CONTENT=$(echo "$dirs" | head -1)

    if [[ -z "$BACKUP_CONTENT" ]]; then
        # 可能内容直接放在根级别（无外层目录）
        BACKUP_CONTENT="$RESTORE_TMP"
    fi

    log_info "备份内容目录: ${BACKUP_CONTENT}"
}

# ================================================================
# 4. 显示备份元数据
# ================================================================
show_backup_info() {
    log_step "4. 备份信息"

    local info_file="${BACKUP_CONTENT}/backup-info.txt"

    if [[ -f "$info_file" ]]; then
        echo ""
        echo -e "${BLUE}--- 备份元数据 ---${NC}"
        cat "$info_file"
        echo -e "${BLUE}--- 元数据结束 ---${NC}"
        echo ""
    else
        log_warn "备份中未找到 backup-info.txt（可能为旧版备份）"
    fi

    # 检查备份内容完整性
    local has_db=0
    local has_storage=0

    if [[ -f "${BACKUP_CONTENT}/db.dump" ]]; then
        has_db=1
        log_info "✓ 包含数据库转储 (db.dump)"
    else
        log_error "✗ 未找到 db.dump"
    fi

    if [[ -d "${BACKUP_CONTENT}/storage" ]]; then
        has_storage=1
        log_info "✓ 包含文件存储 (storage/)"
    else
        log_info "未包含文件存储"
    fi

    if [[ "$has_db" -eq 0 ]]; then
        log_error "备份文件不完整，缺少数据库转储"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi

    log_ok "备份内容检查通过"
}

# ================================================================
# 5. 读取当前 .env 的目标配置
# ================================================================
read_target_config() {
    log_step "5. 读取目标数据库配置"

    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env 文件不存在: ${ENV_FILE}"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi

    TARGET_DB_URL=$(grep -E '^\s*DATABASE_URL\s*=' "$ENV_FILE" \
        | head -1 \
        | sed -E 's/^\s*DATABASE_URL\s*=\s*//' \
        | sed -E 's/^"//; s/"$//' \
        | sed -E "s/^'//; s/'$//")

    if [[ -z "$TARGET_DB_URL" ]]; then
        log_error "未在 .env 中找到 DATABASE_URL"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi

    TARGET_DB_URL=$(sanitize_db_url "$TARGET_DB_URL")
    log_info "目标: ${TARGET_DB_URL}"

    TARGET_STORAGE=$(grep -E '^\s*STORAGE_DRIVER\s*=' "$ENV_FILE" \
        | head -1 \
        | sed -E 's/^\s*STORAGE_DRIVER\s*=\s*//' \
        | sed -E 's/^"//; s/"$//' \
        | sed -E "s/^'//; s/'$//" \
        | tr -d '[:space:]')

    TARGET_STORAGE="${TARGET_STORAGE:-local}"
    log_info "STORAGE_DRIVER: ${TARGET_STORAGE}"

    log_ok "目标配置读取完成"
}

# ================================================================
# 6. 验证目标数据库
# ================================================================
verify_target_db() {
    log_step "6. 验证目标数据库"

    local err_out
    err_out=$(mktemp)

    set +e
    run_psql -d "$TARGET_DB_URL" -c "SELECT 1;" >/dev/null 2>"$err_out"
    local exit_code=$?
    set -e

    if [[ $exit_code -ne 0 ]]; then
        log_error "无法连接目标数据库"
        echo "--- psql 错误输出 ---"
        cat "$err_out"
        echo "--- 错误输出结束 ---"
        rm -f "$err_out"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi
    rm -f "$err_out"
    log_ok "目标数据库连接成功"

    # 检查是否有已有数据
    local table_count
    table_count=$(run_psql -d "$TARGET_DB_URL" -tAc \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';" \
        2>/dev/null || echo "0")

    if [[ "$table_count" -gt 0 ]]; then
        log_warn "目标数据库中已有 ${table_count} 张表"
        HAS_EXISTING_DATA=1
    else
        log_info "目标数据库为空"
        HAS_EXISTING_DATA=0
    fi
}

# ================================================================
# 7. 确认恢复
# ================================================================
confirm_restore() {
    echo ""
    echo -e "${YELLOW}============================================================${NC}"
    echo -e "${YELLOW}  恢复确认${NC}"
    echo -e "${YELLOW}============================================================${NC}"
    echo ""
    echo -e "  备份文件: ${BACKUP_FILE}"
    echo -e "  目标数据库: ${TARGET_DB_URL}"
    echo ""

    if [[ "$HAS_EXISTING_DATA" -eq 1 ]]; then
        echo -e "  ${RED}⚠ 警告：目标数据库已有数据，恢复将覆盖现有数据！${NC}"
        echo ""
        read -r -p "输入 YES 确认恢复（其他任意键取消）: " CONFIRM
        if [[ "$CONFIRM" != "YES" ]]; then
            log_info "已取消恢复"
            rm -rf "$RESTORE_TMP"
            exit 0
        fi
    else
        read -r -p "确认开始恢复? [Y/n] " CONFIRM
        if [[ -n "$CONFIRM" && ! "$CONFIRM" =~ ^[Yy]$ ]]; then
            log_info "已取消恢复"
            rm -rf "$RESTORE_TMP"
            exit 0
        fi
    fi
}

# ================================================================
# 8. 还原数据库
# ================================================================
restore_database() {
    log_step "8. 还原数据库"

    local dump_file="${BACKUP_CONTENT}/db.dump"
    local restore_err
    restore_err=$(mktemp)

    log_info "正在还原数据库..."
    echo "  （可能需要几分钟，请耐心等待）"

    set +e
    run_pg_restore -d "$TARGET_DB_URL" \
        --no-owner \
        --no-acl \
        --clean \
        --if-exists \
        --single-transaction \
        < "$dump_file" 2>"$restore_err"
    local exit_code=$?
    set -e

    if [[ $exit_code -eq 0 ]]; then
        log_ok "数据库还原完成"
    elif [[ $exit_code -eq 1 ]]; then
        log_warn "数据库还原完成，但有一些警告（通常无害）："
        echo "--- 警告输出（前 20 行）---"
        head -20 "$restore_err"
        echo "..."
    else
        log_error "数据库还原失败！（退出码: ${exit_code}）"
        echo "--- 错误输出 ---"
        cat "$restore_err"
        rm -f "$restore_err"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi
    rm -f "$restore_err"
}

# ================================================================
# 9. 还原文件存储
# ================================================================
restore_storage() {
    log_step "9. 还原文件存储"

    # 备份中没有文件存储
    if [[ ! -d "${BACKUP_CONTENT}/storage" ]]; then
        log_info "备份中未包含文件存储，跳过"
        return
    fi

    # 目标不是 local 存储
    if [[ "$TARGET_STORAGE" != "local" ]]; then
        log_info "目标 STORAGE_DRIVER=${TARGET_STORAGE}，非 local，跳过文件还原"
        log_info "请通过相应云存储工具手动还原文件"
        return
    fi

    # 交互式输入存储路径（回车使用默认值）
    local default_path="${PROJECT_ROOT}/data/storage"
    echo ""
    echo "请输入文件存储的目标路径（还原位置）。"
    echo "默认路径: ${default_path}"
    echo ""
    read -r -p "目标路径（回车使用默认）: " STORAGE_PATH

    local storage_dst
    if [[ -z "$STORAGE_PATH" ]]; then
        storage_dst="$default_path"
    else
        storage_dst="$STORAGE_PATH"
    fi
    mkdir -p "$storage_dst"
    log_info "目标路径: ${storage_dst}"

    # 统计文件数
    local file_count
    file_count=$(find "${BACKUP_CONTENT}/storage" -type f 2>/dev/null | wc -l)
    log_info "备份中包含 ${file_count} 个文件"

    # 检查目标目录是否已有文件
    if [[ -d "$storage_dst" ]] && [[ "$(ls -A "$storage_dst" 2>/dev/null)" ]]; then
        local existing
        existing=$(find "$storage_dst" -type f 2>/dev/null | wc -l)
        log_info "目标 storage/ 中已有 ${existing} 个文件，将合并覆盖"
    fi

    log_info "正在还原文件..."

    local cp_err
    cp_err=$(mktemp)
    set +e
    cp -r "${BACKUP_CONTENT}/storage/." "$storage_dst/" 2>"$cp_err"
    local cp_exit=$?
    set -e

    if [[ $cp_exit -eq 0 ]]; then
        log_ok "文件存储还原完成"
    else
        log_error "文件存储还原失败！（退出码: ${cp_exit}）"
        echo "--- 错误输出 ---"
        cat "$cp_err"
        rm -f "$cp_err"
        rm -rf "$RESTORE_TMP"
        exit 1
    fi
    rm -f "$cp_err"
}

# ================================================================
# 10. 清理
# ================================================================
cleanup_restore() {
    log_step "10. 清理临时文件"

    rm -rf "$RESTORE_TMP"
    log_ok "临时目录已清理"
}

# ================================================================
# 完成
# ================================================================
post_restore_hints() {
    echo ""
    echo -e "${GREEN}============================================================${NC}"
    echo -e "${GREEN}  数据恢复完成！${NC}"
    echo -e "${GREEN}============================================================${NC}"
    echo ""
    echo "后续操作提示："
    echo ""
    echo "  1. 运行数据库迁移（确保 schema 与代码版本一致）："
    echo "     cd ${PROJECT_ROOT}/apps/server"
    echo "     pnpm migration:latest"
    echo ""
    echo "  2. 清空 Redis 缓存（避免残留的旧会话干扰）："
    echo "     redis-cli FLUSHALL"
    echo "     （若是 Docker 容器: docker exec <容器名> redis-cli FLUSHALL）"
    echo ""
    echo "  3. 如果使用了 Typesense 搜索引擎，需要重建搜索索引"
    echo ""
    echo "  4. 重启应用服务"
    echo ""
    echo -e "${GREEN}============================================================${NC}"
}

# ================================================================
# 主流程
# ================================================================
main() {
    show_banner
    detect_environment
    input_backup_file "${1:-}"
    extract_backup
    show_backup_info
    read_target_config
    verify_target_db
    confirm_restore
    restore_database
    restore_storage
    cleanup_restore
    post_restore_hints
}

main "$@"
