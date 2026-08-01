#!/usr/bin/env bash
# ================================================================
# Docmost 数据备份脚本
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

# 命令行参数
KEEP_COUNT=0
BACKUP_DIR=""

# --help 抢先拦截
for arg in "$@"; do
    if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
        cat << 'EOF'

  数据备份.sh  ——  Docmost 数据备份工具

  ── 用途 ─────────────────────────────────────────────────────
  导出 PostgreSQL 数据库和本地文件存储，打包为一个 .tar.gz 压缩包。

  ── 用法 ─────────────────────────────────────────────────────
  ./数据备份.sh                    交互模式
  ./数据备份.sh --keep 7           保留最近 7 个备份，自动清理旧的
  ./数据备份.sh --help             显示此帮助

  ── 备份内容 ─────────────────────────────────────────────────
  · db.dump                        pg_dump 自定义格式（-Fc）
  · storage/                       data/storage/ 完整复制
  · backup-info.txt                备份元数据
  · .env.backup                    .env 文件副本

  ── 执行流程 ─────────────────────────────────────────────────
  1.  检测环境（原生 / Docker）
  2.  输入备份存放目录
  3.  pg_dump 导出数据库
  4.  输入文件存储路径（回车使用默认 $PROJECT_ROOT/data/storage）
  5.  写入元数据 + .env 副本
  6.  打包为 .tar.gz
  7.  清理临时文件
  8.  可选：按 --keep N 清理旧备份

  ── 注意事项 ─────────────────────────────────────────────────
  · 备份期间数据库仍可正常使用
  · 仅备份 local 存储驱动下的文件
  · 备份文件命名格式: docmost_backup_YYYYMMDD_HHMMSS.tar.gz

EOF
        exit 0
    fi
done

while [[ $# -gt 0 ]]; do
    case "$1" in
        --keep)
            KEEP_COUNT="$2"
            if ! [[ "$KEEP_COUNT" =~ ^[0-9]+$ ]] || [[ "$KEEP_COUNT" -lt 1 ]]; then
                log_error "--keep 参数必须是一个正整数"
                exit 1
            fi
            shift 2
            ;;
        *)
            log_error "未知参数: $1（使用 --help 查看帮助）"
            exit 1
            ;;
    esac
done

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_NAME="docmost_backup_${TIMESTAMP}"
PG_MODE=""
PG_CONTAINER=""
KEEP_COUNT="${KEEP_COUNT:-0}"

# ================================================================
# 启动 Banner
# ================================================================
show_banner() {
    echo ""
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}      Docmost 数据备份工具${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo ""
    echo "  本脚本将导出 PostgreSQL 数据库和本地文件存储，"
    echo "  打包为一个 .tar.gz 压缩包。"
    echo "  - 备份期间数据库仍可正常使用"
    echo "  - 仅备份 local 存储驱动下的文件"
    echo ""
    echo "  用法:"
    echo "    ./数据备份.sh              交互模式"
    echo "    ./数据备份.sh --keep 7     保留最近 7 个备份，自动清理旧的"
    echo "    ./数据备份.sh --help       查看完整帮助"
    echo ""
}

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

run_pg_dump() {
    if [[ "$PG_MODE" == "docker" ]]; then
        docker exec -i "$PG_CONTAINER" pg_dump "$@"
    else
        pg_dump "$@"
    fi
}

