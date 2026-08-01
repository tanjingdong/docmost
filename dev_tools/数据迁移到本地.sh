#!/usr/bin/env bash
# ================================================================
# Docmost 数据迁移到本地脚本
# ================================================================
set -euo pipefail

# ================================================================
# 颜色 & 辅助函数
# ================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo ""; echo -e "${GREEN}==>${NC} ${BLUE}$*${NC}"; }

# 脚本所在目录
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${PROJECT_ROOT}/.env"

# 临时转储文件
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
DUMP_FILE="${PROJECT_ROOT}/data/db_dump_${TIMESTAMP}.dump"

# PostgreSQL 容器名（若使用 Docker），由 detect_environment 设置
PG_CONTAINER=""

# ================================================================
# 显示 Banner
# ================================================================
show_banner() {
    echo ""
    echo -e "${BLUE}============================================================${NC}"
    echo -e "${BLUE}      Docmost 数据迁移工具 —— 远程 → 本地${NC}"
    echo -e "${BLUE}============================================================${NC}"
    echo ""
    echo "  本脚本将远程 PostgreSQL 数据库的全部数据导入到本地。"
    echo "  - 仅迁移数据库，不迁移文件存储"
    echo "  - Redis 数据将被忽略（会在本地自动重建）"
    echo ""
}

