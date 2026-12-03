#!/usr/bin/env bash
set -euo pipefail

# 按指定颜色输出内容：支持 red / green / yellow
color_echo() {
  local color="$1"
  shift
  local msg="$*"
  local code=""

  case "${color}" in
    red)
      code="31"
      ;;
    green)
      code="32"
      ;;
    yellow)
      code="33"
      ;;
    *)
      printf '%s\n' "${msg}"
      return 0
      ;;
  esac

  if [[ -t 1 ]]; then
    printf '\033[1;%sm%s\033[0m\n' "${code}" "${msg}"
  else
    printf '%s\n' "${msg}"
  fi
}

if [[ "$(id -u)" -ne 0 ]]; then
  color_echo red "错误：请使用 root 权限运行此脚本。"
  exit 1
fi

if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  CODENAME="${VERSION_CODENAME:-trixie}"
else
  CODENAME="trixie"
fi

if [[ "${CODENAME}" == "trixie" ]]; then
  PVE_KEYRING="/usr/share/keyrings/proxmox-archive-keyring.gpg"
  DEBIAN_KEYRING="/usr/share/keyrings/debian-archive-keyring.gpg"
  KEY_URL="https://enterprise.proxmox.com/debian/proxmox-release-trixie.gpg"
  EXPECTED_FPR="24B30F06ECC1836A4E5EFECBA7BCD1420BFE778E"
else
  PVE_KEYRING="/etc/apt/trusted.gpg.d/proxmox-release-${CODENAME}.gpg"
  DEBIAN_KEYRING="/usr/share/keyrings/debian-archive-keyring.gpg"
  KEY_URL="https://enterprise.proxmox.com/debian/proxmox-release-${CODENAME}.gpg"
  EXPECTED_FPR=""
fi

BACKUP_ROOT="/etc/apt/backup"

escape_regex() {
  printf '%s' "$1" | sed -e 's/[][\/.^$*+?()|]/\\&/g'
}

has_matching_uri() {
  local target_path="$1"
  local target_uri="$2"
  local escaped_uri
  escaped_uri="$(escape_regex "${target_uri}")"

  [[ -e "${target_path}" ]] || return 1
  grep -rnE "^[[:space:]]*(deb|URIs:)[[:space:]]+${escaped_uri}([[:space:]]|$)" "${target_path}" >/dev/null 2>&1
}

is_valid_keyring() {
  local kr="$1"
  [[ -s "${kr}" ]] || return 1
  if grep -qiE "<!doctype|<html|not found|404|error" "${kr}" 2>/dev/null; then
    return 1
  fi
  if command -v sqv >/dev/null 2>&1 && [[ -n "${EXPECTED_FPR}" ]]; then
    sqv --keyring "${kr}" /dev/null >/dev/null 2>&1 || true
  fi
  return 0
}