# ================================================================
# 2. 输入备份路径
# ================================================================
input_backup_dir() {
    log_step "2. 备份存放目录"

    echo "请输入备份文件的存放目录（绝对路径）。"
    echo "示例: /home/user/backups  或  /opt/docmost-backups"
    echo ""

    while true; do
        read -r -p "备份存放目录: " BACKUP_DIR

        if [[ -z "$BACKUP_DIR" ]]; then
            log_error "路径不能为空，请重新输入"
            continue
        fi

        # 转为绝对路径
        if [[ "$BACKUP_DIR" != /* ]]; then
            log_error "请输入绝对路径（以 / 开头）"
            continue
        fi

        break
    done

    mkdir -p "$BACKUP_DIR"
    log_info "备份目录: ${BACKUP_DIR}"
    log_ok "备份目录已就绪"
}

# ================================================================
# 3. 读取 .env 配置
# ================================================================
read_env_config() {
    log_step "3. 读取 .env 配置"

    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env 文件不存在: ${ENV_FILE}"
        exit 1
    fi

    DB_URL=$(grep -E '^\s*DATABASE_URL\s*=' "$ENV_FILE" \
        | head -1 \
        | sed -E 's/^\s*DATABASE_URL\s*=\s*//' \
        | sed -E 's/^"//; s/"$//' \
        | sed -E "s/^'//; s/'$//")

    if [[ -z "$DB_URL" ]]; then
        log_error "未在 .env 中找到 DATABASE_URL"
        exit 1
    fi

    DB_URL=$(sanitize_db_url "$DB_URL")
    log_info "DATABASE_URL: ${DB_URL}"

    STORAGE_DRIVER=$(grep -E '^\s*STORAGE_DRIVER\s*=' "$ENV_FILE" \
        | head -1 \
        | sed -E 's/^\s*STORAGE_DRIVER\s*=\s*//' \
        | sed -E 's/^"//; s/"$//' \
        | sed -E "s/^'//; s/'$//" \
        | tr -d '[:space:]')

    STORAGE_DRIVER="${STORAGE_DRIVER:-local}"
    log_info "STORAGE_DRIVER: ${STORAGE_DRIVER}"

    if [[ "$STORAGE_DRIVER" != "local" ]]; then
        log_warn "存储驱动为 ${STORAGE_DRIVER}，文件存储将不会被备份"
    fi

    log_ok ".env 配置读取完成"
}

# ================================================================
# 4. 创建备份目录
# ================================================================
create_backup_dir() {
    log_step "4. 创建备份目录"

    BACKUP_TMP="${BACKUP_DIR}/${BACKUP_NAME}"
    mkdir -p "$BACKUP_TMP"

    log_info "临时目录: ${BACKUP_TMP}"
    log_ok "备份目录已创建"
}

# ================================================================
# 5. 导出数据库
# ================================================================
dump_database() {
    log_step "5. 导出数据库"

    local dump_file="${BACKUP_TMP}/db.dump"
    local dump_err
    dump_err=$(mktemp)

    log_info "正在导出数据库..."
    echo "  （可能需要几分钟，请耐心等待）"

    set +e
    run_pg_dump -d "$DB_URL" \
        -Fc \
        --no-owner \
        --no-acl \
        --verbose \
        > "$dump_file" 2>"$dump_err"
    local exit_code=$?
    set -e

    if [[ $exit_code -eq 0 ]]; then
        local dump_size
        dump_size=$(du -h "$dump_file" | cut -f1)
        log_ok "数据库导出完成（${dump_size}）"
    else
        log_error "数据库导出失败！（退出码: ${exit_code}）"
        echo "--- 错误输出 ---"
        cat "$dump_err"
        rm -f "$dump_err"
        rm -rf "$BACKUP_TMP"
        exit 1
    fi
    rm -f "$dump_err"
}

# ================================================================
# 6. 复制文件存储
# ================================================================
copy_storage() {
    log_step "6. 复制文件存储"

    if [[ "$STORAGE_DRIVER" != "local" ]]; then
        log_info "存储驱动非 local，跳过文件备份"
        return
    fi

    # 交互式输入存储路径（回车使用默认值）
    local default_path="${PROJECT_ROOT}/data/storage"
    echo ""
    echo "请输入文件存储目录的路径（即存放 avatars/、files/ 等子目录的位置）。"
    echo "默认路径: ${default_path}"
    echo ""
    read -r -p "文件存储路径（回车使用默认）: " STORAGE_PATH

    local storage_src
    if [[ -z "$STORAGE_PATH" ]]; then
        storage_src="$default_path"
    else
        storage_src="$STORAGE_PATH"
    fi

    log_info "文件存储路径: ${storage_src}"

    if [[ ! -d "$storage_src" ]]; then
        log_warn "目录不存在，跳过文件备份: ${storage_src}"
        return
    fi

    # 如果是软链接，解析实际路径
    if [[ -L "$storage_src" ]]; then
        local real_path
        real_path=$(readlink -f "$storage_src")
        log_info "data/storage 为软链接 → ${real_path}"
    fi

    local storage_dst="${BACKUP_TMP}/storage"
    mkdir -p "$storage_dst"

    log_info "正在复制 data/storage/ ..."

    # 统计文件数以显示进度
    local file_count
    file_count=$(find "$storage_src" -type f 2>/dev/null | wc -l)
    log_info "文件数: ${file_count}"

    local cp_err
    cp_err=$(mktemp)
    set +e
    cp -r "${storage_src}/." "$storage_dst/" 2>"$cp_err"
    local cp_exit=$?
    set -e

    if [[ $cp_exit -eq 0 ]]; then
        local storage_size
        storage_size=$(du -sh "$storage_dst" 2>/dev/null | cut -f1)
        log_ok "文件存储复制完成（${storage_size}）"
    else
        log_error "文件存储复制失败！（退出码: ${cp_exit}）"
        echo "--- 错误输出 ---"
        cat "$cp_err"
        rm -f "$cp_err"
        rm -rf "$BACKUP_TMP"
        exit 1
    fi
    rm -f "$cp_err"
}

# ================================================================
# 7. 写入元数据
# ================================================================
write_metadata() {
    log_step "7. 写入备份元数据"

    local info_file="${BACKUP_TMP}/backup-info.txt"

    # 统计数据库信息
    local db_size
    db_size=$(run_psql -d "$DB_URL" -tAc \
        "SELECT pg_size_pretty(pg_database_size(current_database()));" \
        2>/dev/null || echo "未知")

    local table_count
    table_count=$(run_psql -d "$DB_URL" -tAc \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';" \
        2>/dev/null || echo "未知")

    local storage_info="未包含"
    local storage_count="0"
    if [[ -d "${BACKUP_TMP}/storage" ]]; then
        storage_count=$(find "${BACKUP_TMP}/storage" -type f 2>/dev/null | wc -l)
        storage_info="包含（${storage_count} 个文件）"
    fi

    local hostname
    hostname=$(hostname 2>/dev/null || echo "未知")

    # Docmost 版本
    local version="未知"
    if [[ -f "${PROJECT_ROOT}/package.json" ]]; then
        version=$(grep -m1 '"version"' "${PROJECT_ROOT}/package.json" 2>/dev/null \
            | sed -E 's/.*"version"\s*:\s*"([^"]*)".*/\1/' || echo "未知")
    fi

    cat > "$info_file" << INNEREOF
备份时间: $(date '+%Y-%m-%d %H:%M:%S')
备份主机: ${hostname}
Docmost 版本: ${version}
项目路径: ${PROJECT_ROOT}

数据库大小: ${db_size}
数据库表数: ${table_count}
转储格式: pg_dump 自定义格式 (-Fc)

文件存储: ${storage_info}
存储驱动: ${STORAGE_DRIVER}
INNEREOF

    log_info "备份时间: $(date '+%Y-%m-%d %H:%M:%S')"
    log_info "数据库大小: ${db_size}"
    log_info "数据库表数: ${table_count}"
    log_info "文件存储: ${storage_info}"
    log_ok "元数据写入完成"
}

# ================================================================
# 8. 复制 .env
# ================================================================
copy_env() {
    log_step "8. 复制 .env 副本"

    local cp_err
    cp_err=$(mktemp)
    set +e
    cp "$ENV_FILE" "${BACKUP_TMP}/.env.backup" 2>"$cp_err"
    local cp_exit=$?
    set -e

    if [[ $cp_exit -eq 0 ]]; then
        log_ok ".env 已复制到备份中"
    else
        log_error ".env 复制失败！（退出码: ${cp_exit}）"
        echo "--- 错误输出 ---"
        cat "$cp_err"
        rm -f "$cp_err"
        rm -rf "$BACKUP_TMP"
        exit 1
    fi
    rm -f "$cp_err"
}

# ================================================================
# 9. 打包
# ================================================================
pack_archive() {
    log_step "9. 打包备份"

    local archive_file="${BACKUP_DIR}/${BACKUP_NAME}.tar.gz"

    log_info "正在打包..."
    cd "$BACKUP_DIR"

    local tar_err
    tar_err=$(mktemp)
    set +e
    tar czf "$archive_file" "$BACKUP_NAME" 2>"$tar_err"
    local tar_exit=$?
    set -e

    if [[ $tar_exit -eq 0 ]]; then
        local archive_size
        archive_size=$(du -h "$archive_file" | cut -f1)
        log_ok "打包完成: ${archive_file} (${archive_size})"
    else
        log_error "打包失败！（退出码: ${tar_exit}）"
        echo "--- 错误输出 ---"
        cat "$tar_err"
        rm -f "$tar_err"
        rm -rf "$BACKUP_TMP"
        cd "$PROJECT_ROOT"
        exit 1
    fi
    rm -f "$tar_err"

    cd "$PROJECT_ROOT"
}

# ================================================================
# 10. 清理临时目录
# ================================================================
cleanup_temp() {
    log_step "10. 清理临时目录"

    rm -rf "$BACKUP_TMP"
    log_ok "临时目录已清理"
}

# ================================================================
# 11. 清理旧备份（--keep N）
# ================================================================
cleanup_old_backups() {
    if [[ "$KEEP_COUNT" -eq 0 ]]; then
        return
    fi

    log_step "11. 清理旧备份（保留最近 ${KEEP_COUNT} 个）"

    # 列出备份目录中所有匹配的 tar.gz 文件，按时间排序
    local backups
    backups=$(ls -1t "${BACKUP_DIR}"/docmost_backup_*.tar.gz 2>/dev/null || true)

    if [[ -z "$backups" ]]; then
        log_info "没有需要清理的旧备份"
        return
    fi

    local count
    count=$(echo "$backups" | wc -l)

    if [[ "$count" -le "$KEEP_COUNT" ]]; then
        log_info "当前 ${count} 个备份，未超过保留数 ${KEEP_COUNT}，无需清理"
        return
    fi

    local delete_count=$((count - KEEP_COUNT))
    log_info "当前 ${count} 个备份，将删除最早的 ${delete_count} 个"

    # 跳过前 KEEP_COUNT 个（最新的），删除其余的
    echo "$backups" | tail -n "+$((KEEP_COUNT + 1))" | while IFS= read -r f; do
        log_info "删除: $(basename "$f")"
        rm -f "$f"
    done

    log_ok "旧备份清理完成"
}

# ================================================================
# 完成
# ================================================================
print_summary() {
    echo ""
    echo -e "${GREEN}============================================================${NC}"
    echo -e "${GREEN}  备份完成！${NC}"
    echo -e "${GREEN}============================================================${NC}"
    echo ""
    echo "  备份文件: ${BACKUP_DIR}/${BACKUP_NAME}.tar.gz"
    echo ""
    echo "  恢复方法:"
    echo "    ./数据恢复.sh ${BACKUP_DIR}/${BACKUP_NAME}.tar.gz"
    echo -e "${GREEN}============================================================${NC}"
}

# ================================================================
# 主流程
# ================================================================
main() {
    show_banner
    detect_environment
    input_backup_dir
    read_env_config
    create_backup_dir
    dump_database
    copy_storage
    write_metadata
    copy_env
    pack_archive
    cleanup_temp
    cleanup_old_backups
    print_summary
}

main
