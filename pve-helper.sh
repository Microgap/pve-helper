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
APLINFO_FILE="/usr/share/perl5/PVE/APLInfo.pm"

escape_regex() {
  printf '%s' "$1" | sed -e 's/[][\/.^$*+?()|]/\\&/g'
}

# 专用于 sed 替换段（使用 | 作为定界符），只转义 \、& 和 |
escape_sed_replacement() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# 提取不含协议头的 host+path（如 mirrors.tuna.tsinghua.edu.cn/proxmox）
strip_scheme() {
  printf '%s' "$1" | sed -E 's|^https?://||'
}

apply_ct_mirror() {
  local file_path="$1"
  local target_ct_uri="$2"
  local target_host repl_target repl_host

  [[ -f "${file_path}" ]] || return 1

  target_ct_uri="${target_ct_uri%/}"
  target_host="${target_ct_uri#https://}"
  target_host="${target_host#http://}"
  target_host="${target_host%%/*}"

  [[ -n "${target_host}" && -n "${target_ct_uri}" ]] || return 1

  repl_target="$(escape_sed_replacement "${target_ct_uri}")"
  repl_host="$(escape_sed_replacement "${target_host}")"

  sed -i -E \
    -e 's/(mirrors\.(tuna\.tsinghua|ustc)\.edu\.cn)\\\./\1./g' \
    -e "s|(host[[:space:]]*=>[[:space:]]*\")download\.proxmox\.com(\")|\1${repl_host}\2|g" \
    -e "s|(host[[:space:]]*=>[[:space:]]*\")mirrors\.tuna\.tsinghua\.edu\.cn(/proxmox)?(\")|\1${repl_host}\3|g" \
    -e "s|(host[[:space:]]*=>[[:space:]]*\")mirrors\.ustc\.edu\.cn(/proxmox)?(\")|\1${repl_host}\3|g" \
    -e "s|https?://download\.proxmox\.com|${repl_target}|g" \
    -e "s|https?://mirrors\.tuna\.tsinghua\.edu\.cn/proxmox|${repl_target}|g" \
    -e "s|https?://mirrors\.ustc\.edu\.cn/proxmox|${repl_target}|g" \
    "${file_path}"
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

# 从 /etc/apt/backup 恢复 APT 源配置与 CT Template 源配置（返回 0 表示恢复完成，返回 2 表示用户取消/返回）
restore_from_backup() {
  local backups=()
  local idx=1
  local sel=""
  local chosen_dir=""
  local restored_ct=0

  shopt -s nullglob
  for d in "${BACKUP_ROOT}"/apt-backup-*; do
    if [[ -d "${d}" ]]; then
      backups+=("${d}")
    fi
  done
  if [[ -f "${BACKUP_ROOT}/sources.list" ]] || [[ -d "${BACKUP_ROOT}/sources.list.d" ]] || [[ -f "${BACKUP_ROOT}/APLInfo.pm" ]]; then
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
  read -r -p "请输入选项: " sel

  if [[ "${sel}" == "0" ]]; then
    color_echo yellow "已取消恢复，返回换源菜单。"
    return 2
  fi

  if ! [[ "${sel}" =~ ^[0-9]+$ ]] || [[ "${sel}" -lt 1 ]] || [[ "${sel}" -gt "${#backups[@]}" ]]; then
    color_echo red "选项 [${sel}] 不存在，请选择 0 到 ${#backups[@]} 之间的数字。"
    return 1
  fi

  chosen_dir="${backups[$((sel - 1))]}"
  echo "正在从备份恢复：${chosen_dir} ..."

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

  if [[ -f "${chosen_dir}/APLInfo.pm" ]]; then
    mkdir -p "$(dirname "${APLINFO_FILE}")"
    cp -a "${chosen_dir}/APLInfo.pm" "${APLINFO_FILE}"
    restored_ct=1
    color_echo green "已恢复 CT Template 源配置（${APLINFO_FILE}）。"
  fi

  color_echo green "已恢复源配置自：${chosen_dir}"
  if [[ "${restored_ct}" -eq 1 ]]; then
    command -v pveam >/dev/null 2>&1 && pveam update >/dev/null 2>&1 || true
    if systemctl is-active --quiet pveproxy.service 2>/dev/null; then
      systemctl restart pveproxy.service >/dev/null 2>&1 || true
    fi
  fi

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
  local expected_hook=""
  local tmp_js=""
  local restarted=0

  echo "------------------------------------------"
  echo "正在配置去除 PVE Web 面板未订阅弹窗..."

  if [[ -f "${js_file}" ]]; then
    tmp_js="$(mktemp)"
    sed -E "s/(if[[:space:]]*\()[[:space:]]*res\.data\.status\.toLowerCase\(\)[[:space:]]*!==[[:space:]]*'active'[[:space:]]*(\))/\1false\2/g" "${js_file}" > "${tmp_js}"

    if ! cmp -s "${js_file}" "${tmp_js}"; then
      cp -a "${js_file}" "${js_file}.bak.$(date +%Y%m%d%H%M%S)"
      cp -a "${tmp_js}" "${js_file}"
      restarted=1
      color_echo green "已更新 ${js_file} 中的订阅状态检查逻辑。"
    else
      color_echo yellow "${js_file} 中的订阅弹窗检查已处于禁用状态，无需重复修改。"
    fi
    rm -f "${tmp_js}"
  else
    color_echo yellow "警告：未找到 ${js_file}，跳过前端脚本修补。"
  fi

expected_hook=$(cat <<'EOF'
DPkg::Post-Invoke { "sed -i 's/res\.data\.status\.toLowerCase() !== .active./false/g' /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"; };
EOF
)

  if [[ ! -f "${apt_hook}" ]] || [[ "$(<"${apt_hook}")" != "${expected_hook}" ]]; then
    printf '%s\n' "${expected_hook}" > "${apt_hook}"
    color_echo green "已写入 APT 自动防恢复钩子：${apt_hook}"
  else
    color_echo yellow "APT 自动防恢复钩子已是最新内容，无需重复写入。"
  fi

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

# 确保存储 local 包含 images（磁盘镜像）内容类型，方便创建虚拟机与 EFI 磁盘
ensure_local_images_content() {
  local storage_cfg="/etc/pve/storage.cfg"

  if [[ ! -f "${storage_cfg}" ]]; then
    color_echo yellow "未找到 ${storage_cfg}，跳过 local 存储内容类型检查。"
    return 0
  fi

  if ! grep -qE "^[[:alnum:]_-]+:[[:space:]]*local[[:space:]]*$" "${storage_cfg}"; then
    color_echo yellow "未在 ${storage_cfg} 中找到 local 存储段，跳过内容类型自动配置。"
    return 0
  fi

  if command -v pvesm >/dev/null 2>&1; then
    local current_content=""
    current_content="$(awk '
      $1 ~ /:$/ {
        sec = $1
        sub(/:$/, "", sec)
        in_local = (sec != "dir" && $2 == "local")
        next
      }
      in_local && $1 == "content" {
        print $2
        exit
      }
    ' "${storage_cfg}")"

    if [[ ",${current_content}," == *",images,"* ]]; then
      color_echo green "local 存储已包含磁盘镜像（images）支持。"
      return 0
    fi

    local new_content=""
    if [[ -n "${current_content}" ]]; then
      new_content="${current_content},images"
    else
      new_content="images,iso,vztmpl,backup,import"
    fi

    if pvesm set local --content "${new_content}" >/dev/null 2>&1; then
      color_echo green "已为 local 存储启用磁盘镜像支持（content: ${new_content}）。"
      return 0
    fi
  fi

  awk '
    BEGIN { in_local = 0; content_updated = 0 }
    /^[[:alnum:]_-]+:[[:space:]]*local[[:space:]]*$/ {
      if (in_local && !content_updated) {
        print "\tcontent images,iso,vztmpl,backup,import"
      }
      in_local = 1
      content_updated = 0
      print
      next
    }
    /^[[:alnum:]_-]+:[[:space:]]*/ {
      if (in_local && !content_updated) {
        print "\tcontent images,iso,vztmpl,backup,import"
      }
      in_local = 0
      content_updated = 0
      print
      next
    }
    in_local && /^[[:space:]]*content[[:space:]]+/ {
      content_updated = 1
      if ($0 !~ /(^|[[:space:],])images([[:space:],]|$)/) {
        sub(/[[:space:]]*$/, ",images")
      }
      print
      next
    }
    { print }
    END {
      if (in_local && !content_updated) {
        print "\tcontent images,iso,vztmpl,backup,import"
      }
    }
  ' "${storage_cfg}" > "${storage_cfg}.tmp" && mv "${storage_cfg}.tmp" "${storage_cfg}"

  color_echo green "已更新 ${storage_cfg} 中的 local 存储，启用磁盘镜像（images）支持。"
}

# 合并 local 与 local-lvm 分区（删除 pve/data 精简池并将空间扩容至 pve/root）
merge_local_lvm() {
  local vg_name="pve"
  local thin_pool="data"
  local root_lv="/dev/pve/root"
  local storage_cfg="/etc/pve/storage.cfg"
  local confirm=""
  local confirm_upper=""
  local existing_lvs=""

  echo "------------------------------------------"
  echo "正在检查当前 LVM 与存储状态..."

  if ! command -v lvs >/dev/null 2>&1 || ! command -v lvremove >/dev/null 2>&1 || ! command -v lvextend >/dev/null 2>&1; then
    color_echo red "缺少必要的 LVM 管理工具（lvs / lvremove / lvextend），无法执行合并。"
    return 1
  fi

  if [[ ! -e "${root_lv}" ]]; then
    color_echo red "未找到根逻辑卷 ${root_lv}，请确认当前为标准 PVE LVM 分区结构。"
    return 1
  fi

  if ! lvs "${vg_name}/${thin_pool}" >/dev/null 2>&1; then
    color_echo yellow "未检测到 ${vg_name}/${thin_pool} 精简池，可能已经合并或分区结构不同，已跳过。"
    ensure_local_images_content
    return 0
  fi

  existing_lvs="$(lvs --noheadings -o lv_name,pool_lv "${vg_name}" 2>/dev/null | awk -v pool="${thin_pool}" '$2 == pool {print $1}')"
  if [[ -n "${existing_lvs}" ]]; then
    color_echo red "检测到 ${vg_name}/${thin_pool} 中仍存在虚拟机/容器逻辑卷："
    printf '%s\n' "${existing_lvs}"
    color_echo red "为防止数据丢失，请先迁移或删除上述磁盘后再执行合并。"
    return 1
  fi

  color_echo yellow "警告：此操作将删除 ${vg_name}/${thin_pool}（对应 local-lvm）中的所有数据，并将空间合并至 local（${root_lv}）！"
  read -r -p "确认继续合并请输入 YES（不区分大小写，输入其他内容取消）: " confirm
  confirm_upper="$(printf '%s' "${confirm}" | tr '[:lower:]' '[:upper:]')"
  if [[ "${confirm_upper}" != "YES" ]]; then
    color_echo yellow "已取消合并 local 与 local-lvm 分区。"
    return 0
  fi

  if [[ -f "${storage_cfg}" ]] && grep -qE "^zfspool:[[:space:]]*local-lvm|^lvmthin:[[:space:]]*local-lvm" "${storage_cfg}"; then
    cp -a "${storage_cfg}" "/tmp/storage.cfg.bak.$(date +%Y%m%d%H%M%S)"
    if command -v pvesm >/dev/null 2>&1 && pvesm status --storage local-lvm >/dev/null 2>&1; then
      if pvesm remove local-lvm; then
        color_echo green "已通过 pvesm 移除存储配置 local-lvm。"
      else
        color_echo yellow "pvesm remove local-lvm 失败，尝试从 ${storage_cfg} 移除 local-lvm 配置块..."
        awk '
          BEGIN { skip=0 }
          /^[[:alnum:]_-]+:[[:space:]]*local-lvm[[:space:]]*$/ { skip=1; next }
          /^[[:alnum:]_-]+:[[:space:]]*/ { skip=0 }
          !skip { print }
        ' "${storage_cfg}" > "${storage_cfg}.tmp" && mv "${storage_cfg}.tmp" "${storage_cfg}"
        color_echo green "已清理 ${storage_cfg} 中的 local-lvm 配置。"
      fi
    fi
  fi

  echo "正在删除精简池 ${vg_name}/${thin_pool} ..."
  if lvremove -y "${vg_name}/${thin_pool}"; then
    color_echo green "已删除逻辑卷 ${vg_name}/${thin_pool}。"
  else
    color_echo red "删除 ${vg_name}/${thin_pool} 失败，请检查是否有快照或占用。"
    return 1
  fi

  echo "正在将全部可用空间扩容至 ${root_lv} ..."
  if lvextend -l +100%FREE "${root_lv}"; then
    color_echo green "已扩容逻辑卷 ${root_lv}。"
  else
    color_echo red "扩容逻辑卷 ${root_lv} 失败。"
    return 1
  fi

  echo "正在调整 ${root_lv} 文件系统大小 ..."
  if resize2fs "${root_lv}"; then
    color_echo green "文件系统扩容完成，local 与 local-lvm 已合并！"
  else
    color_echo red "resize2fs 执行失败，请手动检查文件系统类型与状态。"
    return 1
  fi

  ensure_local_images_content
  df -h /
}

# 换源、CT 模板源与密钥校验核心逻辑（返回 2 表示用户选择 0 返回上一级）
switch_sources() {
  local CHOICE SOURCE_NAME TARGET_DEBIAN_URI TARGET_PVE_URI TARGET_CT_URI
  local DEBIAN_SOURCES="/etc/apt/sources.list.d/debian.sources"
  local PVE_NO_SUB_SOURCES="/etc/apt/sources.list.d/pve-no-subscription.sources"
  local PVE_ENT_SOURCES="/etc/apt/sources.list.d/pve-enterprise.sources"
  local PVE_ENT_LIST="/etc/apt/sources.list.d/pve-enterprise.list"
  local BACKUP_DIR

  while true; do
    echo "------------------------------------------"
    echo "请选择要切换的源或操作："
    echo "  [1] 清华大学源 (TUNA)"
    echo "  [2] 中科大源 (USTC)"
    echo "  [3] 从已有备份恢复源配置"
    echo "  [0] 返回上一级菜单"
    echo "------------------------------------------"
    read -r -p "请输入选项: " CHOICE

    case "${CHOICE}" in
      1)
        SOURCE_NAME="清华大学源 (TUNA)"
        TARGET_DEBIAN_URI="https://mirrors.tuna.tsinghua.edu.cn/debian"
        TARGET_PVE_URI="https://mirrors.tuna.tsinghua.edu.cn/proxmox/debian/pve"
        TARGET_CT_URI="https://mirrors.tuna.tsinghua.edu.cn/proxmox"
        break
        ;;
      2)
        SOURCE_NAME="中科大源 (USTC)"
        TARGET_DEBIAN_URI="https://mirrors.ustc.edu.cn/debian"
        TARGET_PVE_URI="https://mirrors.ustc.edu.cn/proxmox/debian/pve"
        TARGET_CT_URI="https://mirrors.ustc.edu.cn/proxmox"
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
        color_echo red "选项 [${CHOICE}] 不存在，请输入有效选项（1、2、3 或 0）。"
        ;;
    esac
  done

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

  BACKUP_DIR="${BACKUP_ROOT}/apt-backup-$(date +%Y%m%d%H%M%S)"
  mkdir -p "${BACKUP_DIR}"
  cp -a /etc/apt/sources.list "${BACKUP_DIR}/" 2>/dev/null || true
  cp -a /etc/apt/sources.list.d "${BACKUP_DIR}/sources.list.d" 2>/dev/null || true
  if [[ -f "${APLINFO_FILE}" ]]; then
    cp -a "${APLINFO_FILE}" "${BACKUP_DIR}/APLInfo.pm"
  fi
  color_echo green "已备份原有源配置至 ${BACKUP_DIR}"

  echo "幂等更新 Debian 系统源为 ${SOURCE_NAME}（DEB822 格式）..."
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

  if [[ -f "${PVE_ENT_SOURCES}" ]]; then
    sed -i -E 's/^[[:space:]]*Enabled:[[:space:]]*yes/Enabled: no/i' "${PVE_ENT_SOURCES}"
  fi
  if [[ -f "${PVE_ENT_LIST}" ]]; then
    sed -i -E 's/^[[:space:]]*deb[[:space:]]/# deb /' "${PVE_ENT_LIST}"
  fi

  echo "幂等更新 PVE 无订阅源为 ${SOURCE_NAME}（DEB822 格式）..."
  cat > "${PVE_NO_SUB_SOURCES}" <<EOF
Types: deb
URIs: ${TARGET_PVE_URI}
Suites: ${CODENAME}
Components: pve-no-subscription
Signed-By: ${PVE_KEYRING}
EOF
  color_echo green "PVE 无订阅源已更新为【${SOURCE_NAME}】。"

if [[ -f "${APLINFO_FILE}" ]]; then
    echo "幂等更新 CT Template 源为 ${SOURCE_NAME}..."
    if apply_ct_mirror "${APLINFO_FILE}" "${TARGET_CT_URI}"; then
      rm -rf /var/lib/pve-manager/apl-info/* 2>/dev/null || true
      if command -v pveam >/dev/null 2>&1; then
        if pveam update >/dev/null 2>&1; then
          color_echo green "CT Template 源已更新为【${SOURCE_NAME}】并刷新模板索引。"
        else
          color_echo yellow "CT Template 源已更新为【${SOURCE_NAME}】，但 pveam update 失败，请查看 /var/log/pveam.log。"
        fi
      else
        color_echo green "CT Template 源已更新为【${SOURCE_NAME}】。"
      fi
    else
      color_echo yellow "警告：未能更新 ${APLINFO_FILE} 中的 CT Template 源。"
    fi
  else
    color_echo yellow "未找到 ${APLINFO_FILE}，跳过 CT Template 源修改。"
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
    echo "  2. 合并 local 与 local-lvm 分区"
    echo "  0. 退出脚本"
    echo "=========================================="
    read -r -p "请输入选项: " MENU_CHOICE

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

        echo "正在执行 apt-get update ..."
        if apt-get update; then
          color_echo green "APT 软件包索引刷新成功。"
        else
          color_echo red "apt-get update 执行失败，请检查源地址、签名密钥或 APT 配置。"
          exit 1
        fi

        echo "=========================================="
        color_echo green "全部操作已完成！如浏览器仍缓存旧页面，请按 Ctrl+F5 强制刷新。"
        echo "=========================================="
        ;;
      2)
        merge_local_lvm
        ;;
      0)
        color_echo yellow "已退出脚本。"
        exit 0
        ;;
      *)
        color_echo red "选项 [${MENU_CHOICE}] 不存在，请输入有效选项（1、2 或 0）。"
        ;;
    esac
  done
}

main