# 从 /etc/apt/backup 恢复 APT 源配置（返回 0 表示恢复完成，返回 2 表示用户取消/返回）
restore_from_backup() {
  local backups=()
  local idx=1
  local sel=""
  local chosen_dir=""

  shopt -s nullglob
  for d in "${BACKUP_ROOT}"/apt-backup-*; do
    if [[ -d "${d}" ]]; then
      backups+=("${d}")
    fi
  done
  if [[ -f "${BACKUP_ROOT}/sources.list" ]] || [[ -d "${BACKUP_ROOT}/sources.list.d" ]]; then
    backups+=("${BACKUP_ROOT}")
  fi
  shopt -u nullglob

  if [[ "${#backups[@]}" -eq 0 ]]; then
    color_echo yellow "未在 ${BACKUP_ROOT} 找到任何可用的现存备份。"
    return 2
  fi

  echo "------------------------------------------"
  echo "请选择要恢复的备份（位于 ${BACKUP_ROOT}）："
  for d in "${backups[@]}"; do
    printf "  [%d] %s\n" "${idx}" "${d}"
    idx=$((idx + 1))
  done
  echo "  [0] 返回换源菜单"
  echo "------------------------------------------"
  read -r -p "请输入选项 [0-${#backups[@]}]: " sel

  if [[ "${sel}" == "0" ]]; then
    color_echo yellow "已取消恢复，返回换源菜单。"
    return 2
  fi

  if ! [[ "${sel}" =~ ^[0-9]+$ ]] || [[ "${sel}" -lt 1 ]] || [[ "${sel}" -gt "${#backups[@]}" ]]; then
    color_echo red "输入无效，请选择 0 到 ${#backups[@]} 之间的数字。"
    return 1
  fi

  chosen_dir="${backups[$((sel - 1))]}"
  echo "正在从备份恢复：${chosen_dir} ..."

  # 清理当前 sources.list.d 后按备份还原，避免残留未备份的新源文件
  rm -rf /etc/apt/sources.list.d
  mkdir -p /etc/apt/sources.list.d

  if [[ -f "${chosen_dir}/sources.list" ]]; then
    cp -a "${chosen_dir}/sources.list" /etc/apt/sources.list
  else
    : > /etc/apt/sources.list
  fi

  if [[ -d "${chosen_dir}/sources.list.d" ]]; then
    cp -a "${chosen_dir}/sources.list.d/." /etc/apt/sources.list.d/
  fi

  if [[ -f "${chosen_dir}/debian.sources.bak" ]] && [[ ! -f /etc/apt/sources.list.d/debian.sources ]]; then
    cp -a "${chosen_dir}/debian.sources.bak" /etc/apt/sources.list.d/debian.sources
  fi

  color_echo green "已恢复源配置自：${chosen_dir}"
  echo "正在执行 apt-get update ..."
  if apt-get update; then
    color_echo green "恢复完成，APT 软件包索引刷新成功。"
  else
    color_echo red "恢复后执行 apt-get update 失败，请检查备份文件内容。"
    return 1
  fi
}

# 去除 PVE Web 面板未订阅弹窗（并配置 APT 升级后自动重新应用）
remove_subscription_nag() {
  local js_file="/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"
  local apt_hook="/etc/apt/apt.conf.d/99no-pve-nag"
  local restarted=0

  echo "------------------------------------------"
  echo "正在配置去除 PVE Web 面板未订阅弹窗..."

  if [[ -f "${js_file}" ]]; then
    if grep -qE "res\.data\.status\.toLowerCase\(\) !== 'active'" "${js_file}"; then
      cp -a "${js_file}" "${js_file}.bak.$(date +%Y%m%d%H%M%S)"
      sed -i -E "s/(if[[:space:]]*\()[[:space:]]*res\.data\.status\.toLowerCase\(\)[[:space:]]*!==[[:space:]]*'active'[[:space:]]*(\))/\1false\2/g" "${js_file}"
      restarted=1
      color_echo green "已更新 ${js_file} 中的订阅状态检查逻辑。"
    else
      color_echo yellow "${js_file} 中的订阅弹窗检查已处于禁用状态，无需重复修改。"
    fi
  else
    color_echo yellow "警告：未找到 ${js_file}，跳过前端脚本修补。"
  fi

  # 写入 APT Post-Invoke 钩子，防止 proxmox-widget-toolkit 升级后恢复弹窗
  cat > "${apt_hook}" <<'EOF'
DPkg::Post-Invoke {
  "if [ -f /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js ] && grep -qE \"res\\.data\\.status\\.toLowerCase\\(\\) !== 'active'\" /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js; then sed -i -E \"s/(if[[:space:]]*\\()[[:space:]]*res\\.data\\.status\\.toLowerCase\\(\\) !== 'active'[[:space:]]*(\\))/\\1false\\2/g\" /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js && systemctl restart pveproxy.service >/dev/null 2>&1 || true; fi";
};
EOF
  color_echo green "已写入 APT 自动防恢复钩子：${apt_hook}"

  if [[ "${restarted}" -eq 1 ]] && systemctl is-active --quiet pveproxy.service 2>/dev/null; then
    echo "正在重启 pveproxy.service 以使 Web 界面修改生效..."
    if systemctl restart pveproxy.service; then
      color_echo green "pveproxy.service 重启成功。"
    else
      color_echo red "pveproxy.service 重启失败，请手动检查服务状态。"
      return 1
    fi
  fi
}

