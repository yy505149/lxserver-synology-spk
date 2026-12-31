#!/bin/sh
# shellcheck disable=SC2034
# LXServer SPK 公共库：包路径常量、持久化文件名与通用函数。
# 仅供 spk/scripts/* 与 spk/ui/apply.cgi source，禁止独立执行。
# 注：SC2034 常量在本文件内不使用，它们由 source 本文件的脚本消费。

# ---- 包与目录常量（apply.cgi 等无 SYNOPKG_* 环境时按包名回退） ----
LX_PKG_NAME="${SYNOPKG_PKGNAME:-lxserver}"
LX_PKG_BASE="/var/packages/${LX_PKG_NAME}"
LX_TARGET_DIR="${SYNOPKG_PKGDEST:-${LX_PKG_BASE}/target}"
LX_PKG_VAR_DIR="${LX_TARGET_DIR}/var"
LX_SHARED_NAME="lxserver"
LX_SHARED_BASE="${LX_PKG_BASE}/shares/${LX_SHARED_NAME}"
LX_PERSIST_SUBDIR="synology-pkg-var"

# ---- 默认配置 ----
LX_PORT_DEFAULT="9527"
LX_BIND_IP_DEFAULT="::"
LX_SOURCE_URL="https://m-api.ceseet.me/script"
LX_SOURCE_SCRIPT_ID="musicapi.js"
LX_SOURCE_SCRIPT_NAME="默认聚合音源"

# ---- 持久化文件名（位于共享目录 synology-pkg-var 下） ----
LX_FILE_PORT="port"
LX_FILE_BIND_IP="bind_ip"
LX_FILE_PASSWORD="admin_password"
LX_FILE_MAX_DOWNLOADS="max_concurrent_cache_downloads"
LX_FILE_SOURCE_ENABLED="default_source_enabled"
LX_FILE_SOURCE_AUTO_UPDATE="source_auto_update_enabled"
LX_FILE_SOURCE_FORCE="source_force_update"

# 读取文件内容并去除首尾空白；文件不存在时输出空
lx_read_trim() {
  if [ -f "$1" ]; then
    tr -d ' \t\r\n' < "$1" 2>/dev/null || true
  else
    printf ''
  fi
}

# 读取开关型配置：文件缺失按 1（开启），0/false/off/no 按 0，其余按 1
lx_read_flag_default_1() {
  if [ ! -f "$1" ]; then
    echo "1"
    return 0
  fi
  v="$(lx_read_trim "$1")"
  case "${v}" in
    0|false|FALSE|off|OFF|no|NO) echo "0" ;;
    *) echo "1" ;;
  esac
}

# 判断字符串是否为正整数（用于端口、并发数等）
lx_is_positive_int() {
  case "$1" in
    ''|*[!0-9]*|0) return 1 ;;
    *) return 0 ;;
  esac
}

# 探测共享目录：优先 /var/packages/<pkg>/shares/lxserver，其次 /volume*/lxserver
# 成功时输出路径并返回 0
lx_share_root() {
  root="${LX_SHARED_BASE}"
  if [ ! -d "${root}" ]; then
    for v in /volume*; do
      [ -d "${v}" ] || continue
      case "${v}" in
        /volume[0-9]*)
          if [ -d "${v}/${LX_SHARED_NAME}" ]; then
            root="${v}/${LX_SHARED_NAME}"
            break
          fi
          ;;
      esac
    done
  fi
  [ -d "${root}" ] || return 1
  printf '%s' "${root}"
}

# 判断路径是否为已挂载的挂载点（防止卷未挂载时把目录建到根文件系统上）
lx_is_mounted() {
  grep -q " $1 " /proc/mounts 2>/dev/null
}