# ================================================================
# 1. 询问数据库运行环境
# ================================================================
ask_pg_environment() {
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
# URL 编码工具：对数据库连接字符串中密码部分的特殊字符做编码
#   postgresql://user:p@ss=word@host/db  →  postgresql://user:p%40ss%3Dword@host/db
# ================================================================
sanitize_db_url() {
    local url="$1"

    # 去掉 ORM 专用参数（如 ?schema=public），这些不是 libpq 标准参数，
    # psql/pg_dump/pg_restore 遇到会直接报错退出
    url=$(echo "$url" | sed -E 's/[?&]schema=[^&]*//' | sed -E 's/\?$//')

    # 使用 bash 正则提取 user:password@ 和之后的部分
    if [[ "$url" =~ ^postgres(ql)?://([^:]+):([^@]+)@(.+)$ ]]; then
        local user="${BASH_REMATCH[2]}"
        local password="${BASH_REMATCH[3]}"
        local rest="${BASH_REMATCH[4]}"

        # 对密码中的特殊字符做 URL 编码（% 必须最先处理）
        password="${password//%/\%25}"
        password="${password//@/\%40}"
        password="${password//#/\%23}"
        password="${password//=/\%3D}"

        echo "postgresql://${user}:${password}@${rest}"
    else
        # 无密码或格式不标准，原样返回
        echo "$url"
    fi
}

# ================================================================
# 数据库命令包装器
#   根据 PG_MODE 选择原生执行或 docker exec
#   数据通过 stdin/stdout 传输，不依赖挂载目录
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

run_pg_restore() {
    if [[ "$PG_MODE" == "docker" ]]; then
        docker exec -i "$PG_CONTAINER" pg_restore "$@"
    else
        pg_restore "$@"
    fi
}

# 执行 psql 并显示详细错误信息（用于连接验证）
run_psql_checked() {
    local label="$1"    # 人类可读的标签，如"本地数据库"
    local url="$2"      # 连接字符串
    shift 2

    local err_out
    err_out=$(mktemp)
    local exit_code=0

    if [[ "$PG_MODE" == "docker" ]]; then
        docker exec -i "$PG_CONTAINER" psql -d "$url" "$@" 2>"$err_out" || exit_code=$?
    else
        psql -d "$url" "$@" 2>"$err_out" || exit_code=$?
    fi

    if [[ $exit_code -ne 0 ]]; then
        log_error "无法连接${label}"
        echo ""
        echo "--- psql 错误输出 ---"
        cat "$err_out"
        echo "--- 错误输出结束 ---"
        echo ""
        echo "常见原因："
        echo "  - 数据库服务未启动"
        echo "  - 连接字符串中密码含特殊字符（= @ # %），需要 URL 编码"
        echo "    如: postgresql://user:p%40ss%3Dword@host:5432/db"
        echo "  - 防火墙/网络不通"
        if [[ "$PG_MODE" == "docker" ]]; then
            echo "  - Docker 容器内 localhost 指向容器自身而非宿主机"
        fi
        rm -f "$err_out"
        return 1
    fi
    rm -f "$err_out"
    return 0
}

# ================================================================
# 2. 预检查
# ================================================================
pre_check() {
    log_step "2. 环境预检查"

    # 检查 .env 文件
    if [[ ! -f "$ENV_FILE" ]]; then
        log_error ".env 文件不存在: ${ENV_FILE}"
        log_info "请先在项目根目录创建 .env 文件（可参考 .env.example）"
        exit 1
    fi
    log_info "✓ .env 文件存在"

    # 创建数据目录（用于存放转储文件）
    mkdir -p "${PROJECT_ROOT}/data"

    log_ok "环境预检查通过"
}

# ================================================================
# 3. 读取 .env 中的本地数据库连接
# ================================================================
read_local_db_url() {
    log_step "3. 读取本地数据库配置"

    # 从 .env 中提取 DATABASE_URL（取第一个未被注释的有效行）
    LOCAL_DB_URL=$(grep -E '^\s*DATABASE_URL\s*=' "$ENV_FILE" \
        | head -1 \
        | sed -E 's/^\s*DATABASE_URL\s*=\s*//' \
        | sed -E 's/^"//; s/"$//' \
        | sed -E "s/^'//; s/'$//")

    if [[ -z "$LOCAL_DB_URL" ]]; then
        log_error "未在 .env 中找到 DATABASE_URL"
        log_info "请在 .env 中配置 DATABASE_URL，例如："
        echo '  DATABASE_URL="postgresql://user:password@localhost:5432/docmost?schema=public"'
        exit 1
    fi

    LOCAL_DB_URL=$(sanitize_db_url "$LOCAL_DB_URL")
    log_info "本地: ${LOCAL_DB_URL}"
    log_ok "本地数据库配置读取完成"
}

# ================================================================
# 4. 验证本地数据库连接
# ================================================================
verify_local_db() {
    log_step "4. 验证本地数据库连接"

    if run_psql_checked "本地数据库" "$LOCAL_DB_URL" -c "SELECT 1;"; then
        log_ok "本地数据库连接成功"
    else
        exit 1
    fi

    # 检查本地数据库是否已有数据
    local table_count
    table_count=$(run_psql -d "$LOCAL_DB_URL" -tAc \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';" \
        2>/dev/null || echo "0")

    if [[ "$table_count" -gt 0 ]]; then
        log_warn "本地数据库中已有 ${table_count} 张表"
        echo ""
        echo -e "  ${YELLOW}⚠  继续迁移将覆盖本地数据库中的同名表数据！${NC}"
        echo ""
    else
        log_info "本地数据库为空，可以安全迁移"
    fi
}

# ================================================================
# 5. 输入远程数据库连接字符串
# ================================================================
input_remote_db_url() {
    log_step "5. 输入远程数据库连接字符串"

    echo "请输入远程 PostgreSQL 数据库的连接字符串（即 DATABASE_URL）。"
    echo ""
    echo "格式示例："
    echo "  postgresql://用户名:密码@主机:端口/数据库名?schema=public"
    echo ""
    echo "提示：如果密码包含特殊字符（如 @ # % = 等），请使用 URL 编码："
    echo "  @ → %40   # → %23   % → %25   = → %3D"
    echo ""

    while true; do
        read -r -p "远程 DATABASE_URL: " REMOTE_DB_URL

        if [[ -z "$REMOTE_DB_URL" ]]; then
            log_error "输入不能为空，请重新输入"
            echo ""
            continue
        fi

        # 基本格式校验
        if ! echo "$REMOTE_DB_URL" | grep -qE '^postgres(ql)?://'; then
            log_error "格式不正确，必须以 postgresql:// 或 postgres:// 开头"
            echo ""
            continue
        fi

        break
    done

    REMOTE_DB_URL=$(sanitize_db_url "$REMOTE_DB_URL")

    echo ""
    log_info "远程: ${REMOTE_DB_URL}"
}

# ================================================================
# 6. 验证远程数据库连接
# ================================================================
verify_remote_db() {
    log_step "6. 验证远程数据库连接"

    log_info "正在连接远程数据库..."

    if run_psql_checked "远程数据库" "$REMOTE_DB_URL" -c "SELECT 1;"; then
        log_ok "远程数据库连接成功"
    else
        exit 1
    fi

    # 统计远程数据量
    local remote_size
    remote_size=$(run_psql -d "$REMOTE_DB_URL" -tAc \
        "SELECT pg_size_pretty(pg_database_size(current_database()));" \
        2>/dev/null || echo "未知")

    local remote_tables
    remote_tables=$(run_psql -d "$REMOTE_DB_URL" -tAc \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';" \
        2>/dev/null || echo "未知")

    log_info "远程数据库大小: ${remote_size}"
    log_info "远程数据库表数: ${remote_tables}"
}

# ================================================================
# 7. 确认操作
# ================================================================
confirm_operation() {
    echo ""
    echo -e "${YELLOW}============================================================${NC}"
    echo -e "${YELLOW}  迁移确认${NC}"
    echo -e "${YELLOW}============================================================${NC}"
    echo ""
    echo -e "  远程: ${REMOTE_DB_URL}"
    echo -e "  本地: ${LOCAL_DB_URL}"
    echo ""

    # 检查本地数据库状态并给出相应警告
    local local_tables
    local_tables=$(run_psql -d "$LOCAL_DB_URL" -tAc \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';" \
        2>/dev/null || echo "0")

    if [[ "$local_tables" -gt 0 ]]; then
        echo -e "  ${RED}⚠ 警告：本地数据库已有 ${local_tables} 张表，迁移将覆盖现有数据！${NC}"
        echo ""
        read -r -p "输入 YES 确认迁移（其他任意键取消）: " CONFIRM
        if [[ "$CONFIRM" != "YES" ]]; then
            log_info "已取消迁移"
            exit 0
        fi
    else
        read -r -p "确认开始迁移? [Y/n] " CONFIRM
        if [[ -n "$CONFIRM" && ! "$CONFIRM" =~ ^[Yy]$ ]]; then
            log_info "已取消迁移"
            exit 0
        fi
    fi
}

# ================================================================
# 8. 执行数据库迁移
# ================================================================
execute_migration() {
    log_step "8. 执行数据库迁移"

    # ----- 8a. 导出远程数据库 -----
    log_info "正在从远程数据库导出数据..."
    echo "  （可能需要几分钟，请耐心等待）"

    # stderr 临时文件
    local dump_err
    dump_err=$(mktemp)

    set +e
    run_pg_dump -d "$REMOTE_DB_URL" \
        -Fc \
        --no-owner \
        --no-acl \
        --verbose \
        > "$DUMP_FILE" 2>"$dump_err"
    local dump_exit=$?
    set -e

    if [[ $dump_exit -eq 0 ]]; then
        local dump_size
        dump_size=$(du -h "$DUMP_FILE" | cut -f1)
        log_ok "数据导出完成（转储文件大小: ${dump_size}）"
    else
        log_error "数据导出失败！（退出码: ${dump_exit}）"
        echo "--- 错误输出 ---"
        cat "$dump_err"
        rm -f "$dump_err" "$DUMP_FILE"
        exit 1
    fi
    rm -f "$dump_err"

    # ----- 8b. 导入到本地数据库 -----
    log_info "正在将数据导入本地数据库..."

    local restore_err
    restore_err=$(mktemp)

    set +e
    run_pg_restore -d "$LOCAL_DB_URL" \
        --no-owner \
        --no-acl \
        --clean \
        --if-exists \
        --single-transaction \
        < "$DUMP_FILE" 2>"$restore_err"
    local restore_exit=$?
    set -e

    if [[ $restore_exit -eq 0 ]]; then
        log_ok "数据导入完成"
    elif [[ $restore_exit -eq 1 ]]; then
        # pg_restore 返回 1 通常只是警告（如扩展已存在等），不一定是致命错误
        log_warn "数据导入完成，但有一些警告（通常无害，如扩展已存在）："
        echo "--- 警告输出（前 20 行）---"
        head -20 "$restore_err"
        echo "..."
    else
        log_error "数据导入失败！（退出码: ${restore_exit}）"
        echo "--- 错误输出 ---"
        cat "$restore_err"
        log_info "转储文件保留在: ${DUMP_FILE}（可手动排查）"
        rm -f "$restore_err"
        exit 1
    fi
    rm -f "$restore_err"

    log_ok "数据库迁移完成"
}

# ================================================================
# 9. 清理临时文件
# ================================================================
cleanup() {
    log_step "9. 清理"

    read -r -p "是否删除临时转储文件 ${DUMP_FILE}? [Y/n] " ANSWER
    if [[ -z "$ANSWER" || "$ANSWER" =~ ^[Yy]$ ]]; then
        rm -f "$DUMP_FILE"
        log_ok "临时文件已删除"
    else
        log_info "临时文件已保留: ${DUMP_FILE}"
    fi
}

# ================================================================
# 10. 迁移后提示
# ================================================================
post_migration_hints() {
    echo ""
    echo -e "${GREEN}============================================================${NC}"
    echo -e "${GREEN}  数据库迁移完成！${NC}"
    echo -e "${GREEN}============================================================${NC}"
    echo ""
    echo "后续操作提示："
    echo ""
    echo "  1. 运行数据库迁移（确保 schema 与代码版本一致）："
    echo "     cd ${PROJECT_ROOT}/apps/server"
    echo "     pnpm migration:latest"
    echo ""
    echo "  2. 清空本地 Redis 缓存（避免残留的旧会话干扰）："
    echo "     redis-cli FLUSHALL"
    echo "     （若是 Docker 容器: docker exec <容器名> redis-cli FLUSHALL）"
    echo ""
    echo "  3. 如果使用了 Typesense 搜索引擎，需要重建搜索索引"
    echo ""
    echo "  4. 启动/重启应用服务"
    echo ""
    echo -e "${GREEN}============================================================${NC}"
}

# ================================================================
# 帮助信息
# ================================================================
show_help() {
    cat << 'EOF'

  数据迁移到本地.sh  ——  Docmost 远程数据库 → 本地数据库

  ── 用途 ─────────────────────────────────────────────────────
  从远程 PostgreSQL 数据库导出全部数据，导入到本地 .env 配置的
  目标数据库中。

  ── 用法 ─────────────────────────────────────────────────────
  ./数据迁移到本地.sh
  ./数据迁移到本地.sh --help

  ── 前提条件 ─────────────────────────────────────────────────
  · 本地 PostgreSQL 已运行（原生安装 或 Docker 容器）
  · 本地 Redis 已运行（数据不会迁移，会自动重建）
  · 项目根目录已配置好 .env 文件（含 DATABASE_URL）
  · 能通过网络访问远程 PostgreSQL 数据库

  ── 执行流程 ─────────────────────────────────────────────────
  1.  询问本地 PostgreSQL 是原生还是 Docker 容器
      回答容器名后，脚本通过 docker exec 执行 pg 命令
  2.  检查 .env 文件是否存在
  3.  从 .env 读取 DATABASE_URL 作为目标数据库
      自动处理密码中的特殊字符（= @ # %）和 ORM 参数（?schema=）
  4.  验证本地数据库能否连接，是否有已有数据
  5.  输入远程数据库连接字符串（即远程的 DATABASE_URL）
  6.  验证远程数据库能否连接，显示数据量统计
  7.  确认操作（本地有数据时需输入 YES）
  8.  执行迁移：pg_dump -Fc 导出 → pg_restore 导入
      导出文件暂存在项目 data/ 目录下
  9.  询问是否删除临时转储文件
  10. 提示后续操作

  ── 示例连接字符串 ───────────────────────────────────────────
  postgresql://用户名:密码@主机:5432/数据库名

  ── 注意事项 ─────────────────────────────────────────────────
  · 仅迁移数据库（41 张表），不迁移文件存储和 Redis
  · 迁移后需要手动运行 pnpm migration:latest 确保 schema 一致
  · 迁移后需要清空 Redis（redis-cli FLUSHALL）
  · 如果远程使用 Typesense 搜索，需要在本地重建索引
  · 迁移使用 pg_dump 自定义格式（-Fc），导入时为单事务模式，
    失败时会自动回滚

EOF
    exit 0
}

# ================================================================
# 主流程
# ================================================================
main() {
    case "${1:-}" in
        --help|-h) show_help ;;
    esac

    show_banner
    ask_pg_environment
    pre_check
    read_local_db_url
    verify_local_db
    input_remote_db_url
    verify_remote_db
    confirm_operation
    execute_migration
    cleanup
    post_migration_hints
}

main "$@"
