#!/usr/bin/env bash
# Adapted from https://github.com/BUGDey/qq-farm-bot-ll (qq-farm.sh).
# 保留原管理菜单、LinuxQQ/NapCat Shell 安装器与镜像下载回退。
# 当前项目使用独立会话宿主及内置 QQ 扫码服务。
set -Eeuo pipefail
shopt -s inherit_errexit

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ -d "$ROOT_DIR/core" && -f "$ROOT_DIR/package.json" ]]; then
  PROJECT_DIR="$ROOT_DIR"
else
  PROJECT_DIR="$ROOT_DIR/qq-farm-bot"
fi
MANAGER_DIR="$PROJECT_DIR/runtime/qq-farm-manager"
NAPCAT_DIR="$MANAGER_DIR/napcat"
STATE_FILE="$MANAGER_DIR/manager-config.env"
SOURCE_ENV="$MANAGER_DIR/source.env"
SCRIPT_VERSION="2026-12-29.1"
TMPDIR="${TMPDIR:-/tmp}"
FARM_DATA="${FARM_DATA_DIR:-$PROJECT_DIR/core/data}"
FARM_STORE="$FARM_DATA/store.json"
FARM_ADMIN="$FARM_DATA/admin.json"
COMPOSE_FILE="$PROJECT_DIR/docker-compose.yml"
MANAGER_HELPER="$PROJECT_DIR/tools/qq-farm-manager.cjs"

# ---- NapCat 版本与归档源（版本默认跟随 BUGDey/qq-farm-bot-ll 的 v4.18.19）
NAPCAT_VERSION="${NAPCAT_VERSION:-v4.18.19}"
NAPCAT_ARCHIVE_REPO="${NAPCAT_ARCHIVE_REPO:-XingYunStar/NapCatQQ}"
NAPCAT_INSTALLER_URL="${NAPCAT_INSTALLER_URL:-https://raw.githubusercontent.com/naxida2333/NapCat-Installer/main/script/install.sh}"
NAPCAT_INSTALLER_URL_BACKUP="${NAPCAT_INSTALLER_URL_BACKUP:-https://raw.githubusercontent.com/jizizr/NapCat-Installer/main/script/install.sh}"
# raw.githubusercontent.com 连加速站一起挂了时的最后一条：jsDelivr 的 gh 通道（不经 GitHub 源站）
NAPCAT_INSTALLER_URL_FALLBACK="${NAPCAT_INSTALLER_URL_FALLBACK:-https://cdn.jsdelivr.net/gh/naxida2333/NapCat-Installer@main/script/install.sh}"
NAPCAT_IMAGE_BASE="${NAPCAT_IMAGE_BASE:-mlikiowa/napcat-docker}"
NAPCAT_IMAGE_TAG="${NAPCAT_IMAGE_TAG:-v4.18.19}"
NAPCAT_IMAGE="${NAPCAT_IMAGE:-$NAPCAT_IMAGE_BASE:$NAPCAT_IMAGE_TAG}"
NAPCAT_CONTAINER="${NAPCAT_CONTAINER:-qq-farm-napcat}"
QQ_APP_DIR="${QQ_APP_DIR:-/opt/QQ/resources/app}"
NAPCAT_LOG="$NAPCAT_DIR/napcat.log"
NAPCAT_PID="$NAPCAT_DIR/napcat.pid"
NAPCAT_INSTALL_LOG="$NAPCAT_DIR/napcat-install.log"

info(){ printf '\033[36m[INFO]\033[0m %s\n' "$*" >&2; }
ok(){ printf '\033[32m[OK]\033[0m %s\n' "$*" >&2; }
warn(){ printf '\033[33m[WARN]\033[0m %s\n' "$*" >&2; }
die(){ printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null 2>&1 || die "缺少命令：$1"; }
need_project(){ [[ -f "$PROJECT_DIR/tools/service-control.mjs" && -f "$PROJECT_DIR/package.json" ]] || die "找不到项目目录：$PROJECT_DIR"; }

farm_port(){
  local port="${ADMIN_PORT:-}" fallback='' line
  if [[ -f "$PROJECT_DIR/.env" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        ADMIN_PORT=*) [[ -n "$port" ]] || port="${line#ADMIN_PORT=}" ;;
        PORT=*) [[ -n "$fallback" ]] || fallback="${line#PORT=}" ;;
      esac
    done < "$PROJECT_DIR/.env"
  fi
  port="${port//[^0-9]/}"
  [[ -n "$port" ]] || port="${fallback//[^0-9]/}"
  [[ -n "$port" ]] || port=3007
  printf '%s' "$port"
}

local_ip(){
  local ip=''
  if [[ -n "${PANEL_IP:-}" ]]; then
    printf '%s' "$PANEL_IP"
    return 0
  fi
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')" || true
  fi
  if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')" || true
  fi
  printf '%s' "${ip:-127.0.0.1}"
}

public_ip(){
  local ip=''
  [[ -n "${PANEL_PUBLIC_IP:-}" ]] && { printf '%s' "$PANEL_PUBLIC_IP"; return 0; }
  if command -v curl >/dev/null 2>&1; then
    ip="$(curl -fsS --max-time 2 https://api.ipify.org 2>/dev/null || true)"
  fi
  [[ "$ip" =~ ^[0-9.]+$ ]] || ip=''
  printf '%s' "$ip"
}

report_panel_access(){
  local show="${1:-0}" user="${2:-admin}" pass="${3:-}" port lan pub
  port="$(farm_port)"
  lan="$(local_ip)"
  pub="$(public_ip)"
  printf '\n'
  if [[ -n "$pub" && "$pub" != "$lan" ]]; then
    printf '\033[32m[面板]\033[0m 访问地址：http://%s:%s\n' "$pub" "$port"
  fi
  if [[ "$lan" != 127.0.0.1 && "$lan" != 0.0.0.0 ]]; then
    printf '\033[32m[面板]\033[0m 本机 IP 访问：http://%s:%s\n' "$lan" "$port"
  fi
  printf '\033[32m[面板]\033[0m 本地访问：http://127.0.0.1:%s\n' "$port"
  if [[ "$show" == 1 ]]; then
    printf '\033[32m[登录]\033[0m 管理员账号：%s\n' "$user"
    printf '\033[32m[登录]\033[0m 管理员密码：%s\n' "$pass"
  fi
  printf '\n'
}

# 首次构建启动时才打印账号密码；之后只打印访问地址。
# 用 marker 记录「已经打印过」，marker 在 napcat 目录下（已被 .gitignore 忽略）。
creds_marker(){ printf '%s' "$NAPCAT_DIR/.panel-credentials-shown"; }
creds_shown(){ [[ -f "$(creds_marker)" ]]; }
mark_creds_shown(){ mkdir -p "$NAPCAT_DIR" 2>/dev/null || true; : > "$(creds_marker)" 2>/dev/null || true; }

# 生成随机字母数字串。
# 注意：不要写成 `tr ... </dev/urandom | head -c N`——head 读够就退出会让 tr 收到
# SIGPIPE 而失败，配合 pipefail + set -e 会让脚本毫无提示地静默退出。
rand_alnum(){
  local n="${1:-32}" raw=''
  raw="$(head -c 512 /dev/urandom 2>/dev/null | base64 | tr -d '\n+/=')" || raw=''
  if [[ -z "$raw" ]]; then
    raw="$(date +%s%N)$$${RANDOM}${RANDOM}${RANDOM}"
  fi
  printf '%s' "${raw:0:n}"
}