# 共享目录自愈：缺失时尝试以当前用户补建并修正属主。
# 背景：DSM 的 data-share 在共享目录被绕过 DSM 删除后，可能因内部注册残留
# 误判“已存在”而跳过重建，导致服务启动时找不到共享目录。
# 套件以包用户运行（不申请 root）：仅当卷根目录可写时能自动补建；
# 否则返回 1，由 lx_share_missing_hint 提示用户手动创建。
# 成功返回 0；卷未挂载或无权限时返回 1。
lx_ensure_share_root() {
  root="$(lx_share_root)" || root=""
  created=0
  if [ -z "${root}" ]; then
    target=""
    if [ -L "${LX_SHARED_BASE}" ]; then
      # DSM 已建软链接：只补建链接目标（与 DSM 选择的卷保持一致）；
      # 链接指向的卷未挂载时不改用其他卷，避免状态分裂，交由启动报错
      target="$(readlink "${LX_SHARED_BASE}" 2>/dev/null || true)"
      case "${target}" in
        /volume[0-9]*/*)
          lx_is_mounted "${target%/*}" || return 1
          ;;
        *)
          return 1
          ;;
      esac
    else
      # 无软链接（异常情况）：在第一个已挂载的卷上补建
      for v in /volume*; do
        case "${v}" in
          /volume[0-9]*)
            lx_is_mounted "${v}" || continue
            target="${v}/${LX_SHARED_NAME}"
            break
            ;;
        esac
      done
    fi
    [ -n "${target}" ] || return 1
    mkdir -p "${target}" 2>/dev/null || return 1
    created=1
    root="${target}"
  fi
  # 属主应为包用户：新建目录、或被手工建成其他属主时纠正（已属包用户则跳过）
  owner="$(stat -c %U "${root}" 2>/dev/null || true)"
  if [ "${created}" = "1" ] || { [ -n "${owner}" ] && [ "${owner}" != "${LX_PKG_NAME}" ]; }; then
    chown "${LX_PKG_NAME}:${LX_PKG_NAME}" "${root}" 2>/dev/null || true
  fi
  lx_share_root >/dev/null 2>&1
}

# 共享目录不可用时的用户提示：写入 SYNOPKG_TEMP_LOGFILE（DSM 在安装/启动后展示给用户），并输出到 stderr
lx_share_missing_hint() {
  target="${LX_SHARED_BASE}"
  if [ -L "${LX_SHARED_BASE}" ]; then
    target="$(readlink "${LX_SHARED_BASE}" 2>/dev/null || true)"
  fi
  case "${target}" in
    /volume[0-9]*/*) ;;
    *) target="/volume1/${LX_SHARED_NAME}" ;;
  esac
  case "${SYNOPKG_DSM_LANGUAGE:-enu}" in
    chs)
      msg="共享目录不可用（缺失或不可写）：${target}
请通过 SSH 执行创建：
mkdir -p ${target} && chown ${LX_PKG_NAME}:${LX_PKG_NAME} ${target}
或在 File Station 中创建共享文件夹 ${LX_SHARED_NAME}，然后重启套件。"
      ;;
    cht)
      msg="共用目錄不可用（缺失或不可寫）：${target}
請透過 SSH 執行建立：
mkdir -p ${target} && chown ${LX_PKG_NAME}:${LX_PKG_NAME} ${target}
或在 File Station 中建立共用資料夾 ${LX_SHARED_NAME}，然後重新啟動套件。"
      ;;
    *)
      msg="Shared folder unavailable (missing or not writable): ${target}
Create it via SSH:
mkdir -p ${target} && chown ${LX_PKG_NAME}:${LX_PKG_NAME} ${target}
Or create the shared folder '${LX_SHARED_NAME}' in File Station, then restart the package."
      ;;
  esac
  if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
    printf '%s\n' "${msg}" > "${SYNOPKG_TEMP_LOGFILE}" 2>/dev/null || true
  fi
  printf '%s\n' "${msg}" >&2
}

# 持久化配置目录：共享目录不可用时回退到套件 target/var
lx_persist_dir() {
  root="$(lx_share_root)" || root=""
  if [ -n "${root}" ]; then
    printf '%s/%s' "${root}" "${LX_PERSIST_SUBDIR}"
  else
    printf '%s' "${LX_PKG_VAR_DIR}"
  fi
}

# 追加一行日志：lx_log <日志文件> <内容>
lx_log() {
  printf '[%s] %s\n' "$(date '+%F %T' 2>/dev/null || echo '---- -- --:--:--')" "$2" >> "$1" 2>/dev/null || true
}

# 原子写入：先写临时文件再改名，避免半写状态。lx_atomic_write <目标文件> <内容>
lx_atomic_write() {
  tmp="$1.tmp.$$"
  printf '%s\n' "$2" > "${tmp}" 2>/dev/null || {
    rm -f "${tmp}" 2>/dev/null || true
    return 1
  }
  mv -f "${tmp}" "$1" 2>/dev/null || {
    rm -f "${tmp}" 2>/dev/null || true
    return 1
  }
}
