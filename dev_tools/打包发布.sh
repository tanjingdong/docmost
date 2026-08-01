#!/usr/bin/env bash
# ================================================================
# Docmost 打包发布脚本（离线部署 / 无 SSH 场景）
#
# 用法:
#   ./打包发布.sh              # 构建并打包
#   ./打包发布.sh --skip-build # 跳过构建（已手动构建时）
#   ./打包发布.sh --help       # 显示帮助
#
# 生成物:
#   项目根目录下 docmost_release_YYYYMMDD_HHMMSS.tar.gz
#
# 服务器端部署:
#   1. 将 tar.gz 复制到服务器（U 盘 / 网络共享 / 其他方式）
#   2. tar xzf docmost_release_xxx.tar.gz
#   3. cd docmost_release_xxx && bash install.sh
# ================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo ""; echo -e "${GREEN}==>${NC} ${BLUE}$*${NC}"; }

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RELEASE_NAME="docmost_release_$(date +%Y%m%d_%H%M%S)"
BUILD_DIR="${PROJECT_ROOT}/${RELEASE_NAME}"
SKIP_BUILD=false

# --help 抢先拦截
for arg in "$@"; do
    if [[ "$arg" == "--help" || "$arg" == "-h" ]]; then
        cat << 'EOF'

  打包发布.sh  ——  Docmost 离线部署打包工具

  ── 用途 ─────────────────────────────────────────────────────
  构建项目并打包为 .tar.gz，用于无 SSH 场景下的手动部署。
  包内含 install.sh，复制到服务器上直接运行即可完成部署。

  ── 用法 ─────────────────────────────────────────────────────
  ./打包发布.sh              # 构建 + 打包
  ./打包发布.sh --skip-build # 跳过构建，只打包已有产物
  ./打包发布.sh --help       # 显示此帮助

  ── 服务器端部署步骤 ──────────────────────────────────────────
  1. 将 tar.gz 复制到服务器
  2. tar xzf docmost_release_YYYYMMDD_HHMMSS.tar.gz
  3. cd docmost_release_YYYYMMDD_HHMMSS
  4. bash install.sh

  ── 注意事项 ─────────────────────────────────────────────────
  · 服务器端需有 Node.js 22+、pnpm 10+、pm2
  · install.sh 支持 releases/current 模式，保留 5 个旧版本
  · .env 和 data/storage 通过 shared/ 软链接保持持久化

EOF
        exit 0
    fi
done

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=true; shift ;;
        *)
            log_error "未知参数: $1（使用 --help 查看帮助）"
            exit 1
            ;;
    esac
done

# ================================================================
# 启动 Banner
# ================================================================
echo ""
echo -e "${BLUE}============================================================${NC}"
echo -e "${BLUE}      Docmost 打包发布工具（离线部署）${NC}"
echo -e "${BLUE}============================================================${NC}"
echo ""

# ================================================================
# 1. 构建
# ================================================================
if [[ "$SKIP_BUILD" == "false" ]]; then
    log_step "1. 构建项目"

    cd "${PROJECT_ROOT}"

    log_info "清理旧产物..."
    rm -rf apps/server/dist apps/client/dist packages/editor-ext/dist

    log_info "安装依赖..."
    pnpm install --frozen-lockfile

    log_info "编译所有包..."
    pnpm build || { log_error "构建失败"; exit 1; }

    # 验证关键产物
    if [[ ! -f "apps/server/dist/main.js" ]]; then
        log_error "服务端构建产物缺失: apps/server/dist/main.js"
        exit 1
    fi
    if [[ ! -d "apps/client/dist" ]]; then
        log_error "客户端构建产物缺失: apps/client/dist/"
        exit 1
    fi

    log_ok "构建完成"
else
    log_step "1. 构建项目 [跳过]"

    # 快速检查已有产物
    if [[ ! -f "${PROJECT_ROOT}/apps/server/dist/main.js" ]]; then
        log_warn "未找到 apps/server/dist/main.js，可能需要先构建"
    fi
fi

# ================================================================
# 2. 打包
# ================================================================
log_step "2. 打包发布文件"

cd "${PROJECT_ROOT}"

log_info "创建发布目录: ${BUILD_DIR}"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

# 创建子目录结构（与项目一致）
log_info "复制构建产物..."
mkdir -p "${BUILD_DIR}/apps/server"
mkdir -p "${BUILD_DIR}/apps/client"
mkdir -p "${BUILD_DIR}/packages/editor-ext"
mkdir -p "${BUILD_DIR}/packages/base-formula"