if [[ ${EUID:-0} -eq 0 ]]; then IS_ROOT=1; else IS_ROOT=0; fi
as_root(){
  if [[ "$IS_ROOT" -eq 1 ]]; then "$@"; else sudo "$@"; fi
}
require_root_ability(){
  if [[ "$IS_ROOT" -eq 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die '当前不是 root 且没有 sudo，无法安装系统依赖'
  fi
}

# Docker 模式无需宿主 Node；原生安装需要 Node.js 与系统包管理器。
preflight_install(){
  local mode="${1:-shell}" c
  need_project
  [[ "$(uname -s)" == Linux ]] || die '自动安装仅支持 Linux'
  qq_arch >/dev/null || die '仅支持 Linux x86_64 / aarch64'
  if [[ "$mode" == shell ]]; then
    for c in curl tar node npm unzip; do need "$c"; done
    node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a>20||(a===20&&b>=19)?0:1)' || die '需要 Node.js 20.19 或更高版本'
    require_root_ability
    command -v apt-get >/dev/null || command -v dnf >/dev/null || command -v yum >/dev/null || die '需要 apt-get / dnf / yum 安装 LinuxQQ 运行依赖'
  else
    need docker
    docker info >/dev/null || die 'Docker 未运行或当前用户无权访问'
    docker compose version >/dev/null || die '需要 Docker Compose 2'
  fi
}

load_state(){
  if [[ -f "$STATE_FILE" ]]; then source "$STATE_FILE"; fi
  : "${ONEBOT_TOKEN:=}" "${NAPCAT_ROOT:=}" "${NAPCAT_MODE:=}"
}

save_state(){
  (
    umask 077
    mkdir -p "$MANAGER_DIR"
    printf 'ONEBOT_TOKEN=%q\nNAPCAT_ROOT=%q\nNAPCAT_MODE=%q\n' "${ONEBOT_TOKEN:-}" "${NAPCAT_ROOT:-}" "${NAPCAT_MODE:-}" > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
  )
}

read_settings(){
  load_state
  [[ -n "$ONEBOT_TOKEN" ]] || ONEBOT_TOKEN="qq-farm-$(rand_alnum 32)"
  save_state
}

# ---------------------------------------------------------------- 下载（GitHub 加速前缀链）

# GitHub 代理前缀，顺序即尝试顺序
GH_PROXY_PREFIXES=(
  "https://ghfast.top/"
  "https://git.yylx.win/"
  "https://gh-proxy.com/"
  "https://ghfile.geekertao.top/"
  "https://gh-proxy.net/"
  "https://j.1win.ggff.net/"
  "https://ghm.078465.xyz/"
  "https://gitproxy.127731.xyz/"
  "https://jiashu.1win.eu.org/"
  "https://github.tbedu.top/"
)

# 把原始 GitHub 地址展开成候选列表：GH_PROXY_INDEX 指定的优先，其余代理，最后直连
gh_url_variants(){
  local url="$1"
  local -a out=()
  local i
  if [[ -n "${GH_PROXY_INDEX:-}" && "${GH_PROXY_INDEX:-}" =~ ^[0-9]+$ ]]; then
    if ((GH_PROXY_INDEX >= 1 && GH_PROXY_INDEX <= ${#GH_PROXY_PREFIXES[@]})); then
      out+=("${GH_PROXY_PREFIXES[$((GH_PROXY_INDEX - 1))]}${url}")
    fi
  fi
  for i in "${!GH_PROXY_PREFIXES[@]}"; do
    [[ -n "${GH_PROXY_INDEX:-}" ]] && ((i + 1 == GH_PROXY_INDEX)) && continue
    out+=("${GH_PROXY_PREFIXES[$i]}${url}")
  done
  out+=("$url")
  printf '%s\n' "${out[@]}"
}

# 下载时显示 curl 进度条，但隐藏候选地址；成功时不额外输出（调用方自己打 ok）。
# 某个源彻底失败才 warn 一行，并把 curl 的最后一句原因带上（只带一句，不刷屏）。
fetch_to(){
  local dest="$1"; shift
  local url attempt
  for url in "$@"; do
    [[ -n "$url" ]] || continue
    # 不用 -s，让 curl 把下载进度输出到终端；失败原因单独汇总为一行。
    for attempt in 1 2 3; do
      if curl -fL --progress-bar --retry 2 --retry-delay 2 --connect-timeout 20 --max-time 3600 \
          -A 'Mozilla/5.0' -o "$dest.part" "$url"; then
        printf '\r\033[K' >&2
        mv "$dest.part" "$dest"
        return 0
      fi
      printf '\r\033[K' >&2
      [[ "$attempt" -lt 3 ]] && sleep 2
    done
    rm -f "$dest.part"
    warn "源不可用，换下一个：$url"
  done
  rm -f "$dest.part"
  return 1
}

# 从 GitHub 下载（自动套用加速前缀）。可一次传多个原始地址，按序展开后逐个尝试
fetch_github(){
  local dest="$1"; shift
  local base
  local -a urls=() variants=()
  for base in "$@"; do
    [[ -n "$base" ]] || continue
    mapfile -t variants < <(gh_url_variants "$base")
    urls+=("${variants[@]}")
  done
  fetch_to "$dest" "${urls[@]}"
}

# GitHub API 不能走全部加速站点（多数只代理 github.com），这里单独给一份实测可用的前缀，
# 仍然先试 GH_PROXY_INDEX 指定的那个，最后直连 api.github.com。
GH_API_PROXY_PREFIXES=(
  "https://gh-proxy.com/"
  "https://gh-proxy.net/"
  "https://jiashu.1win.eu.org/"
  "https://git.yylx.win/"
)

api_url_variants(){
  local url="$1"
  local -a out=()
  local i
  if [[ -n "${GH_PROXY_INDEX:-}" && "${GH_PROXY_INDEX:-}" =~ ^[0-9]+$ ]]; then
    if ((GH_PROXY_INDEX >= 1 && GH_PROXY_INDEX <= ${#GH_API_PROXY_PREFIXES[@]})); then
      out+=("${GH_API_PROXY_PREFIXES[$((GH_PROXY_INDEX - 1))]}${url}")
    fi
  fi
  for i in "${!GH_API_PROXY_PREFIXES[@]}"; do
    [[ -n "${GH_PROXY_INDEX:-}" ]] && ((i + 1 == GH_PROXY_INDEX)) && continue
    out+=("${GH_API_PROXY_PREFIXES[$i]}${url}")
  done
  out+=("$url")
  printf '%s\n' "${out[@]}"
}

# ---------------------------------------------------------------- LinuxQQ 安装包

qq_arch(){
  case "$(uname -m)" in
    x86_64|amd64) printf '%s\n' 'amd64' ;;
    aarch64|arm64) printf '%s\n' 'arm64' ;;
    *) return 1 ;;
  esac
}

qq_pkg_ext(){
  if command -v dpkg >/dev/null 2>&1; then printf '%s\n' 'deb'
  elif command -v rpm >/dev/null 2>&1; then printf '%s\n' 'rpm'
  else printf '%s\n' 'deb'; fi
}

# 从 zydou/QQ-Linux 归档 release 里挑最新的对应架构安装包地址
qq_deb_url_from_api(){
  local arch="$1" ext="$2" json
  json="$TMPDIR/qq-linux-releases.$$.json"
  # api.github.com 不能走全部加速站点（多数只代理 github.com），用单独一张实测可用的表
  local -a urls=()
  mapfile -t urls < <(api_url_variants "https://api.github.com/repos/${QQ_PKG_REPO:-zydou/QQ-Linux}/releases?per_page=20")
  fetch_to "$json" "${urls[@]}" >/dev/null 2>&1 \
    || { rm -f "$json"; return 1; }
  local url
  url="$(node -e '
const fs = require("fs");
const [p, arch, ext] = process.argv.slice(1);
let rel;
try { rel = JSON.parse(fs.readFileSync(p, "utf8")); } catch (e) { process.exit(1); }
if (!Array.isArray(rel)) process.exit(1);
for (const r of rel) {
  const a = (r.assets || []).find((x) => x.name && x.name.endsWith("-" + arch + "." + ext));
  if (a && a.browser_download_url) { process.stdout.write(a.browser_download_url); break; }
}
' "$json" "$arch" "$ext" 2>/dev/null || true)"
  rm -f "$json"
  [[ -n "$url" ]] || return 1
  printf '%s\n' "$url"
}

# 准备好 QQ 安装包，放到 installer 的工作目录里（文件名必须是 QQ.deb / QQ.rpm），
# 这样 installer 会打印「检测到当前目录下存在QQ安装包」并直接用它，绕开已失效的 qqdl 地址。
# 包会缓存在 $NAPCAT_DIR 下：installer 跑完的 clean() 会删掉工作目录里的副本，
# 缓存留着，下次重装就不用再下 170MB。
napcat_prepare_qq_pkg(){
  local work="$1"
  local arch ext pkg cache
  arch="$(qq_arch)" || die "不支持的 CPU 架构：$(uname -m)"
  ext="$(qq_pkg_ext)"
  cache="$NAPCAT_DIR/QQ.$ext"
  pkg="$work/QQ.$ext"
  mkdir -p "$NAPCAT_DIR"
  if [[ ! -s "$cache" ]]; then
    local url=''
    url="$(qq_deb_url_from_api "$arch" "$ext" 2>/dev/null || true)"
    local -a urls=()
    if [[ -n "${QQ_PKG_URL:-}" ]]; then urls+=("$QQ_PKG_URL"); fi
    if [[ -n "$url" ]]; then
      mapfile -t -O "${#urls[@]}" urls < <(gh_url_variants "$url")
    fi
    # 兜底：归档里已知可用的版本（与本脚本默认 NapCat 版本配套）
    local fallback_tag='3.2.28-260429'
    mapfile -t -O "${#urls[@]}" urls < <(gh_url_variants \
      "https://github.com/zydou/QQ-Linux/releases/download/${fallback_tag}/QQ-${fallback_tag}-${arch}.${ext}")
    info '下载 LinuxQQ 安装包（GitHub 归档，免安装直接解包）…'
    fetch_to "$cache" "${urls[@]}" \
      || die 'LinuxQQ 安装包下载失败，可用 QQ_PKG_URL 指定地址'
    ok "QQ 安装包已缓存：$cache（$(du -h "$cache" | cut -f1)）"
  else
    ok "已有 QQ 安装包缓存：$cache（$(du -h "$cache" | cut -f1)）"
  fi
  cp -f "$cache" "$pkg" || die "无法把 QQ 安装包复制到：$pkg"
  printf '%s\n' "$pkg"
}

# 旧版本（本脚本 2026-11-16.3 及更早）装的是系统级 /opt/QQ + NapCat，
# 新版 NapCat-Installer 检测到它就会交互式询问是否彻底删除，脚本非交互会读到 EOF 直接退出。
# 这里提前把 NapCat 目录挪走（只挪 NapCat，不碰 QQ 本体），并把 QQ 的 main 恢复原样，
# 这样 installer 认为「没有旧版本」直接往下走，用户原来的 QQ 也不会被弄坏。
napcat_cleanup_old_install(){
  local app='/opt/QQ/resources/app'
  local old="$app/app_launcher/napcat"
  [[ -d "$old" ]] || return 0
  warn '检测到旧版系统级安装（/opt/QQ 下的 NapCat），先备份配置再把 NapCat 目录挪走'
  local backup="$NAPCAT_DIR/napcat-config-backup.$(date +%Y%m%d%H%M%S)"
  mkdir -p "$backup"
  as_root cp -a "$old/config/." "$backup/" 2>/dev/null || warn '旧配置备份失败（忽略）'
  ok "旧 NapCat 配置已备份：$backup"
  as_root mv "$old" "$NAPCAT_DIR/napcat-old-app_launcher" \
    || { warn '挪走旧 NapCat 目录失败，尝试直接删除'; as_root rm -rf "$old" || die '无法清理旧版 NapCat 目录'; }
  # QQ 的 package.json 之前被改成 main="./loadNapCat.js"，NapCat 挪走后会启动失败，改回原值
  if [[ -f "$app/package.json" ]]; then
    need node
    as_root node -e '
const fs=require("fs");const p=process.argv[1];
try{const o=JSON.parse(fs.readFileSync(p,"utf8"));
if(o.main==="./loadNapCat.js"){o.main="./application.asar/app_launcher/index.js";
fs.writeFileSync(p+".tmp",JSON.stringify(o,null,2)+"\n");fs.renameSync(p+".tmp",p);}}catch(e){}
' "$app/package.json" 2>/dev/null || true
  fi
  ok '旧版系统级 NapCat 已挪走（QQ 本体保留）'
}

# ---------------------------------------------------------------- NapCat Shell 安装

# 下载社区留档的 NapCat-Installer，并把里面已失效的官方地址就地改掉
napcat_get_installer(){
  local work="$1"
  local dest="$work/napcat.sh"
  rm -f "$dest"
  local base try_url
  local -a bases=("$NAPCAT_INSTALLER_URL" "$NAPCAT_INSTALLER_URL_BACKUP" \
                  "$NAPCAT_INSTALLER_URL_FALLBACK")
  local -a urls=() variants=()
  # 两个候选仓库 × 全部加速前缀 + 直连，逐个试；每个地址内部再重试 2 次
  for base in "${bases[@]}"; do
    [[ -n "$base" ]] || continue
    mapfile -t variants < <(gh_url_variants "$base")
    urls+=("${variants[@]}")
  done
  local attempt
  for try_url in "${urls[@]}"; do
    for attempt in 1 2; do
      # 不要写成 `head -n 1 | grep -q`：grep 命中即退出会让 head 收到 SIGPIPE，
      # 配合 pipefail 会把「下载成功」误判成失败。
      if curl -fL --progress-bar --connect-timeout 20 --max-time 120 -o "$dest" "$try_url" \
          && [[ -s "$dest" ]] && [[ "$(head -c 2 "$dest")" == '#!' ]]; then
        printf '\r\033[K' >&2
        ok 'NapCat 安装器已就绪'
        printf '%s\n' "$dest"
        return 0
      fi
      printf '\r\033[K' >&2
      [[ "$attempt" -lt 2 ]] && sleep 2
    done
    rm -f "$dest"
  done
  die 'NapCat 安装器下载失败（所有源都不可用）'
}

# installer 内部仍写死已失效的官方地址，执行前就地改成归档地址：
#   1) NapCat.Shell.zip      -> 归档仓库固定 tag
#   2) 网络探测 package.json -> 归档仓库里确实存在的 README.md
napcat_patch_installer(){
  local file="$1"
  local zip_url="github.com/${NAPCAT_ARCHIVE_REPO}/releases/download/${NAPCAT_VERSION}/NapCat.Shell.zip"
  local probe_url="raw.githubusercontent.com/${NAPCAT_ARCHIVE_REPO}/main/README.md"
  sed -i \
    -e "s#github.com/NapNeko/NapCatQQ/releases/latest/download/NapCat.Shell.zip#${zip_url}#g" \
    -e "s#raw.githubusercontent.com/NapNeko/NapCatQQ/main/package.json#${probe_url}#g" \
    "$file"
  if grep -q 'NapNeko/NapCatQQ/releases/latest/download/NapCat.Shell.zip' "$file"; then
    die 'NapCat 安装器地址修正失败（上游格式变化）'
  fi
  ok '已修正安装器内的失效上游地址'
}

# 预先把 NapCat.Shell.zip 放到 installer 工作目录，installer 检测到就不自己下了。
# 注意：本函数在 installer 装依赖之前执行，系统上可能还没有 unzip，
# 所以校验用「PK 魔数 + 体积」而不是 unzip -t（真正的解压由 installer 负责）。
zip_looks_ok(){
  local f="$1"
  [[ -s "$f" ]] || return 1
  local magic size
  magic="$(head -c 2 "$f" 2>/dev/null || true)"
  [[ "$magic" == 'PK' ]] || return 1
  size="$(wc -c <"$f" | tr -d ' ')"
  [[ "$size" -gt 1000000 ]] || return 1
  if command -v unzip >/dev/null 2>&1; then
    unzip -tq "$f" >/dev/null 2>&1 || return 1
  fi
  return 0
}

napcat_prepare_shell_zip(){
  local work="$1"
  local zip="$work/NapCat.Shell.zip"
  local cache="$NAPCAT_DIR/NapCat.Shell.zip"
  mkdir -p "$NAPCAT_DIR"
  # installer 跑完的 clean() 会删掉工作目录里的副本，所以缓存放在 napcat/ 下
  if ! zip_looks_ok "$cache"; then
    rm -f "$cache"
    local url="https://github.com/${NAPCAT_ARCHIVE_REPO}/releases/download/${NAPCAT_VERSION}/NapCat.Shell.zip"
    info "下载 NapCat Shell 包（${NAPCAT_VERSION}）…"
    if [[ -n "${NAPCAT_ZIP_URL:-}" ]]; then
      fetch_to "$cache" "$NAPCAT_ZIP_URL" || die "NapCat Shell 包下载失败（NAPCAT_ZIP_URL 指定的地址不可用）"
    else
      fetch_github "$cache" "$url" \
        || die "NapCat Shell 包下载失败（所有源都不可用，可设置 NAPCAT_ZIP_URL 指定镜像）"
    fi
    zip_looks_ok "$cache" || die 'NapCat.Shell.zip 校验失败（不是有效的 zip 包）'
    ok "NapCat Shell 包已缓存：$cache（$(du -h "$cache" | cut -f1)）"
  else
    ok "已有 NapCat Shell 包缓存：$cache"
  fi
  cp -f "$cache" "$zip" || die "无法把 NapCat Shell 包复制到：$zip"
  printf '%s\n' "$zip"
}

napcat_sudo_shim(){
  # installer 里到处写死 `sudo ...`，且 check_sudo() 一开头就要求机器上有 sudo。
  # 用 root 跑而系统恰好没装 sudo（精简镜像常见）时，塞一个直通的 sudo 垫片，避免装到一半失败。
  [[ "$(id -u)" == '0' ]] || return 0
  command -v sudo >/dev/null 2>&1 && return 0
  local shim="$NAPCAT_DIR/bin"
  mkdir -p "$shim"
  printf '#!/bin/sh\nexec "$@"\n' > "$shim/sudo"
  chmod +x "$shim/sudo"
  export PATH="$shim:$PATH"
  warn "系统没有 sudo，已用直通垫片代替：$shim/sudo"
}

install_napcat_shell(){
  need curl; need tar; need node
  read_settings
  # 已装过就直接复用，不重复下载/执行安装器；只确保状态记录正确
  if [[ "${NAPCAT_MODE:-}" == 'native' ]] && napcat_installed; then
    ok 'NapCat Shell 已安装，跳过安装步骤（如需强制重装先备份并清理 runtime/qq-farm-manager/napcat/ 目录）'
    return 0
  fi
  require_root_ability
  mkdir -p "$NAPCAT_DIR"
  cd_home
  info '========== NapCat Shell 安装 =========='
  # 重装前先结束残留的 NapCat QQ 进程，避免多实例竞争导致 OneBot 端口不监听
  local stale; stale="$(napcat_running_pids)"
  if [[ -n "$stale" ]]; then
    warn '检测到残留的 NapCat QQ 进程，先结束它们再安装'
    kill_napcat_pids "$stale"
  fi
  napcat_cleanup_old_install
  napcat_sudo_shim
  local installer zip
  installer="$(napcat_get_installer "$HOME")"
  napcat_patch_installer "$installer"
  zip="$(napcat_prepare_shell_zip "$HOME")"
  napcat_prepare_qq_pkg "$HOME" >/dev/null
  info '开始执行 NapCat 安装器（非交互：不装 Docker、不装 CLI、不自动启动）'
  info "安装日志：$NAPCAT_INSTALL_LOG"
  : > "$NAPCAT_INSTALL_LOG"
  # stdin 接 /dev/null：installer 里少数 read 提示会读到 EOF 走默认分支，不会卡住
  if ! bash "$installer" --docker n --cli n --proxy "${GH_PROXY_INDEX:-0}" --force \
      </dev/null 2>&1 | tee -a "$NAPCAT_INSTALL_LOG"; then
    die "NapCat 安装器执行失败，请查看日志：$NAPCAT_INSTALL_LOG"
  fi
  local root
  root="$(napcat_detect_root || true)"
  [[ -n "$root" ]] || die "安装器执行完了但没找到 NapCat 目录，请查看日志：$NAPCAT_INSTALL_LOG"
  NAPCAT_ROOT="$root"
  NAPCAT_MODE="native"
  save_state
  ok "NapCat Shell 已安装：$root"
}

# installer 是 rootless 的：装到 ~/Napcat 下
napcat_detect_root(){
  local c
  for c in \
    "$HOME/Napcat/opt/QQ/resources/app/app_launcher/napcat" \
    "/opt/QQ/resources/app/app_launcher/napcat"; do
    if [[ -f "$c/napcat.mjs" ]]; then printf '%s\n' "$c"; return 0; fi
  done
  return 1
}

napcat_detect_qq(){
  local c
  for c in "$HOME/Napcat/opt/QQ/qq" "/opt/QQ/qq"; do
    if [[ -x "$c" ]]; then printf '%s\n' "$c"; return 0; fi
  done
  return 1
}

# NapCat 是否已装好：用于幂等——已装就跳过安装，只做配置与启动。
# 只有状态里明确记录过对应模式时才跳过，避免首次运行时误把旧的系统级安装当成"已装"。
napcat_installed(){
  case "${NAPCAT_MODE:-}" in
    native)
      local root; root="$(napcat_detect_root 2>/dev/null || true)"
      [[ -n "$root" && -f "$root/napcat.mjs" ]] || return 1
      napcat_detect_qq >/dev/null 2>&1 || return 1
      return 0
      ;;
    docker)
      docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$NAPCAT_CONTAINER" || return 1
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# 列出 NapCat QQ 主进程（xvfb-run 包装进程 + qq 主进程），已去重。
# 关键：QQ 基于 Chromium，会 fork 一堆 --type=renderer/gpu/utility/zygote 子进程，
# 它们不是"第二个实例"，杀掉只会让主进程崩溃重启，必须排除。
napcat_running_pids(){
  local p cmd qq
  qq="$(napcat_detect_qq)" || return 0
  for p in $(pgrep -f 'Napcat/opt/QQ/qq|/opt/QQ/qq' 2>/dev/null || true); do
    [[ "$p" == "$$" ]] && continue
    cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null || true)"
    [[ -z "$cmd" ]] && continue
    [[ "$cmd" == *--type=* ]] && continue
    [[ "$cmd" == *"$qq"* ]] || continue
    case "$cmd" in
      *"Napcat/opt/QQ/qq"*|*"/opt/QQ/qq"*) printf '%s\n' "$p" ;;
    esac
  done | sort -u
}

# PID 文件里的进程是否真的是 NapCat：不能只看 kill -0（过期 PID 可能被别的进程复用）。
napcat_pid_alive(){
  local pid="$1" cmd qq
  [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  qq="$(napcat_detect_qq)" || return 1
  [[ "$cmd" == *"$qq"* ]] || return 1
  case "$cmd" in
    *"Napcat/opt/QQ/qq"*|*"/opt/QQ/qq"*|*xvfb-run*) return 0 ;;
  esac
  return 1
}

# 等待这些 PID 全部消失，最多 10 秒。
napcat_wait_gone(){
  local pids="$1" p i any
  for ((i=0; i<10; i++)); do
    any=0
    while IFS= read -r p; do
      [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null && { any=1; break; }
    done <<< "$pids"
    [[ "$any" -eq 0 ]] && return 0
    sleep 1
  done
  return 1
}

# 彻底结束所有 NapCat QQ 进程：先 TERM 主进程并确认退出；不退再 KILL；仍不退返回失败。
napcat_kill_all(){
  local pids; pids="$(napcat_running_pids)"
  if [[ -z "$pids" ]]; then
    rm -f "$NAPCAT_PID"
    return 0
  fi
  info "正在结束 NapCat 进程：$(printf '%s' "$pids" | tr '\n' ' ')"
  local p
  while IFS= read -r p; do
    [[ -n "$p" ]] && kill -TERM "$p" 2>/dev/null || true
  done <<< "$pids"
  if napcat_wait_gone "$pids"; then rm -f "$NAPCAT_PID"; return 0; fi
  warn 'TERM 后进程仍在，强制结束…'
  while IFS= read -r p; do
    [[ -n "$p" ]] && kill -9 "$p" 2>/dev/null || true
  done <<< "$pids"
  if napcat_wait_gone "$pids"; then rm -f "$NAPCAT_PID"; return 0; fi
  return 1
}

# 兼容旧调用点。
kill_napcat_pids(){ napcat_kill_all; }

cd_home(){ cd "$HOME" || die "无法进入 $HOME"; }

# ---------------------------------------------------------------- NapCat Docker 安装

# Docker 镜像加速前缀
DOCKER_MIRROR_PREFIXES=(
  ""
  "docker.1ms.run/"
  "docker.xuanyuan.me/"
  "docker.mybacc.com/"
  "dytt.online/"
  "lispy.org/"
  "docker.m.daocloud.io/"
  "swr.cn-north-4.myhuaweicloud.com/ddn-k8s/docker.io/"
)

# 依次尝试从加速站点拉取镜像，成功后统一打成本地 NAPCAT_IMAGE 标签
ensure_napcat_image(){
  if docker image inspect "$NAPCAT_IMAGE" >/dev/null 2>&1; then
    ok "已存在基础镜像：$NAPCAT_IMAGE"
    return 0
  fi
  [[ -n "${NAPCAT_IMAGE:-}" ]] || die 'NAPCAT_IMAGE 为空'
  local prefix ref
  local img_path="$NAPCAT_IMAGE"
  for prefix in "${DOCKER_MIRROR_PREFIXES[@]}"; do
    ref="${prefix}${img_path}"
    info '正在拉取 NapCat 镜像…'
    if command -v timeout >/dev/null 2>&1; then
      timeout 300 docker pull "$ref" || continue
    else
      docker pull "$ref" || continue
    fi
    if [[ "$ref" != "$NAPCAT_IMAGE" ]]; then
      docker tag "$ref" "$NAPCAT_IMAGE" >/dev/null 2>&1 || true
    fi
    if docker image inspect "$NAPCAT_IMAGE" >/dev/null 2>&1; then
      ok "基础镜像就绪：$NAPCAT_IMAGE"
      return 0
    fi
  done
  warn '所有镜像加速站点都拉取失败，改用官方归档的离线 tar 包'
  local arch name tarfile
  arch="$(qq_arch)" || die "不支持的 CPU 架构：$(uname -m)"
  name="napcat-docker-${NAPCAT_IMAGE_TAG}-${arch}.tar"
  tarfile="$NAPCAT_DIR/$name"
  if [[ ! -s "$tarfile" ]]; then
    info "下载离线镜像包（约 570MB）：$name"
    fetch_github "$tarfile" \
      "https://github.com/${NAPCAT_ARCHIVE_REPO}/releases/download/${NAPCAT_IMAGE_TAG}/${name}" \
      || die "离线镜像包下载失败（可用 NAPCAT_IMAGE_TAR_URL 指定）"
  else
    ok "已有离线镜像包：$tarfile"
  fi
  info '导入离线镜像（文件较大，请耐心等待）…'
  local load_out=''
  load_out="$(docker load -i "$tarfile" 2>&1)" || die "docker load 失败：$tarfile"
  printf '%s\n' "$load_out" >&2
  if ! docker image inspect "$NAPCAT_IMAGE" >/dev/null 2>&1; then
    local loaded_ref='' line
    while IFS= read -r line; do
      case "$line" in
        'Loaded image: '*) loaded_ref="${line#Loaded image: }"; break;;
      esac
    done <<< "$load_out"
    if [[ -z "$loaded_ref" ]]; then
      while IFS= read -r line; do
        case "$line" in
          'Loaded image ID: '*) loaded_ref="${line#Loaded image ID: }"; break;;
        esac
      done <<< "$load_out"
    fi
    [[ -n "$loaded_ref" ]] || die 'docker load 成功但无法识别镜像名，请手动 docker tag 后重试'
    docker tag "$loaded_ref" "$NAPCAT_IMAGE" || die "无法把 $loaded_ref 标记为 $NAPCAT_IMAGE"
  fi
  ok "基础镜像已导入：$NAPCAT_IMAGE"
}

