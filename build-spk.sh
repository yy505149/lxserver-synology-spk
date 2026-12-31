#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${SCRIPT_DIR}/.spk-build"
SPK_META_DIR="${SCRIPT_DIR}/spk"
OUTPUT_DIR="${SCRIPT_DIR}/dist/spk"
SOURCE_DIR="${WORK_DIR}/lxserver-src"
TARGET_ARCH_TAG="${TARGET_ARCH_TAG:-$(uname -m)}"

LXSERVER_REPO="${LXSERVER_REPO:-https://github.com/XCQ0607/lxserver.git}"
LXSERVER_REF="${LXSERVER_REF:-main}"

PKG_NAME="lxserver"
SPK_VERSION_OVERRIDE="${SPK_VERSION_OVERRIDE:-}"

# 内置运行时：群晖套件中心最高只提供 Node.js v20，而 lxserver 要求 >=22.13（node:sqlite 自 22.5 起内置），
# 因此构建时下载官方 Node 22 二进制随包分发，启动脚本优先使用它
NODE_RUNTIME_VERSION="${NODE_RUNTIME_VERSION:-v22.24.0}"

need_cmd() {
  local name="$1"
  if command -v "${name}" >/dev/null 2>&1; then
    return 0
  fi
  echo "错误: 未找到命令「${name}」。请先安装后再试。" >&2
  if [ "${name}" = "node" ] || [ "${name}" = "npm" ]; then
    echo "Ubuntu / Debian 示例：" >&2
    echo "  curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -" >&2
    echo "  sudo apt-get update && sudo apt-get install -y nodejs" >&2
  fi
  exit 1
}

normalize_lf() {
  local file="$1"
  # Remove CR characters to avoid DSM script execution failures.
  perl -pi -e 's/\r$//' "${file}"
}

# 对构建产物副本统一 LF：只处理拷贝后的文件，绝不改写仓库源文件
normalize_lf_tree() {
  local target="$1"
  [ -e "${target}" ] || return 0
  if [ -d "${target}" ]; then
    local f
    while IFS= read -r -d '' f; do
      normalize_lf "${f}"
    done < <(find "${target}" -type f -print0)
  else
    normalize_lf "${target}"
  fi
}

need_cmd git
need_cmd node
need_cmd npm
need_cmd tar
need_cmd perl
need_cmd curl

NODE_MAJOR="$(node -p "parseInt(process.versions.node.split('.')[0], 10)")"
if [ "${NODE_MAJOR}" -lt 22 ]; then
  echo "错误: Node 版本需 >= 22（与上游 engines 对齐），当前: $(node -v)" >&2
  exit 1
fi

ARCH="$(uname -m)"
echo "==> 构建机架构: ${ARCH}（应与群晖 CPU 架构一致）"
case "${ARCH}" in
  x86_64|amd64) echo "    适用于常见 Intel/AMD 群晖（x86_64）。" ;;
  aarch64|arm64) echo "    适用于 ARM64 群晖（aarch64）。" ;;
  armv7l|armv7) echo "    适用于老机型 ARMv7 群晖（armv7）。" ;;
  *) echo "    警告: 非常见架构，请自行确认与 NAS 一致。" ;;
esac
echo "==> 包仓库: ${SCRIPT_DIR}"
echo "==> 源码仓库: ${LXSERVER_REPO}"
echo "==> 源码分支: ${LXSERVER_REF}"
echo "==> Node: $(node -v), npm: $(npm -v)"
echo ""

echo "[1/9] 清理构建目录"
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}/package" "${OUTPUT_DIR}"

echo "[2/9] 下载内置 Node 运行时 ${NODE_RUNTIME_VERSION}"
case "${TARGET_ARCH_TAG}" in
  x86_64) NODE_DIST_ARCH="x64" ;;
  aarch64) NODE_DIST_ARCH="arm64" ;;
  *)
    echo "错误: 不支持的架构「${TARGET_ARCH_TAG}」，内置 Node 仅提供 x86_64 / aarch64" >&2
    exit 1
    ;;
esac
NODE_DIST_NAME="node-${NODE_RUNTIME_VERSION}-linux-${NODE_DIST_ARCH}"
NODE_DIST_URL="https://nodejs.org/dist/${NODE_RUNTIME_VERSION}/${NODE_DIST_NAME}.tar.xz"
echo "    下载 ${NODE_DIST_URL}"
curl -fsSL --connect-timeout 15 --retry 3 -o "${WORK_DIR}/${NODE_DIST_NAME}.tar.xz" "${NODE_DIST_URL}"
curl -fsSL --connect-timeout 15 --retry 3 -o "${WORK_DIR}/SHASUMS256.txt" \
  "https://nodejs.org/dist/${NODE_RUNTIME_VERSION}/SHASUMS256.txt"
(cd "${WORK_DIR}" && grep " ${NODE_DIST_NAME}\.tar\.xz$" SHASUMS256.txt | sha256sum -c -)
mkdir -p "${WORK_DIR}/node-runtime"
tar -xJf "${WORK_DIR}/${NODE_DIST_NAME}.tar.xz" -C "${WORK_DIR}/node-runtime"
mv "${WORK_DIR}/node-runtime/${NODE_DIST_NAME}" "${WORK_DIR}/node-runtime/node"
# 内置运行时必须自带 node:sqlite，否则上游 openlist 备份模块在启动时直接崩掉
"${WORK_DIR}/node-runtime/node/bin/node" -e "require('node:sqlite')"
echo "    内置 Node 就绪: $("${WORK_DIR}/node-runtime/node/bin/node" -v)（含 node:sqlite）"

