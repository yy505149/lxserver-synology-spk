#!/bin/sh

echo "Content-Type: application/json"
echo ""

# CGI 环境没有 SYNOPKG_* 变量，按包名固定后再加载公共库
SYNOPKG_PKGNAME="lxserver"
PKG_BASE="/var/packages/${SYNOPKG_PKGNAME}"
TARGET_DIR="${PKG_BASE}/target"
COMMON_LIB="${PKG_BASE}/scripts/lib/common.sh"

if [ ! -r "${COMMON_LIB}" ]; then
  echo '{"success":false,"error":"公共库缺失: lib/common.sh"}'
  exit 0
fi
# shellcheck source=/dev/null
. "${COMMON_LIB}"

PERSIST_DIR="$(lx_persist_dir)"
PORT_FILE="${PERSIST_DIR}/${LX_FILE_PORT}"
BIND_IP_FILE="${PERSIST_DIR}/${LX_FILE_BIND_IP}"
PASSWORD_FILE="${PERSIST_DIR}/${LX_FILE_PASSWORD}"
SOURCE_ENABLED_FILE="${PERSIST_DIR}/${LX_FILE_SOURCE_ENABLED}"
SOURCE_AUTO_UPDATE_FILE="${PERSIST_DIR}/${LX_FILE_SOURCE_AUTO_UPDATE}"
SOURCE_FORCE_UPDATE_FILE="${PERSIST_DIR}/${LX_FILE_SOURCE_FORCE}"
RESTART_LOG="${PERSIST_DIR}/apply-restart.log"

# POSIX 实现的表单解码：+ → 空格，%XX → 字节（先转义反斜杠，避免 printf %b 误解释）
urldecode() {
  raw="$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g')"
  printf '%b' "${raw}"
}

get_form_value() {
  key="$1"
  body="$2"
  raw="$(printf '%s' "$body" | tr '&' '\n' | awk -F= -v k="$key" '$1==k {print substr($0, index($0, "=")+1); exit}')"
  urldecode "$raw"
}

normalize_bool() {
  case "$1" in
    1|true|TRUE|on|ON|yes|YES) echo "1" ;;
    *) echo "0" ;;
  esac
}

# 先写临时文件，全部就绪后再统一改名提交，避免中途失败留下半更新状态
stage_write() {
  stage_tmp="$1.tmp.$$"
  if ! printf '%s\n' "$2" > "${stage_tmp}" 2>/dev/null; then
    rm -f "${stage_tmp}" 2>/dev/null || true
    printf ''
    return 1
  fi
  printf '%s' "${stage_tmp}"
}

if [ "${REQUEST_METHOD}" = "GET" ]; then
  PORT_VALUE="$(lx_read_trim "${PORT_FILE}")"
  BIND_IP_VALUE="$(lx_read_trim "${BIND_IP_FILE}")"
  if [ -z "${PORT_VALUE}" ]; then PORT_VALUE="${LX_PORT_DEFAULT}"; fi
  if [ -z "${BIND_IP_VALUE}" ]; then BIND_IP_VALUE="${LX_BIND_IP_DEFAULT}"; fi
  if [ -f "${PASSWORD_FILE}" ]; then
    HAS_PASSWORD="true"
  else
    HAS_PASSWORD="false"
  fi
  DEFAULT_SOURCE_ENABLED="$(lx_read_flag_default_1 "${SOURCE_ENABLED_FILE}")"
  SOURCE_AUTO_UPDATE_ENABLED="$(lx_read_flag_default_1 "${SOURCE_AUTO_UPDATE_FILE}")"
  printf '{"success":true,"port":"%s","bind_ip":"%s","has_password":%s,"default_source_enabled":"%s","source_auto_update_enabled":"%s","default_source_id":"%s"}\n' \
    "${PORT_VALUE}" "${BIND_IP_VALUE}" "${HAS_PASSWORD}" \
    "${DEFAULT_SOURCE_ENABLED}" "${SOURCE_AUTO_UPDATE_ENABLED}" "${LX_SOURCE_SCRIPT_ID}"
  exit 0
fi

if [ "${REQUEST_METHOD}" != "POST" ]; then
  echo '{"success":false,"error":"Method Not Allowed"}'
  exit 0
fi

read_post_data() {
  length="${CONTENT_LENGTH:-0}"
  case "${length}" in ''|*[!0-9]*) length=0 ;; esac
  if [ "${length}" -le 0 ]; then
    printf ''
    return 0
  fi
  # 优先按 CONTENT_LENGTH 读满；dd 不支持 iflag=fullblock 时回退普通读取
  dd bs=1 count="${length}" iflag=fullblock 2>/dev/null ||
    dd bs=1 count="${length}" 2>/dev/null
}

BODY="$(read_post_data)"
ACTION="$(get_form_value action "$BODY" | tr -d ' \t\r\n')"

if [ ! -d "${PERSIST_DIR}" ] && ! mkdir -p "${PERSIST_DIR}" 2>/dev/null; then
  echo '{"success":false,"error":"无法创建配置目录"}'
  exit 0
fi