if [[ -n "${NPM_REGISTRIES_OVERRIDE:-}" ]]; then
  # 逗号或空格分隔，例：NPM_REGISTRIES_OVERRIDE=https://registry.npmmirror.com
  IFS=', ' read -r -a NPM_REGISTRIES <<< "$NPM_REGISTRIES_OVERRIDE"
else
  NPM_REGISTRIES=(
    "https://registry.npmmirror.com"
    "https://registry.npmjs.org"
    "https://mirrors.cloud.tencent.com/npm"
    "https://mirrors.huaweicloud.com/repository/npm"
    "https://registry.yarnpkg.com"
  )
fi

install_pkgs(){
  (($#)) || return 0
  if command -v apt-get >/dev/null 2>&1; then
    as_root apt-get update -qq || true
    DEBIAN_FRONTEND=noninteractive as_root apt-get install -y "$@" || return 1
  elif command -v dnf >/dev/null 2>&1; then
    as_root dnf install -y "$@" || return 1
  elif command -v yum >/dev/null 2>&1; then
    as_root yum install -y "$@" || return 1
  else
    warn '未识别的包管理器，跳过系统依赖安装'
  fi
}

# ---------------------------------------------------------------- 农场本体

run_pnpm(){
  local bin
  bin="$(pnpm_bin)" || die '无法准备 pnpm（已试本地安装与 corepack）'
  if [[ "$bin" == "__corepack__" ]]; then
    # corepack 沿用它自带的版本，但要跳过 packageManager 版本校验
    COREPACK_NPM_REGISTRY="${NPM_REGISTRIES[0]}" corepack pnpm --pm-on-fail=ignore "$@"
    return
  fi
  local node_bin
  node_bin="$(command -v node 2>/dev/null || true)"
  export NO_UPDATE_NOTIFIER=1
  # pnpm 的入口是 .cjs，需要 Node 来跑；系统装了 pnpm 时可执行文件则直接调用
  if [[ "$bin" == *.cjs || "$bin" == *.js ]]; then
    [[ -n "$node_bin" ]] || die '找不到 node，无法运行 pnpm'
    "$node_bin" "$bin" "$@"
  else
    "$bin" "$@"
  fi
}

# 项目 package.json 里 packageManager 声明的 pnpm 版本（形如 pnpm@10.30.2）
pnpm_required_version(){
  local node_bin ver
  node_bin="$(command -v node 2>/dev/null || true)"
  if [[ -n "$node_bin" && -f "$PROJECT_DIR/package.json" ]]; then
    ver="$("$node_bin" -e 'try{const p=require(process.argv[1]);const m=(p.packageManager||"").match(/^pnpm@(.+)$/);process.stdout.write(m?m[1]:"");}catch(e){}' "$PROJECT_DIR/package.json" 2>/dev/null || true)"
    if [[ -n "$ver" ]]; then printf '%s' "$ver"; return 0; fi
  fi
  printf '%s' "${PNPM_VERSION:-10.30.2}"
}

# 返回一个可执行的 pnpm 入口。优先用与项目声明版本一致的本地安装，
# 避免 corepack 自行下载最新版后因 packageManager 不匹配而直接失败。
pnpm_bin(){
  if [[ -n "${_PNPM_BIN_RESOLVED:-}" && -e "$_PNPM_BIN_RESOLVED" ]]; then
    printf '%s' "$_PNPM_BIN_RESOLVED"; return 0
  fi
  local want reg dir entry ver_out
  want="$(pnpm_required_version)"
  dir="$NAPCAT_DIR/tools/pnpm/$want"
  entry="$dir/node_modules/pnpm/bin/pnpm.cjs"

  # 1) 已经装好过
  if [[ -f "$entry" ]]; then
    _PNPM_BIN_RESOLVED="$entry"; printf '%s' "$entry"; return 0
  fi

  # 2) 系统里现成的 pnpm 版本刚好一致就直接用
  if command -v pnpm >/dev/null 2>&1; then
    ver_out="$(pnpm --version 2>/dev/null || true)"
    if [[ "$ver_out" == "$want" ]]; then
      _PNPM_BIN_RESOLVED="$(command -v pnpm)"; printf '%s' "$_PNPM_BIN_RESOLVED"; return 0
    fi
  fi

  # 3) 用 npm 把这个版本装到脚本目录下（不需要 root，也不碰全局环境）
  if command -v npm >/dev/null 2>&1; then
    mkdir -p "$dir"
    for reg in "${NPM_REGISTRIES[@]}"; do
      if npm install --prefix "$dir" --no-save --no-audit --no-fund --registry="$reg" "pnpm@$want" >/dev/null 2>&1; then
        if [[ -f "$entry" ]]; then
          _PNPM_BIN_RESOLVED="$entry"; printf '%s' "$entry"; return 0
        fi
      fi
    done
  fi

  # 4) 兜底：corepack 带 --pm-on-fail=ignore 跳过版本校验
  if command -v corepack >/dev/null 2>&1; then
    _PNPM_BIN_RESOLVED="__corepack__"; printf '%s' "__corepack__"; return 0
  fi
  return 1
}

# ---------------------------------------------------------------- 当前项目集成

# Compose 管理农场、独立会话宿主和 NapCat，避免独立 docker run 争用容器。
compose_cmd(){
  need docker
  (
    cd "$PROJECT_DIR"
    export NAPCAT_DEVICE_NAME="${NAPCAT_DEVICE_NAME:-$(hostname -s 2>/dev/null || hostname)}"
    docker compose -f "$COMPOSE_FILE" "$@"
  )
}

set_compose_env(){
  local key="$1" value="$2" file="$PROJECT_DIR/.env" tmp
  [[ -f "$file" ]] || : > "$file"
  tmp="$(mktemp "${file}.XXXXXX")"
  # 只修改指定键，不执行 .env 的内容，也不覆盖其它用户配置。
  awk -v key="$key" -v value="$value" '
    BEGIN { found=0 }
    $0 ~ "^[[:space:]]*" key "=" { if (!found) print key "=" value; found=1; next }
    { print }
    END { if (!found) print key "=" value }
  ' "$file" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

install_napcat_docker(){
  need docker
  # 尊重根目录 .env 的镜像设置，下载回退与 Compose 必须使用同一个版本。
  local configured_image
  configured_image="$(compose_cmd config --environment | sed -n 's/^NAPCAT_IMAGE=//p')"
  if [[ -n "$configured_image" ]]; then NAPCAT_IMAGE="$configured_image"; fi
  export NAPCAT_IMAGE
  mkdir -p "$NAPCAT_DIR"
  ensure_napcat_image
  compose_cmd --profile napcat up -d --build napcat
  NAPCAT_MODE=docker
  NAPCAT_ROOT=''
  save_state
  ok 'NapCat 已由当前项目的 Compose 与内置插件安装'
}

install_napcat_plugin(){
  load_state
  if [[ "$NAPCAT_MODE" == docker ]]; then
    # Dockerfile 和 entrypoint 会复制仓库内的插件并生成共享 Token。
    return 0
  fi
  need node
  read_settings
  [[ -n "$NAPCAT_ROOT" ]] || NAPCAT_ROOT="$(napcat_detect_root)"
  node "$MANAGER_HELPER" configure-native "$NAPCAT_ROOT" \
    "$PROJECT_DIR/napcat/plugins/qq-miniapp-openauth" "$NAPCAT_DIR/auth/token" "$ONEBOT_TOKEN"
  save_state
  ok '已安装仓库内置扫码插件，WebUI 和插件共用本机 Token'
}

configure_napcat(){
  install_napcat_plugin
}

write_source_env(){
  mkdir -p "$MANAGER_DIR"
  (
    umask 077
    printf 'export NAPCAT_LOGIN_ENABLED=true\n'
    printf 'export NAPCAT_WEBUI_URL=%q\n' 'http://127.0.0.1:6099/api'
    printf 'export NAPCAT_OPENAUTH_URL=%q\n' 'http://127.0.0.1:6099/plugin/qq-miniapp-openauth/api'
    printf 'export NAPCAT_TOKEN_FILE=%q\n' "$NAPCAT_DIR/auth/token"
    printf 'export FARM_NAPCAT_PLUGIN_TOKEN=%q\n' "$ONEBOT_TOKEN"
    printf 'export FARM_DATA_DIR=%q\n' "$FARM_DATA"
    printf 'export ADMIN_PORT=%q\n' "$(farm_port)"
  ) > "$SOURCE_ENV"
  chmod 600 "$SOURCE_ENV"
}

source_control(){
  need node
  (
    cd "$PROJECT_DIR"
    source "$PROJECT_DIR/tools/load-manager-env.sh"
    node "$PROJECT_DIR/tools/service-control.mjs" "$@"
  )
}

configure_source(){
  read_settings
  # store 在进程中缓存：先停止本项目后端再落盘，宿主保留游戏会话。
  if [[ -f "$PROJECT_DIR/runtime/backend.pid" ]]; then source_control stop backend; fi
  write_source_env
  node "$MANAGER_HELPER" configure-store "$FARM_STORE" \
    'http://127.0.0.1:6099/plugin/qq-miniapp-openauth/api' "$ONEBOT_TOKEN"
  ok '源码扫码已接入内置服务，配置位于 runtime/qq-farm-manager/source.env'
}

configure_docker(){
  # 由一次性容器修改绑定目录，无需宿主安装 Node；先停止缓存配置的后端。
  compose_cmd stop qq-farm-bot
  compose_cmd run --rm --no-deps -T --entrypoint node qq-farm-bot - \
    configure-store /app/core/data/store.json '' '' < "$MANAGER_HELPER"
  compose_cmd up -d --no-deps qq-farm-bot
  ok 'Docker 扫码已接入内置服务及 NapCat 共享 Token'
}

napcat_webui_ready(){
  curl -fsS --max-time 2 'http://127.0.0.1:6099/' >/dev/null 2>&1
}

start_napcat(){
  load_state
  if [[ "$NAPCAT_MODE" == docker ]]; then
    compose_cmd --profile napcat up -d napcat
    return 0
  fi
  [[ "$NAPCAT_MODE" == native ]] || die '请先通过自动配置版安装 NapCat'
  if [[ -f "$NAPCAT_PID" ]] && napcat_pid_alive "$(cat "$NAPCAT_PID")"; then
    ok '本项目 NapCat 已运行'
    return 0
  fi
  if napcat_webui_ready; then die '6099 已被其它 NapCat 实例使用，请先确认安装目录'; fi
  local qq pid i
  qq="$(napcat_detect_qq)" || die '找不到已安装的 LinuxQQ'
  if ! command -v xvfb-run >/dev/null 2>&1 || ! command -v xauth >/dev/null 2>&1; then
    install_pkgs xvfb xauth || install_pkgs xorg-x11-server-Xvfb xorg-x11-xauth
  fi
  need xvfb-run
  need xauth
  mkdir -p "$NAPCAT_DIR"
  nohup xvfb-run -a "$qq" --no-sandbox >> "$NAPCAT_LOG" 2>&1 </dev/null &
  pid=$!
  printf '%s\n' "$pid" > "$NAPCAT_PID"
  for ((i=0; i<60; i++)); do
    if napcat_webui_ready; then
      ok 'NapCat WebUI 已就绪，可在农场面板中扫码'
      return 0
    fi
    kill -0 "$pid" 2>/dev/null || { tail -20 "$NAPCAT_LOG" >&2; die 'NapCat 启动失败'; }
    sleep 1
  done
  die "NapCat WebUI 未就绪，请查看 $NAPCAT_LOG"
}

stop_napcat(){
  load_state
  if [[ "$NAPCAT_MODE" == docker ]]; then
    compose_cmd --profile napcat stop napcat
  elif [[ "$NAPCAT_MODE" == native ]]; then
    napcat_kill_all || die 'NapCat 未能停止'
    rm -f "$NAPCAT_PID"
  fi
}

restart_napcat(){
  stop_napcat
  start_napcat
}

start_source(){
  need_project
  need node
  local bin wrapper first_run=0
  creds_shown || { [[ -f "$FARM_ADMIN" ]] || first_run=1; }
  bin="$(pnpm_bin)" || die '无法安装项目指定版本的 pnpm'
  # service-control 的 FARM_PNPM_BIN 必须是可执行文件；cjs 用 Node 包装。
  mkdir -p "$MANAGER_DIR"
  wrapper="$MANAGER_DIR/pnpm"
  {
    printf '#!/usr/bin/env bash\n'
    if [[ "$bin" == *.cjs || "$bin" == *.js ]]; then
      printf 'exec %q %q "$@"\n' "$(command -v node)" "$bin"
    elif [[ "$bin" == __corepack__ ]]; then
      printf 'exec corepack pnpm "$@"\n'
    else
      printf 'exec %q "$@"\n' "$bin"
    fi
  } > "$wrapper"
  chmod 700 "$wrapper"
  if [[ -f "$SOURCE_ENV" ]]; then
    local env_tmp
    env_tmp="$(mktemp "$SOURCE_ENV.XXXXXX")"
    grep -v '^export FARM_PNPM_BIN=' "$SOURCE_ENV" > "$env_tmp" || true
    printf 'export FARM_PNPM_BIN=%q\n' "$wrapper" >> "$env_tmp"
    chmod 600 "$env_tmp"
    mv "$env_tmp" "$SOURCE_ENV"
  fi
  FARM_PNPM_BIN="$wrapper" source_control start
  if [[ "$first_run" == 1 ]]; then
    report_panel_access 1 admin admin
    mark_creds_shown
  else
    report_panel_access 0
  fi
}

start_docker(){
  need_project
  compose_cmd up -d --build qq-farm-bot session-host
  report_panel_access 0
}

start_farm(){
  if [[ "${1:-source}" == docker ]]; then start_docker; else start_source; fi
}

stop_farm(){
  # 后端停止时，宿主保持游戏连接；整套停止时才显式停止宿主。
  if [[ "${1:-source}" == docker ]]; then
    compose_cmd stop qq-farm-bot
  else
    source_control stop backend
  fi
}

restart_farm(){
  stop_farm "${1:-source}"
  start_farm "${1:-source}"
}

start_stack(){
  local mode="${1:-source}"
  load_state
  if [[ "$mode" == docker ]]; then
    [[ "$NAPCAT_MODE" == docker ]] || die '请先执行 Docker 自动安装配置'
    compose_cmd --profile napcat up -d --build qq-farm-bot session-host napcat
    report_panel_access 0
  else
    [[ "$NAPCAT_MODE" == native && -f "$SOURCE_ENV" ]] || die '请先执行源码自动安装配置'
    start_napcat
    start_source
  fi
}

stop_stack(){
  if [[ "${1:-source}" == docker ]]; then
    compose_cmd --profile napcat stop qq-farm-bot session-host napcat
  else
    source_control stop all
    stop_napcat
  fi
  ok '整套服务已停止'
}

restart_stack(){
  stop_stack "${1:-source}"
  start_stack "${1:-source}"
}

auto_install_shell(){
  preflight_install shell
  read_settings
  install_napcat_shell
  configure_napcat
  configure_source
  restart_napcat
  start_source
}

auto_install_docker(){
  preflight_install docker
  # 显式选择 profile，保留用户原有 COMPOSE_PROFILES。
  set_compose_env NAPCAT_LOGIN_ENABLED true
  install_napcat_docker
  start_docker
  configure_docker
  ok '自动配置完成，请打开农场面板添加 QQ 账号并扫码'
}

fix_qq_login(){
  load_state
  restart_napcat
  # 扫码任务存在后端内存中，重启后端清除卡住的任务，保留会话宿主。
  if [[ "$NAPCAT_MODE" == docker ]]; then
    compose_cmd restart qq-farm-bot
  else
    restart_farm source
  fi
  ok 'QQ 扫码状态已重置，请回到面板刷新二维码'
}

reset_admin(){
  local mode="${1:-source}" new_secret username
  new_secret="QqFarm!$(rand_alnum 16)"
  if [[ "$mode" == docker ]]; then
    compose_cmd stop qq-farm-bot
    username="$(compose_cmd run --rm --no-deps -T --entrypoint node qq-farm-bot - \
      reset-admin /app/core/data/admin.json "$new_secret" < "$MANAGER_HELPER")"
    compose_cmd up -d --no-deps qq-farm-bot
  else
    if [[ -f "$PROJECT_DIR/runtime/backend.pid" ]]; then source_control stop backend; fi
    username="$(node "$MANAGER_HELPER" reset-admin "$FARM_ADMIN" "$new_secret")"
    start_source
  fi
  report_panel_access 1 "$username" "$new_secret"
}

show_status(){
  if [[ "${1:-source}" == docker ]]; then compose_cmd --profile napcat ps; else source_control status; fi
}

# -------- 二级菜单：默认版（只启动农场，不碰 NapCat）

menu_default(){
  while true; do
    printf '\n---- 默认版（只启动农场，不碰 NapCat）----\n'
    printf '1. 源码后台启动\n'
    printf '2. Docker 启动\n'
    printf '3. 停止源码服务\n'
    printf '4. 重启源码服务\n'
    printf '5. 停止 Docker 服务\n'
    printf '6. 重启 Docker 服务\n'
    printf '0. 返回上级\n'
    read -r -p '请选择：' c || return 0
    case "$c" in
      1) start_source;;
      2) start_docker;;
      3) stop_farm source;;
      4) restart_farm source;;
      5) stop_farm docker;;
      6) restart_farm docker;;
      0) return 0;;
      *) warn '无效选项';;
    esac
    read -r -p '按回车继续…' _ || return 0
  done
}