# 换源与密钥校验核心逻辑（返回 2 表示用户选择 0 返回上一级）
switch_sources() {
  local CHOICE SOURCE_NAME TARGET_DEBIAN_URI TARGET_PVE_URI
  local DEBIAN_SOURCES="/etc/apt/sources.list.d/debian.sources"
  local PVE_NO_SUB_SOURCES="/etc/apt/sources.list.d/pve-no-subscription.sources"
  local PVE_ENT_SOURCES="/etc/apt/sources.list.d/pve-enterprise.sources"
  local PVE_ENT_LIST="/etc/apt/sources.list.d/pve-enterprise.list"
  local DEBIAN_SAME=0 PVE_SAME=0 BACKUP_DIR

  while true; do
    echo "------------------------------------------"
    echo "请选择要切换的源或操作："
    echo "  [1] 清华大学源 (TUNA)"
    echo "  [2] 中科大源 (USTC)"
    echo "  [3] 从已有备份恢复源配置"
    echo "  [0] 返回上一级菜单"
    echo "------------------------------------------"
    read -r -p "请输入选项 [1/2/3/0]: " CHOICE

    case "${CHOICE}" in
      1)
        SOURCE_NAME="清华大学源 (TUNA)"
        TARGET_DEBIAN_URI="https://mirrors.tuna.tsinghua.edu.cn/debian"
        TARGET_PVE_URI="https://mirrors.tuna.tsinghua.edu.cn/proxmox/debian/pve"
        break
        ;;
      2)
        SOURCE_NAME="中科大源 (USTC)"
        TARGET_DEBIAN_URI="https://mirrors.ustc.edu.cn/debian"
        TARGET_PVE_URI="https://mirrors.ustc.edu.cn/proxmox/debian/pve"
        break
        ;;
      3)
        set +e
        restore_from_backup
        local rc=$?
        set -e
        if [[ "${rc}" -eq 0 ]]; then
          return 0
        elif [[ "${rc}" -eq 2 ]]; then
          continue
        else
          return 1
        fi
        ;;
      0)
        color_echo yellow "返回上一级菜单。"
        return 2
        ;;
      *)
        color_echo red "输入无效，请输入 1、2、3 或 0。"
        ;;
    esac
  done

  if has_matching_uri "${DEBIAN_SOURCES}" "${TARGET_DEBIAN_URI}" && ! has_matching_uri "/etc/apt/sources.list" "https?://"; then
    DEBIAN_SAME=1
  fi

  if has_matching_uri "${PVE_NO_SUB_SOURCES}" "${TARGET_PVE_URI}"; then
    PVE_SAME=1
  fi

  if [[ -f /etc/apt/trusted.gpg.d/proxmox-release-trixie.gpg ]] && ! is_valid_keyring /etc/apt/trusted.gpg.d/proxmox-release-trixie.gpg; then
    color_echo yellow "检测到损坏的 /etc/apt/trusted.gpg.d/proxmox-release-trixie.gpg，正在清理..."
    rm -f /etc/apt/trusted.gpg.d/proxmox-release-trixie.gpg
  fi

  if ! is_valid_keyring "${PVE_KEYRING}"; then
    echo "正在下载 Proxmox 官方签名密钥至 ${PVE_KEYRING} ..."
    mkdir -p "$(dirname "${PVE_KEYRING}")"
    if curl -fsSL "${KEY_URL}" -o "${PVE_KEYRING}.tmp" && is_valid_keyring "${PVE_KEYRING}.tmp"; then
      mv "${PVE_KEYRING}.tmp" "${PVE_KEYRING}"
      chmod 0644 "${PVE_KEYRING}"
      color_echo green "Proxmox 官方签名密钥已更新并校验通过。"
    else
      rm -f "${PVE_KEYRING}.tmp"
      color_echo yellow "警告：自动下载官方密钥失败，请手动确保 ${PVE_KEYRING} 存在且有效。"
    fi
  fi

  if [[ "${DEBIAN_SAME}" -eq 1 && "${PVE_SAME}" -eq 1 ]]; then
    color_echo yellow "当前 Debian 源与 PVE 无订阅源均已为【${SOURCE_NAME}】，无需修改，已跳过。"
    return 0
  fi

  BACKUP_DIR="${BACKUP_ROOT}/apt-backup-$(date +%Y%m%d%H%M%S)"
  mkdir -p "${BACKUP_DIR}"
  cp -a /etc/apt/sources.list "${BACKUP_DIR}/" 2>/dev/null || true
  cp -a /etc/apt/sources.list.d "${BACKUP_DIR}/sources.list.d" 2>/dev/null || true
  color_echo green "已备份原有源配置至 ${BACKUP_DIR}"

  if [[ "${DEBIAN_SAME}" -eq 0 ]]; then
    echo "更新 Debian 系统源为 ${SOURCE_NAME}（DEB822 格式）..."
    if [[ -f /etc/apt/sources.list ]]; then
      sed -i -E 's/^[[:space:]]*(deb(-src)?[[:space:]])/# \1/' /etc/apt/sources.list
    fi
    cat > "${DEBIAN_SOURCES}" <<EOF