if [ "${ACTION}" = "update_source" ]; then
  date +%s > "${SOURCE_FORCE_UPDATE_FILE}" 2>/dev/null || true
  CTL_SCRIPT="${PKG_BASE}/scripts/start-stop-status"
  lx_log "${RESTART_LOG}" "apply.cgi: requested source update"
  # shellcheck disable=SC2016  # $0 故意不展开，由 sh -c 子进程解析
  nohup env SYNOPKG_PKGNAME="${SYNOPKG_PKGNAME}" SYNOPKG_PKGDEST="${TARGET_DIR}" \
    sh -c '"$0" stop && "$0" start' "${CTL_SCRIPT}" >>"${RESTART_LOG}" 2>&1 &
  echo '{"success":true}'
  exit 0
fi

PORT="$(get_form_value port "$BODY" | tr -d ' \t\r\n')"
BIND_IP="$(get_form_value bind_ip "$BODY" | tr -d ' \t\r\n')"
PASSWORD="$(get_form_value password "$BODY")"
DEFAULT_SOURCE_ENABLED="$(normalize_bool "$(get_form_value default_source_enabled "$BODY")")"
SOURCE_AUTO_UPDATE_ENABLED="$(normalize_bool "$(get_form_value source_auto_update_enabled "$BODY")")"

# ---- 全量校验：任一不通过都不写盘 ----
if ! lx_is_positive_int "${PORT}" || [ "${PORT}" -gt 65535 ]; then
  echo '{"success":false,"error":"Invalid port"}'
  exit 0
fi

case "${BIND_IP}" in
  '')
    BIND_IP="${LX_BIND_IP_DEFAULT}"
    ;;
  '0.0.0.0'|'::') ;;
  *)
    echo '{"success":false,"error":"Invalid bind_ip"}'
    exit 0
    ;;
esac

# ---- 暂存：所有目标文件先写临时文件 ----
STAGED=""

# 清理全部已暂存的临时文件（STAGED 为空格分隔的路径列表）
staged_cleanup() {
  # shellcheck disable=SC2086
  for f in ${STAGED}; do
    rm -f "${f}" 2>/dev/null || true
  done
}

PORT_TMP="$(stage_write "${PORT_FILE}" "${PORT}")" || {
  echo '{"success":false,"error":"Failed to stage port"}'
  exit 0
}
STAGED="${PORT_TMP}"
BIND_TMP="$(stage_write "${BIND_IP_FILE}" "${BIND_IP}")" || {
  staged_cleanup
  echo '{"success":false,"error":"Failed to stage bind_ip"}'
  exit 0
}
STAGED="${STAGED} ${BIND_TMP}"
ENABLED_TMP="$(stage_write "${SOURCE_ENABLED_FILE}" "${DEFAULT_SOURCE_ENABLED}")" || {
  staged_cleanup
  echo '{"success":false,"error":"Failed to stage default source flag"}'
  exit 0
}
STAGED="${STAGED} ${ENABLED_TMP}"
AUTO_TMP="$(stage_write "${SOURCE_AUTO_UPDATE_FILE}" "${SOURCE_AUTO_UPDATE_ENABLED}")" || {
  staged_cleanup
  echo '{"success":false,"error":"Failed to stage auto update flag"}'
  exit 0
}
STAGED="${STAGED} ${AUTO_TMP}"

PASSWORD_TMP=""
if [ -n "${PASSWORD}" ]; then
  PASSWORD_TMP="${PASSWORD_FILE}.tmp.$$"
  if ! printf '%s' "${PASSWORD}" > "${PASSWORD_TMP}" 2>/dev/null; then
    rm -f "${PASSWORD_TMP}" 2>/dev/null || true
    staged_cleanup
    echo '{"success":false,"error":"Failed to stage password"}'
    exit 0
  fi
  STAGED="${STAGED} ${PASSWORD_TMP}"
fi

# ---- 提交：统一改名 ----
if ! mv -f "${PORT_TMP}" "${PORT_FILE}" 2>/dev/null ||
  ! mv -f "${BIND_TMP}" "${BIND_IP_FILE}" 2>/dev/null ||
  ! mv -f "${ENABLED_TMP}" "${SOURCE_ENABLED_FILE}" 2>/dev/null ||
  ! mv -f "${AUTO_TMP}" "${SOURCE_AUTO_UPDATE_FILE}" 2>/dev/null; then
  staged_cleanup
  echo '{"success":false,"error":"Failed to write config"}'
  exit 0
fi

if [ -n "${PASSWORD_TMP}" ]; then
  if ! mv -f "${PASSWORD_TMP}" "${PASSWORD_FILE}" 2>/dev/null; then
    rm -f "${PASSWORD_TMP}" 2>/dev/null || true
    echo '{"success":false,"error":"Failed to write password"}'
    exit 0
  fi
  chmod 600 "${PASSWORD_FILE}" >/dev/null 2>&1
fi

CTL_SCRIPT="${PKG_BASE}/scripts/start-stop-status"
lx_log "${RESTART_LOG}" "apply.cgi: requested restart (port=${PORT}, bind_ip=${BIND_IP}, default_source_enabled=${DEFAULT_SOURCE_ENABLED}, source_auto_update_enabled=${SOURCE_AUTO_UPDATE_ENABLED})"
# shellcheck disable=SC2016  # $0 故意不展开，由 sh -c 子进程解析
nohup env SYNOPKG_PKGNAME="${SYNOPKG_PKGNAME}" SYNOPKG_PKGDEST="${TARGET_DIR}" \
  sh -c '"$0" stop && "$0" start' "${CTL_SCRIPT}" >>"${RESTART_LOG}" 2>&1 &

echo '{"success":true}'
exit 0