echo "[3/9] 拉取 lxserver 源码"
git clone --depth 1 --branch "${LXSERVER_REF}" "${LXSERVER_REPO}" "${SOURCE_DIR}"
if [ -n "${SPK_VERSION_OVERRIDE}" ]; then
  PKG_VERSION="${SPK_VERSION_OVERRIDE}"
else
  PKG_VERSION="$(node -p "require('${SOURCE_DIR//\\/\\\\}/package.json').version")"
fi
SPK_NAME="${PKG_NAME}-${PKG_VERSION}-${TARGET_ARCH_TAG}.spk"
SPK_INFO_VERSION="${PKG_VERSION}"

echo "[init] 跳过 Electron 二进制下载（SPK 构建不需要）"
export ELECTRON_SKIP_BINARY_DOWNLOAD=1

echo "[4/9] 安装依赖（含 dev）"
cd "${SOURCE_DIR}"
npm ci

echo "[5/9] 编译产物（跳过 npm prebuild 网络下载）"
npx rimraf server
npx tsc --project tsconfig.json
npx tsc-alias -p tsconfig.json

echo "[6/9] 移除开发依赖"
npm prune --omit=dev

echo "[7/9] 组装 package.tgz"
mkdir -p "${WORK_DIR}/app"
cp -R "${SOURCE_DIR}/server" "${WORK_DIR}/app/"
cp -R "${SOURCE_DIR}/public" "${WORK_DIR}/app/"
cp -R "${SOURCE_DIR}/node_modules" "${WORK_DIR}/app/"
cp "${SOURCE_DIR}/index.js" "${WORK_DIR}/app/"
cp "${SOURCE_DIR}/config.js" "${WORK_DIR}/app/"
cp "${SOURCE_DIR}/package.json" "${WORK_DIR}/app/"
cp -R "${WORK_DIR}/node-runtime" "${WORK_DIR}/app/runtime"
cp -R "${SPK_META_DIR}/ui" "${WORK_DIR}/ui"
chmod +x "${WORK_DIR}/ui/apply.cgi"

echo "[init] 规范换行符（仅处理构建副本，强制 LF）"
normalize_lf_tree "${WORK_DIR}/ui"

# 校验上游 package.json 的 files 字段未包含未打包内容，避免新增产物被静默漏掉
SOURCE_DIR="${SOURCE_DIR}" node -e '
const fs = require("fs");
const path = require("path");
const src = process.env.SOURCE_DIR;
const pkg = JSON.parse(fs.readFileSync(path.join(src, "package.json"), "utf8"));
const packed = new Set(["server", "public", "node_modules", "index.js", "config.js", "package.json"]);
const extra = (pkg.files || []).map((f) => f.replace(/\/+$/, "")).filter((f) => !packed.has(f));
if (extra.length) {
  console.error("错误: 上游 package.json 的 files 字段包含未打包内容: " + extra.join(", "));
  process.exit(1);
}
'

tar -czf "${WORK_DIR}/package/package.tgz" -C "${WORK_DIR}" app ui

echo "[8/9] 复制 SPK 元信息"
cp "${SPK_META_DIR}/INFO" "${WORK_DIR}/package/INFO"
node -e "const fs=require('fs'); const p='${WORK_DIR}/package/INFO'; let s=fs.readFileSync(p,'utf8'); s=s.replace(/^version=\"[^\"]+\"/m, 'version=\"${SPK_INFO_VERSION}\"'); fs.writeFileSync(p,s,'utf8');"
mkdir -p "${WORK_DIR}/package/scripts" "${WORK_DIR}/package/conf"
cp -R "${SPK_META_DIR}/scripts/." "${WORK_DIR}/package/scripts/"
cp -R "${SPK_META_DIR}/conf/." "${WORK_DIR}/package/conf/"
cp "${SPK_META_DIR}/PACKAGE_ICON.PNG" "${WORK_DIR}/package/PACKAGE_ICON.PNG"
cp "${SPK_META_DIR}/PACKAGE_ICON_256.PNG" "${WORK_DIR}/package/PACKAGE_ICON_256.PNG"
cp -R "${SPK_META_DIR}/WIZARD_UIFILES" "${WORK_DIR}/package/WIZARD_UIFILES"

echo "[init] 规范换行符（仅处理构建副本，强制 LF）"
normalize_lf_tree "${WORK_DIR}/package/scripts"
normalize_lf_tree "${WORK_DIR}/package/conf"
normalize_lf_tree "${WORK_DIR}/package/WIZARD_UIFILES"
normalize_lf_tree "${WORK_DIR}/package/INFO"

find "${WORK_DIR}/package/scripts" -type f -exec chmod +x {} +

echo "[9/9] 打包 SPK"
tar --format=ustar -cf "${OUTPUT_DIR}/${SPK_NAME}" \
  -C "${WORK_DIR}/package" \
  INFO PACKAGE_ICON.PNG PACKAGE_ICON_256.PNG package.tgz scripts conf WIZARD_UIFILES
echo "完成: ${OUTPUT_DIR}/${SPK_NAME}"