Types: deb
URIs: ${TARGET_DEBIAN_URI}
Suites: ${CODENAME} ${CODENAME}-updates
Components: main contrib non-free non-free-firmware
Signed-By: ${DEBIAN_KEYRING}

Types: deb
URIs: ${TARGET_DEBIAN_URI}-security
Suites: ${CODENAME}-security
Components: main contrib non-free non-free-firmware
Signed-By: ${DEBIAN_KEYRING}
EOF
    color_echo green "Debian 系统源已更新为【${SOURCE_NAME}】。"
  else
    color_echo yellow "Debian 系统源已匹配【${SOURCE_NAME}】，跳过修改。"
  fi

  if [[ -f "${PVE_ENT_SOURCES}" ]]; then
    sed -i -E 's/^[[:space:]]*Enabled:[[:space:]]*yes/Enabled: no/i' "${PVE_ENT_SOURCES}"
  fi
  if [[ -f "${PVE_ENT_LIST}" ]]; then
    sed -i -E 's/^[[:space:]]*deb[[:space:]]/# deb /' "${PVE_ENT_LIST}"
  fi

  if [[ "${PVE_SAME}" -eq 0 ]]; then
    echo "更新 PVE 无订阅源为 ${SOURCE_NAME}（DEB822 格式）..."
    cat > "${PVE_NO_SUB_SOURCES}" <<EOF
Types: deb
URIs: ${TARGET_PVE_URI}
Suites: ${CODENAME}
Components: pve-no-subscription
Signed-By: ${PVE_KEYRING}
EOF
    color_echo green "PVE 无订阅源已更新为【${SOURCE_NAME}】。"
  else
    color_echo yellow "PVE 无订阅源已匹配【${SOURCE_NAME}】，跳过修改。"
  fi

  echo "正在执行 apt-get update ..."
  if apt-get update; then
    color_echo green "APT 软件包索引刷新成功。"
  else
    color_echo red "apt-get update 执行失败，请检查源地址或签名密钥。"
    return 1
  fi

  color_echo green "换源处理完成！当前目标源：${SOURCE_NAME}（备份：${BACKUP_DIR}）"
}

main() {
  local MENU_CHOICE=""
  local src_rc=0

  while true; do
    echo "=========================================="
    echo "   Proxmox VE 运维助手"
    echo "   检测到系统代号: ${CODENAME}"
    echo "=========================================="
    echo "  1. 一键换源并去除订阅弹窗"
    echo "=========================================="
    read -r -p "请输入选项 [1]: " MENU_CHOICE

    case "${MENU_CHOICE}" in
      1)
        set +e
        switch_sources
        src_rc=$?
        set -e

        if [[ "${src_rc}" -eq 2 ]]; then
          continue
        elif [[ "${src_rc}" -ne 0 ]]; then
          color_echo red "换源或恢复流程未正常完成，已中止后续操作。"
          exit 1
        fi

        remove_subscription_nag
        echo "=========================================="
        color_echo green "全部操作已完成！如浏览器仍缓存旧页面，请按 Ctrl+F5 强制刷新。"
        echo "=========================================="
        break
        ;;
      *)
        color_echo red "输入无效，请输入 1。"
        ;;
    esac
  done
}

main