# -------- 二级菜单：自动配置版（自动安装并配置 NapCat 与内置 QQ 扫码）

menu_auto(){
  while true; do
    printf '\n---- 自动配置版（自动安装并配置 NapCat 与内置 QQ 扫码）----\n'
    printf '1. 源码启动 + 全自动安装配置 NapCatShell\n'
    printf '2. Docker 启动 + 全自动安装配置 NapCat\n'
    printf '3. 启动源码\n'
    printf '4. 停止源码\n'
    printf '5. 重启源码\n'
    printf '6. Docker启动\n'
    printf '7. 停止Docker\n'
    printf '8. 重启Docker\n'
    printf '0. 返回上级\n'
    read -r -p '请选择：' c || return 0
    case "$c" in
      1) auto_install_shell;;
      2) auto_install_docker;;
      3) start_stack source;;
      4) stop_stack source;;
      5) restart_stack source;;
      6) start_stack docker;;
      7) stop_stack docker;;
      8) restart_stack docker;;
      0) return 0;;
      *) warn '无效选项';;
    esac
    read -r -p '按回车继续…' _ || return 0
  done
}

# -------- 二级菜单：NapCat 管理（启动 / 停止 / 重启 / 修复 QQ 扫码）

menu_napcat(){
  while true; do
    printf '\n---- NapCat 管理 ----\n'
    printf '1. 启动 NapCat\n'
    printf '2. 停止 NapCat\n'
    printf '3. 重启 NapCat\n'
    printf '4. 修复 QQ 扫码登录（重置卡住的登录状态）\n'
    printf '0. 返回上级\n'
    read -r -p '请选择：' c || return 0
    case "$c" in
      1) start_napcat;;
      2) stop_napcat;;
      3) restart_napcat;;
      4) fix_qq_login;;
      0) return 0;;
      *) warn '无效选项';;
    esac
    read -r -p '按回车继续…' _ || return 0
  done
}