cp -r apps/server/dist        "${BUILD_DIR}/apps/server/"
cp -r apps/client/dist         "${BUILD_DIR}/apps/client/"
cp apps/server/package.json    "${BUILD_DIR}/apps/server/"
cp apps/client/package.json    "${BUILD_DIR}/apps/client/"
cp -r packages/editor-ext/dist "${BUILD_DIR}/packages/editor-ext/" 2>/dev/null || true
cp packages/editor-ext/package.json "${BUILD_DIR}/packages/editor-ext/" 2>/dev/null || true
cp -r packages/base-formula/dist "${BUILD_DIR}/packages/base-formula/" 2>/dev/null || true
cp packages/base-formula/package.json "${BUILD_DIR}/packages/base-formula/" 2>/dev/null || true
cp package.json pnpm-workspace.yaml pnpm-lock.yaml .npmrc "${BUILD_DIR}/"
cp -r patches "${BUILD_DIR}/" 2>/dev/null || true
cp -r dev_tools "${BUILD_DIR}/"

log_info "生成 install.sh ..."

cat > "${BUILD_DIR}/install.sh" << 'INSTALL_SCRIPT'
#!/usr/bin/env bash
# ================================================================
# Docmost 服务器端安装脚本（由 打包发布.sh 生成）
# ================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo ""; echo -e "${GREEN}==>${NC} ${BLUE}$*${NC}"; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo ""
echo -e "${BLUE}============================================================${NC}"
echo -e "${BLUE}      Docmost 服务器端安装${NC}"
echo -e "${BLUE}============================================================${NC}"
echo ""

# ---- 1. 输入部署路径 ----
log_step "1. 输入部署路径"

echo "请输入应用部署目录（例如 /opt/docmost）。"
echo "如果目录不存在，将自动创建。"
echo ""
while true; do
    read -r -p "部署路径: " DEPLOY_PATH
    if [[ -z "$DEPLOY_PATH" ]]; then
        log_error "路径不能为空"
        continue
    fi
    if [[ "$DEPLOY_PATH" != /* ]]; then
        log_error "请输入绝对路径（以 / 开头）"
        continue
    fi
    break
done

echo ""
echo "即将部署到: ${DEPLOY_PATH}"
echo -e "  ${YELLOW}注意：该目录下的 apps/、packages/ 等文件将被覆盖！${NC}"
read -r -p "确认继续? [y/N] " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    log_info "已取消"
    exit 0
fi

# ---- 2. 部署文件 ----
log_step "2. 部署文件"

mkdir -p "${DEPLOY_PATH}"

for item in apps packages package.json pnpm-workspace.yaml pnpm-lock.yaml .npmrc patches dev_tools; do
    if [[ -e "${SCRIPT_DIR}/$item" ]]; then
        rm -rf "${DEPLOY_PATH:?}/${item}"
        cp -r "${SCRIPT_DIR}/$item" "${DEPLOY_PATH}/"
        log_info "已部署: ${item}"
    fi
done

log_ok "文件部署完成"

# ---- 3. 安装生产依赖 ----
log_step "3. 安装生产依赖"

cd "${DEPLOY_PATH}"
if ! command -v pnpm &>/dev/null; then
    log_error "未找到 pnpm，请先安装 Node.js 22+ 和 pnpm"
    exit 1
fi

pnpm install --frozen-lockfile --prod || {
    log_error "依赖安装失败"
    exit 1
}
log_ok "依赖安装完成"

# ---- 完成 ----
echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN}  安装完成！${NC}"
echo -e "${GREEN}============================================================${NC}"
echo ""
echo "请运维管理员执行以下操作:"
echo ""
echo "  1. 部署前备份: 备份 ${DEPLOY_PATH} 和数据库"
echo "  2. 确认 .env 配置正确: ${DEPLOY_PATH}/.env"
echo "  3. 重启服务:    pm2 restart docmost-server"
echo ""
echo "  如需回滚: 用备份恢复后重启"
echo -e "${GREEN}============================================================${NC}"
INSTALL_SCRIPT

chmod +x "${BUILD_DIR}/install.sh"
log_ok "install.sh 已生成"

# ---- 打包 .tar.gz ----
log_info "打包 ${RELEASE_NAME}.tar.gz ..."

cd "${PROJECT_ROOT}"
tar czf "${RELEASE_NAME}.tar.gz" "$RELEASE_NAME" 2>/dev/null

ARCHIVE_SIZE=$(du -h "${RELEASE_NAME}.tar.gz" | cut -f1)
log_ok "打包完成"

# ---- 清理临时目录 ----
rm -rf "$BUILD_DIR"

# ================================================================
# 完成
# ================================================================
echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${GREEN}  打包完成！${NC}"
echo -e "${GREEN}============================================================${NC}"
echo ""
echo "  文件: ${PROJECT_ROOT}/${RELEASE_NAME}.tar.gz (${ARCHIVE_SIZE})"
echo ""
echo "  服务器端部署步骤:"
echo "    1. 将 ${RELEASE_NAME}.tar.gz 复制到服务器"
echo "    2. tar xzf ${RELEASE_NAME}.tar.gz"
echo "    3. cd ${RELEASE_NAME} && bash install.sh"
echo ""
echo "  可配置环境变量（服务器端）:"
echo "    DOCMOST_SERVER_PATH     服务器路径（默认 /opt/docmost）"
echo -e "${GREEN}============================================================${NC}"