menu(){
  while true; do
    printf '\n==== QQ Farm Bot + NapCat ====\n'
    printf '1. 默认版\n'
    printf '2. 自动配置版\n'
    printf '5. NapCat 管理\n'
    printf '6. 重置源码版管理员密码\n'
    printf '7. 重置 Docker 版管理员密码\n'
    printf '0. 退出\n'
    read -r -p '请选择：' choice || return 0
    case "$choice" in
      1) menu_default; continue;;
      2) menu_auto; continue;;
      5) menu_napcat; continue;;
      6) reset_admin source;;
      7) reset_admin docker;;
      0) exit 0;;
      *) warn '无效选项';;
    esac
    read -r -p '按回车继续…' _ || return 0
  done
}

usage(){
  cat <<'HELP'
QQ Farm Bot + NapCat Linux 管理脚本
仓库：https://github.com/BUGDey/qq-farm-bot-ll
用法：bash qq-farm.sh [命令] [source|docker]
  无参数                     打开交互菜单
  install source|docker      自动安装配置 NapCat 与内置 QQ 扫码，并启动
  start|stop|restart [模式]   仅管理农场后端，停止时保留会话宿主
  start-all|stop-all|restart-all [模式]  管理农场、会话宿主与 NapCat
  status [模式]              查看服务状态
  reset-admin [模式]         重置管理员密码并重启后端
  fix-qq                     修复扫码状态（重启 NapCat 与农场后端）
  --help                     显示帮助
HELP
}

main(){
  local action="${1:-menu}" mode="${2:-source}"
  case "$mode" in source|docker) ;; *) die '模式只能是 source 或 docker';; esac
  case "$action" in --help|-h|help) usage; return 0;; esac
  [[ "$(uname -s)" == Linux ]] || die '管理脚本仅支持 Linux；帮助可在其它系统查看'
  need_project
  case "$action" in
    menu) menu;;
    install) if [[ "$mode" == docker ]]; then auto_install_docker; else auto_install_shell; fi;;
    start) start_farm "$mode";;
    stop) stop_farm "$mode";;
    restart) restart_farm "$mode";;
    start-all) start_stack "$mode";;
    stop-all) stop_stack "$mode";;
    restart-all) restart_stack "$mode";;
    status) show_status "$mode";;
    reset-admin) reset_admin "$mode";;
    fix-qq) fix_qq_login;;
    *) usage >&2; return 1;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
