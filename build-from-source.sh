#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# 在一台全新的 Debian 上部署校友录后端。
#
# jar 默认用 Windows 上编好、发在 Gitee 发行版里的预编译包（国内快），
# 服务器不现场编译。Gitee 附件单个限 100 MB，所以 jar 切片传，脚本自动拼回来并校验 sha256：
# 一行装完（没有仓库目录时会自动把代码拉到 /opt/alumni-link）：
#   curl -fsSL https://gitee.com/yh-official/alumni-link-backend/raw/master/build-from-source.sh | sudo bash -s all
#
# win 上已经 clone 了的，照旧：
#   sudo bash build-from-source.sh all      # 一条命令走完
#
# 也可以分步：
#   sudo bash build-from-source.sh deps     # 装 Docker + git（需要 root）
#   bash build-from-source.sh fetch         # 下载预编译 jar（约 155 MB）
#   bash build-from-source.sh build         # 用 jar 打镜像
#   bash build-from-source.sh db            # 建库 + 导入 alumni-dump.sql
#   bash build-from-source.sh up            # 启动应用 + 导入 work-files.tar.gz
#   bash build-from-source.sh files         # 只导入上传文件（图片）
#   bash build-from-source.sh verify        # 验收，并打印后端地址
#
# 想真的从源码编：sudo bash build-from-source.sh all --from-source
# （需要 JDK 21，首次约 10 分钟）
#
# 跑完会打印形如 http://1.2.3.4:7031/api/ 的后端地址。
#
# 前提：在仓库根目录执行（docker-compose.yml、gradlew、alumni-dump.sql 都在这）。
# 离线/无网环境不要用这个脚本，用 debian-deploy.sh + 镜像 tar.gz。
# ─────────────────────────────────────────────────────────────
set -euo pipefail

# 代码仓库和落地目录：curl|bash 运行时用得上
REPO_URL="${REPO_URL:-https://gitee.com/yh-official/alumni-link-backend.git}"
INSTALL_DIR="${INSTALL_DIR:-/opt/alumni-link}"
# 机器上没有 git 时用它下源码（Debian 新装的机器 git 常常还没装）
ARCHIVE_URL="${ARCHIVE_URL:-https://gitee.com/yh-official/alumni-link-backend/repository/archive/master.tar.gz}"

SELF="${BASH_SOURCE[0]:-$0}"
if [ -f "$SELF" ]; then
    HERE="$(cd "$(dirname "$SELF")" && pwd)"
else
    HERE=""
fi
# curl | bash 时 $0 是 "bash"，没有真实路径，HERE 为空
[ -n "$HERE" ] || HERE="$(pwd)"

APP_IMAGE="${ALUMNI_IMAGE:-alumni-link:1.0.0}"
DUMP="$HERE/alumni-dump.sql"
FILES_TGZ="$HERE/work-files.tar.gz"
# 预编译 jar：Windows 上用 publish-jar.ps1 编好发到 Release，这里直接下载，不在服务器上编。
JAR_NAME="${JAR_NAME:-alumni-link-1.0.0-SNAPSHOT-fat.jar}"
# Gitee 的发行版附件单个不能超过 100 MB，所以 jar 切成几片 + 一个 parts.txt 清单。
# 默认走 Gitee（国内快），失败再退回 GitHub 上的整包。
JAR_MANIFEST_URL="${JAR_MANIFEST_URL:-https://gitee.com/yh-official/alumni-link-backend/releases/download/jar/parts.txt}"
JAR_URL="${JAR_URL:-https://github.com/YH-Official/alumni-link-backend/releases/latest/download/$JAR_NAME}"
JAR_SHA256="${JAR_SHA256:-}"        # 可选：填了就校验（整包下载时用；分片以清单里的 sha256 为准）
JAR_MIN_MB="${JAR_MIN_MB:-100}"     # 小于这个数当成没下全
# 基础镜像：默认 eclipse-temurin:21-jre。拉不动就按 BASE_MIRRORS 里的镜像站挨个试。
BASE_IMAGE="${BASE_IMAGE:-eclipse-temurin:21-jre}"
BASE_MIRRORS="${BASE_MIRRORS:-docker.m.daocloud.io docker.1panel.live hub.1panel.dev docker.1ms.run}"
BASE_PULL_TIMEOUT="${BASE_PULL_TIMEOUT:-120}"   # 每个镜像站最多等这么久，卡住就换下一个
DB_IMAGE="${DB_IMAGE:-mariadb:11.4}"
# 终端里显示进度条，被重定向到日志文件时安静点
if [ -t 1 ]; then CURL_PROGRESS="--progress-bar"; else CURL_PROGRESS="--no-progress-meter"; fi
APP_UID=10001            # 镜像里 app 用户的 uid，见 Dockerfile
# Docker 官方源在国内各镜像点的速度差得离谱（同一台机器实测能差 100 倍以上），
# 默认用中科大；sudo DOCKER_APT_MIRROR=<别的> 可以覆盖，bash build-from-source.sh mirror 可以测速。
DOCKER_MIRRORS=(
    "https://mirrors.ustc.edu.cn/docker-ce"
    "https://repo.huaweicloud.com/docker-ce"
    "https://mirrors.tuna.tsinghua.edu.cn/docker-ce"
    "https://mirrors.cloud.tencent.com/docker-ce"
    "https://mirrors.aliyun.com/docker-ce"
)
DOCKER_MIRROR="${DOCKER_APT_MIRROR:-${DOCKER_MIRRORS[0]}}"
JDK_TARBALL_VERSION="${JDK_TARBALL_VERSION:-21.0.13.1_2}"
JDK_TUNA="https://mirrors.tuna.tsinghua.edu.cn/Adoptium/21/jdk"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[注意]\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "这一步要 root：sudo bash $0 ${1:-}"; }

# 没有 git 时直接下源码压缩包（Debian 新装的机器上 git 常常还没装）
fetch_archive() {                   # fetch_archive <目标目录>
    local dir="$1" tmp size
    command -v curl >/dev/null 2>&1 || return 1
    command -v tar  >/dev/null 2>&1 || return 1
    tmp=$(mktemp -d) || return 1
    printf '  下载源码包 %s\n' "$ARCHIVE_URL"
    if ! curl -fSL --retry 3 --retry-delay 2 --connect-timeout 20 $CURL_PROGRESS \
            -o "$tmp/src.tar.gz" "$ARCHIVE_URL" </dev/null; then
        rm -rf "$tmp"; return 1
    fi
    size=$(( $(stat -c%s "$tmp/src.tar.gz") / 1048576 ))
    printf '  已下载 %s MB，解压到 %s\n' "$size" "$dir"
    mkdir -p "$dir" || { rm -rf "$tmp"; return 1; }
    if ! tar -xzf "$tmp/src.tar.gz" -C "$dir" --strip-components=1; then
        rm -rf "$tmp"; return 1
    fi
    rm -rf "$tmp"
    return 0
}

# ── 仓库文件不在（典型是 curl | bash）就先拉一份代码，再带着参数重跑自己 ──
if [ ! -f "$HERE/docker-compose.yml" ] || [ ! -f "$HERE/alumni-dump.sql" ]; then
    log "当前目录没有仓库文件，先把代码拉到 $INSTALL_DIR"
    mkdir -p "$(dirname "$INSTALL_DIR")" \
        || die "建不了 $INSTALL_DIR（要 root：curl … | sudo bash -s ${1:-all}）"

    if [ -d "$INSTALL_DIR/.git" ] && command -v git >/dev/null 2>&1; then
        log "更新已有代码：$INSTALL_DIR"
        git -C "$INSTALL_DIR" fetch --depth 1 origin master </dev/null >/dev/null 2>&1 || true
        git -C "$INSTALL_DIR" reset --hard origin/master </dev/null >/dev/null 2>&1 \
            || warn "更新失败，用本地现有代码继续"
    elif command -v git >/dev/null 2>&1 && [ ! -e "$INSTALL_DIR/docker-compose.yml" ]; then
        log "git clone $REPO_URL"
        git clone --depth 1 "$REPO_URL" "$INSTALL_DIR" </dev/null \
            || warn "clone 失败，改用源码压缩包"
    fi

    # 没有 git、clone 失败、或目录不是 git 仓库时，退回压缩包（重跑就重新解压，等于更新）
    if [ ! -d "$INSTALL_DIR/.git" ] || [ ! -f "$INSTALL_DIR/docker-compose.yml" ]; then
        log "下载源码压缩包（不需要 git）"
        fetch_archive "$INSTALL_DIR" || die "源码包也下不下来：$ARCHIVE_URL
    换源可以加环境变量：REPO_URL=<仓库地址> ARCHIVE_URL=<压缩包地址>"
    fi

    [ -f "$INSTALL_DIR/docker-compose.yml" ] || die "代码没落地成功，检查 $INSTALL_DIR"
    cd "$INSTALL_DIR"
    exec bash "$INSTALL_DIR/build-from-source.sh" "$@"
fi

cd "$HERE"

compose() {
    if docker compose version >/dev/null 2>&1; then
        docker compose "$@"
    else
        die "缺少 docker compose v2 插件。Debian 自带的 docker.io 不带它，
     请执行：sudo bash $0 deps"
    fi
}

# ── 环境 ──────────────────────────────────────────────────────

check_os() {
    [ -r /etc/os-release ] || die "读不到 /etc/os-release"
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID}${ID_LIKE:-}" in
        *debian*) ;;
        *) die "这个脚本只针对 Debian，当前是 ${PRETTY_NAME:-未知}" ;;
    esac
    # 后面拼 Docker 的 apt 源要用到，个别精简系统里 os-release 没有这一项
    if [ -z "${VERSION_CODENAME:-}" ]; then
        VERSION_CODENAME=$(awk -F= '/^DEBIAN_CODENAME=/{print $2; exit}' /etc/os-release 2>/dev/null || true)
        VERSION_CODENAME="${VERSION_CODENAME:-$(lsb_release -sc 2>/dev/null || true)}"
        [ -n "${VERSION_CODENAME:-}" ] || die "取不到发行版代号（VERSION_CODENAME），无法配置 Docker apt 源"
    fi
    echo "  系统: ${PRETTY_NAME}"
    echo "  架构: $(uname -m)"
    echo "  内存: $(free -h | awk '/^Mem:/{print $2}')，磁盘 $(df -h . | awk 'NR==2{print $4}') 可用"
}

has_jdk21() {
    local jc
    jc="$(command -v javac || true)"
    [ -n "$jc" ] || return 1
    "$jc" -version 2>&1 | grep -q '^javac 21\.'
}

install_docker() {
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        log "docker 已安装：$(docker --version)"
        return 0
    fi
    log "安装 Docker（源：$DOCKER_MIRROR）"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates curl gnupg

    install -m 0755 -d /etc/apt/keyrings /etc/apt/sources.list.d
    curl -fsSL --max-time 30 "$DOCKER_MIRROR/linux/debian/gpg" \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg \
        || die "下载 Docker GPG 公钥失败，检查网络或换 DOCKER_APT_MIRROR=https://download.docker.com"
    chmod a+r /etc/apt/keyrings/docker.gpg

    cat > /etc/apt/sources.list.d/docker.list <<EOF
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] $DOCKER_MIRROR/linux/debian ${VERSION_CODENAME} stable
EOF

    apt-get update || die "apt-get update 失败：检查 $DOCKER_MIRROR 能否访问，或用 DOCKER_APT_MIRROR 换源"
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now docker || warn "systemctl 没能启动 docker，手动看：systemctl status docker"
    else
        warn "这台机器没有 systemd，docker 不会开机自启。手动起：dockerd >/var/log/dockerd.log 2>&1 &"
    fi
    docker --version
    docker compose version
}

# 测一个源的下载速度（MB/s）：从 Packages 索引里挑 containerd.io，下载它的前 4MB
mirror_speed() {                    # mirror_speed <源地址> <发行版代号>
    local base="$1" codename="$2" idx path got
    idx="$base/linux/debian/dists/$codename/stable/binary-amd64/Packages"
    path=$(curl -fsSL --max-time 10 "$idx" 2>/dev/null \
           | awk '/^Filename: .*containerd\.io_/{print $2; exit}' || true)
    if [ -z "${path:-}" ]; then
        path=$(curl -fsSL --max-time 10 "$idx" 2>/dev/null \
               | awk '/^Filename: /{print $2; exit}' || true)
    fi
    if [ -z "${path:-}" ]; then echo 0; return 0; fi
    got=$(curl -s -o /dev/null -r 0-4000000 --max-time 12 \
          -w '%{speed_download}' "$base/linux/debian/$path" 2>/dev/null || true)
    awk -v s="${got:-0}" 'BEGIN{printf "%.2f", s/1048576}'
}

configure_registry_mirror() {
    local f=/etc/docker/daemon.json
    # daocloud 现在稳定，1ms 经常拉到一半卡死；docker 按顺序试，第一个卡住就全卡住
    if [ -f "$f" ] && grep -q 'm\.daocloud\.io' "$f"; then
        log "镜像加速已配好（daocloud 优先），跳过"
        return 0
    fi
    if [ -f "$f" ] && grep -q 'registry-mirrors' "$f"; then
        warn "$f 里的镜像加速是旧的（1ms 现在经常卡死），不覆盖你的文件"
        warn "想换就改成：\"registry-mirrors\": [\"https://docker.m.daocloud.io\", \"https://docker.1ms.run\"]"
        return 0
    fi
    if [ -f "$f" ]; then
        warn "$f 已存在但不含 registry-mirrors，不覆盖。若拉不到基础镜像，"
        warn "请手动往里加：\"registry-mirrors\": [\"https://docker.m.daocloud.io\"]"
        return 0
    fi
    log "配置镜像加速（拉 eclipse-temurin 基础镜像用）"
    mkdir -p /etc/docker
    cat > "$f" <<'EOF'
{
  "registry-mirrors": ["https://docker.m.daocloud.io", "https://docker.1ms.run"]
}
EOF
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart docker || warn "重启 docker 失败，配置已写入 $f，手动重启后生效"
    else
        warn "配置已写入 $f；这台机器没有 systemd，重启 dockerd 后生效"
    fi
}

# 基础镜像：docker.io 直连慢、daemon 里的加速源又不一定生效，
# 这里显式从镜像站拉，拉到了打成原名这个 tag，docker build / compose 就不会再去外网。
ensure_image() {                    # ensure_image <镜像名>
    local img="$1" m ref start rc logf code
    if docker image inspect "$img" >/dev/null 2>&1; then
        log "镜像已在本地：$img"
        return 0
    fi
    log "拉取镜像 $img"
    logf=$(mktemp)
    for m in $BASE_MIRRORS; do
        # 带斜杠的（已指定仓库）不套镜像站前缀
        case "$img" in
            */*) ref="$img" ;;
            *)   ref="$m/library/$img" ;;
        esac

        # 先花 5 秒看站点活不活，免得在死站上干等超时
        if [ "$ref" != "$img" ]; then
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "https://$m/v2/" 2>/dev/null || true)
            case "$code" in
                ""|000)
                    printf '  %s … 连不上，跳过\n' "$m"
                    continue
                    ;;
            esac
        fi

        printf '  试 %s … ' "$ref"
        start=$(date +%s)
        timeout "${BASE_PULL_TIMEOUT:-120}" docker pull "$ref" >"$logf" 2>&1
        rc=$?
        if [ $rc -eq 0 ]; then
            [ "$ref" != "$img" ] && docker tag "$ref" "$img"
            printf '成功，%s 秒\n' "$(( $(date +%s) - start ))"
            rm -f "$logf"
            return 0
        fi
        printf '失败（%s 秒）\n' "$(( $(date +%s) - start ))"
        # 把 docker 的真实报错露出来，方便判断是 DNS、证书还是超时
        tail -2 "$logf" | sed 's/^/      /' >&2
        [ "$ref" = "$img" ] && break
    done
    rm -f "$logf"
    warn "镜像站都没成功，直连 docker.io 试试（会很慢）"
    docker pull "$img" \
        || die "拉不到 $img。可以用 BASE_MIRRORS=\"<镜像站>\" 指定别的，或者先 scp 一个镜像 tar 过来：docker load -i xxx.tar"
    log "镜像就绪：$img"
}

ensure_base_image() { ensure_image "$BASE_IMAGE"; }

install_jdk() {
    if has_jdk21; then
        log "JDK 已就绪：$(javac -version 2>&1)"
        return 0
    fi

    log "安装 JDK 21"
    apt-get update
    if apt-cache show openjdk-21-jdk-headless >/dev/null 2>&1; then
        # Debian 13 (trixie) 主源就有
        DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-21-jdk-headless
    else
        # Debian 12 (bookworm) 主源只有 17，backports 也没有 21，用清华的 Temurin 包
        warn "当前发行版源里没有 openjdk-21，改用清华 Adoptium 镜像"
        local arch
        case "$(uname -m)" in
            x86_64)  arch=x64 ;;
            aarch64) arch=aarch64 ;;
            *) die "不支持的架构 $(uname -m)" ;;
        esac
        local name="OpenJDK21U-jdk_${arch}_linux_hotspot_${JDK_TARBALL_VERSION}.tar.gz"
        cd /opt
        curl -fLO --max-time 600 "$JDK_TUNA/$arch/linux/$name" \
            || die "下载 JDK 失败：$JDK_TUNA/$arch/linux/$name"
        tar xzf "$name"
        rm -f "$name"
        rm -rf /opt/jdk21
        mv jdk-21* /opt/jdk21
        mkdir -p /etc/profile.d
        cat > /etc/profile.d/jdk21.sh <<'EOF'
export JAVA_HOME=/opt/jdk21
export PATH=$JAVA_HOME/bin:$PATH
EOF
        chmod +x /etc/profile.d/jdk21.sh
        # shellcheck disable=SC1091
        . /etc/profile.d/jdk21.sh
    fi

    has_jdk21 || die "JDK 21 安装后仍不可用，检查 PATH"
    log "JDK 就绪：$(javac -version 2>&1)"
}

# ── 数据库 ────────────────────────────────────────────────────

load_env() {
    if [ ! -f "$HERE/.env" ]; then
        [ -f "$HERE/.env.example" ] || die "缺少 .env 和 .env.example"
        cp "$HERE/.env.example" "$HERE/.env"
        local pw
        pw=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)
        sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=$pw|" "$HERE/.env"
        warn "已生成数据库密码并存进 .env，请备份：$pw"
    fi
    # shellcheck disable=SC1091
    set -a; . "$HERE/.env"; set +a
    DB_PASSWORD="${DB_PASSWORD:?密码未设置}"
    APP_PORT="${APP_PORT:-7031}"
    DDL_BOOTSTRAP="${DDL_BOOTSTRAP:-false}"
    export DB_PASSWORD APP_PORT DDL_BOOTSTRAP ALUMNI_IMAGE="${ALUMNI_IMAGE:-$APP_IMAGE}"
}

wait_health() {
    local svc="$1" limit="${2:-60}"
    log "等待 $svc 就绪"
    for _ in $(seq 1 "$limit"); do
        if compose ps --format '{{.Service}} {{.Health}}' 2>/dev/null | grep -q "^${svc} healthy"; then
            echo "  $svc 已就绪"
            return 0
        fi
        sleep 2
    done
    compose logs --tail 40 "$svc" || true
    die "$svc 在 $((limit * 2)) 秒内没有就绪"
}

db_sql() {
    compose exec -T db mariadb -uroot -p"$DB_PASSWORD" "$@"
}

table_count() {
    db_sql -N -e "SELECT COUNT(*) FROM information_schema.tables
                  WHERE table_schema='alumin-link' AND table_type='BASE TABLE';" 2>/dev/null | tr -d '\r '
}

# 容器里 /app/work/files 下已有多少个上传文件（不数目录）
files_count() {
    compose exec -T app sh -c 'find /app/work/files -type f 2>/dev/null | wc -l' 2>/dev/null | tr -d '\r '
}

# 图片包里有多少个文件（条目里不以 / 结尾的）
tarball_file_count() {
    [ -f "$FILES_TGZ" ] || { echo 0; return 0; }
    tar -tzf "$FILES_TGZ" 2>/dev/null | grep -v '/$' | wc -l | tr -d ' \r' || echo 0
}

print_counts() {
    db_sql -N -e "
      SELECT 'sys_user', COUNT(*) FROM \`alumin-link\`.sys_user UNION ALL
      SELECT 'alk_user_profile', COUNT(*) FROM \`alumin-link\`.alk_user_profile UNION ALL
      SELECT 'alk_forum_category', COUNT(*) FROM \`alumin-link\`.alk_forum_category UNION ALL
      SELECT 'alk_school', COUNT(*) FROM \`alumin-link\`.alk_school UNION ALL
      SELECT 'oss_user_file', COUNT(*) FROM \`alumin-link\`.oss_user_file UNION ALL
      SELECT 'sys_role', COUNT(*) FROM \`alumin-link\`.sys_role;" 2>/dev/null \
      | awk -F'\t' '{printf "  %-20s %s\n", $1, $2}'
}

# ── 命令 ──────────────────────────────────────────────────────

cmd_deps() {
    local skip_jdk="${1:-}"
    need_root deps
    check_os
    install_docker
    configure_registry_mirror
    if [ "$skip_jdk" = "--no-jdk" ]; then
        log "跳过 JDK（用预编译 jar 不需要在服务器上编译）"
    else
        install_jdk
    fi
    log "装 git / curl"
    # docker 已预装时 install_docker 会提前返回，这里补一次索引刷新；失败也继续
    apt-get update -y >/dev/null 2>&1 || warn "apt-get update 失败，用现有索引继续"
    DEBIAN_FRONTEND=noninteractive apt-get install -y git curl \
        || die "装 git/curl 失败，检查 apt 源"
    log "依赖就绪"
    docker --version
    docker compose version
    if command -v javac >/dev/null 2>&1; then
        javac -version 2>&1
    else
        echo "javac: 未安装（用预编译 jar 不需要；要从源码编再加：sudo bash $0 deps）"
    fi
    warn "普通用户想免 sudo 用 docker：sudo usermod -aG docker \$USER 然后重新登录"
}

# 各 Docker apt 源测速，挑最快的
cmd_mirror() {
    local codename="${MIRROR_CODENAME:-}"
    if [ -z "$codename" ] && [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        codename=$(. /etc/os-release; printf '%s' "${VERSION_CODENAME:-}")
    fi
    codename="${codename:-trixie}"

    log "测速：每个源下载 4MB（代号 $codename）"
    local best="" bestv=0 m v
    for m in "${DOCKER_MIRRORS[@]}"; do
        v=$(mirror_speed "$m" "$codename")
        printf '  %-50s %7s MB/s\n' "$m" "$v"
        if awk -v a="$v" -v b="$bestv" 'BEGIN{exit !(a>b)}'; then
            best="$m"; bestv="$v"
        fi
    done
    echo
    if [ -n "$best" ]; then
        echo "  最快: $best（$bestv MB/s）"
        echo "  用它装：sudo DOCKER_APT_MIRROR=$best bash $0 deps"
    else
        warn "所有源都测不通，检查网络或代理"
    fi
}

# 从 Gitee 发行版按清单下载分片、拼成 jar（单个附件不能超过 100 MB）
fetch_parts() {                     # fetch_parts <目标文件>，成功返回 0
    local dest="$1" dir manifest base total=0 n=0 want_sha="" kind a b name size got
    dir=$(mktemp -d) || return 1
    manifest="$dir/parts.txt"
    base="${JAR_MANIFEST_URL%/*}"

    if ! curl -fsSL --retry 2 --connect-timeout 20 -o "$manifest" "$JAR_MANIFEST_URL" 2>/dev/null; then
        rm -rf "$dir"; return 1
    fi
    total=$(grep -c '^part ' "$manifest" 2>/dev/null || echo 0)
    if [ "${total:-0}" -eq 0 ]; then
        rm -rf "$dir"; return 1
    fi

    log "下载预编译 jar（分片，共 $total 片）"
    echo "  清单: $JAR_MANIFEST_URL"

    : > "$dest.part"
    while read -r kind a b; do
        case "$kind" in
            sha256) want_sha="$a" ;;
            part)
                n=$((n + 1)); name="$a"; size="${b:-0}"
                printf '  [%d/%d] %s（%d MB）\n' "$n" "$total" "$name" "$((size / 1048576))"
                if ! curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 $CURL_PROGRESS \
                        -o "$dir/$name" "$base/$name"; then
                    rm -rf "$dir"; rm -f "$dest.part"; return 1
                fi
                if [ "$size" -gt 0 ] && [ "$(stat -c%s "$dir/$name")" -ne "$size" ]; then
                    warn "$name 大小不对（期望 $size 字节），重来"
                    rm -rf "$dir"; rm -f "$dest.part"; return 1
                fi
                cat "$dir/$name" >> "$dest.part"
                ;;
        esac
    done < "$manifest"
    rm -rf "$dir"

    if [ -n "$want_sha" ]; then
        got=$(sha256sum "$dest.part" | cut -d' ' -f1)
        if [ "$got" != "$want_sha" ]; then
            rm -f "$dest.part"
            warn "拼接后 sha256 不匹配：期望 $want_sha，实际 $got"
            return 1
        fi
        echo "  sha256 校验通过"
    fi
    mv -f "$dest.part" "$dest"
    return 0
}

# 整包下载（GitHub 那条路，作为分片失败时的备用）
fetch_single() {                    # fetch_single <目标文件>
    local dest="$1" got
    log "下载预编译 jar（整包）"
    echo "  来源: $JAR_URL"
    if ! curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 $CURL_PROGRESS \
            -o "$dest.part" "$JAR_URL"; then
        rm -f "$dest.part"; return 1
    fi
    if [ -n "${JAR_SHA256:-}" ]; then
        got=$(sha256sum "$dest.part" | cut -d' ' -f1)
        if [ "$got" != "$JAR_SHA256" ]; then
            rm -f "$dest.part"
            warn "sha256 不匹配：期望 $JAR_SHA256，实际 $got"
            return 1
        fi
        echo "  sha256 校验通过"
    fi
    mv -f "$dest.part" "$dest"
}

# 下载预编译的 fat jar 到 build/libs（fetch --force 重新下）
cmd_fetch() {
    cd "$HERE"
    local force="${1:-}" dest="build/libs/$JAR_NAME" size mb
    mkdir -p build/libs
    command -v curl >/dev/null 2>&1 || die "没有 curl"

    if [ -f "$dest" ] && [ "$force" != "--force" ]; then
        mb=$(( $(stat -c%s "$dest") / 1048576 ))
        if [ "$mb" -ge "$JAR_MIN_MB" ]; then
            echo "  已有 $dest（${mb} MB），跳过下载。要重下：bash $0 fetch --force"
            return 0
        fi
        warn "$dest 只有 ${mb} MB，像是没下全，重新下载"
    fi

    rm -f "$dest" "$dest.part"
    if fetch_parts "$dest"; then
        :
    else
        warn "Gitee 分片下载失败，改用整包地址重试"
        fetch_single "$dest" || die "两条路都失败了。
    可以在 Windows 上把包传过来：
       scp build/libs/$JAR_NAME  root@<这台机器>:$HERE/build/libs/
    或者换个地址：JAR_MANIFEST_URL=<清单地址> bash $0 fetch"
    fi

    size=$(stat -c%s "$dest")
    [ "$size" -ge $((JAR_MIN_MB * 1048576)) ] || die "下载的包只有 $((size / 1048576)) MB，不完整，重试一次"
    echo "  已下载: $dest（$((size / 1048576)) MB）"
}

cmd_build() {
    cd "$HERE"
    local mode="${1:-}" jar

    if [ "$mode" = "--from-source" ]; then
        has_jdk21 || die "没有 JDK 21。先跑：sudo bash $0 deps"
        [ -x gradlew ] || chmod +x gradlew
        log "从源码构建 fat jar（首次约 10 分钟）"
        ./gradlew bootJar -PtargetOs=linux
    else
        cmd_fetch ""
    fi

    jar="build/libs/$JAR_NAME"
    if [ ! -f "$jar" ]; then
        jar=$(ls -1 build/libs/*-fat.jar 2>/dev/null | head -1 || true)
    fi
    [ -n "$jar" ] || die "没有 *-fat.jar，看上面的输出"
    echo "  产物: $jar（$(du -h "$jar" | cut -f1)）"

    ensure_base_image

    log "构建镜像 $APP_IMAGE"
    docker build --build-arg BASE_IMAGE="$BASE_IMAGE" -t "$APP_IMAGE" .
    docker image inspect "$APP_IMAGE" >/dev/null
    echo "  镜像就绪: $(docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep "^$APP_IMAGE " || true)"
    echo "  [下一步] bash $0 db   然后   bash $0 up（up 会自动导入上传图片）"
}

cmd_db() {
    local force="${1:-}"
    load_env
    docker image inspect "$APP_IMAGE" >/dev/null 2>&1 \
        || die "镜像 $APP_IMAGE 不存在，先跑：bash $0 build"

    log "启动数据库"
    ensure_image "$DB_IMAGE"
    compose up -d db
    wait_health db

    local n
    n=$(table_count || echo 0)
    if [ "${n:-0}" -gt 0 ] && [ "$force" != "--force" ]; then
        log "库里已有 $n 张表，跳过导入（要用最新导出覆盖：bash $0 db --force）"
    else
        [ -f "$DUMP" ] || die "缺少 $DUMP"
        if [ "${n:-0}" -gt 0 ]; then
            warn "--force：先删库再导入，库里现有数据会被覆盖"
            db_sql -e 'DROP DATABASE IF EXISTS `alumin-link`;'
        fi
        log "导入 $DUMP"
        db_sql --default-character-set=utf8mb4 < "$DUMP"
    fi

    log "表数量与关键表行数"
    echo "  表数量: $(table_count)"
    print_counts
    files_hint
}

# 把 work-files.tar.gz 解进 app 容器的 /app/work/files。
# 容器里的应用用 uid 10001 跑（见 Dockerfile），docker cp 进去默认属主是 root，
# 不 chown 的话应用读不了自己的图片，所以解包后统一改属主。
ensure_files() {
    local force="${1:-}"
    if [ ! -f "$FILES_TGZ" ]; then
        warn "没有 $FILES_TGZ，跳过上传文件导入"
        return 0
    fi

    local cid
    cid=$(compose ps -q app 2>/dev/null | head -1 || true)
    [ -n "$cid" ] || die "app 容器没起来，先跑：bash $0 up"

    local n
    n=$(files_count || echo 0)
    if [ "${n:-0}" -gt 0 ] && [ "$force" != "--force" ]; then
        echo "  上传文件: 已有 $n 个，跳过（要覆盖：bash $0 files --force）"
        return 0
    fi

    log "导入上传文件 $FILES_TGZ（$(du -h "$FILES_TGZ" | cut -f1)）"
    docker cp "$FILES_TGZ" "$cid:/tmp/work-files.tar.gz"
    compose exec -T -u root app sh -c \
        "tar -xzf /tmp/work-files.tar.gz -C /app/work || exit 1
         chown -R ${APP_UID}:${APP_UID} /app/work/files
         chown -R ${APP_UID}:${APP_UID} /app/work/image 2>/dev/null || true
         rm -f /tmp/work-files.tar.gz"

    # 导完对数：包里有几个，容器里就该有几个，对不上说明解包/权限有问题
    local want got
    want=$(tarball_file_count)
    got=$(files_count || echo 0)
    echo "  上传文件: 容器内 $got 个 / 包内 $want 个"
    if [ "${got:-0}" -ne "${want:-0}" ]; then
        warn "数量不一致，检查：compose exec app ls -ln /app/work/files"
    fi
}

cmd_files() {
    load_env
    compose up -d >/dev/null 2>&1 || true
    wait_health app
    ensure_files "${1:-}"
}

# 一行状态：告诉用户图片到底导没导、下一步该跑什么。
files_hint() {
    if [ ! -f "$FILES_TGZ" ]; then
        warn "缺少 $FILES_TGZ，上传图片没法自动导入（先 git pull 或把包放仓库根目录）"
        return 0
    fi
    local n
    n=$(files_count 2>/dev/null || echo 0)
    if [ "${n:-0}" -gt 0 ]; then
        echo "  上传文件: 已有 $n 个"
    else
        echo "  [提示] 上传图片还没导入。下一步：bash $0 files"
        echo "         （或直接 bash $0 up，启动应用时会自动导入）"
    fi
}

# 判断是不是公网 IPv4（内网段/回环/链路本地/CGNAT 都不算）
is_public_ipv4() {
    echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    case "$1" in
        10.*|127.*|0.*|169.254.*) return 1 ;;
        192.168.*) return 1 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[0-2][0-9].*) return 1 ;;
    esac
    return 0
}

# 查公网出口 IP。
# 云主机的弹性 IP 大多不在网卡上（NAT 出去的），所以只看路由表拿不到，
# 得问一下"外面看到的我是谁"。查不到就返回失败，调用方退回内网 IP。
detect_public_ip() {
    [ -n "${PUBLIC_IP:-}" ] && { printf '%s' "$PUBLIC_IP"; return 0; }
    [ "${NO_PUBLIC_IP:-0}" = "1" ] && return 1
    command -v curl >/dev/null 2>&1 || return 1

    local u ip
    # 国内能通的排前面，每个最多等 2 秒，查不到就换下一个
    for u in "https://myip.ipip.net" \
             "https://ip.3322.net" \
             "https://ddns.oray.com/checkip" \
             "https://api.ipify.org" \
             "https://ipinfo.io/ip"; do
        ip=$(curl -fsS -4 --connect-timeout 2 --max-time 2 "$u" 2>/dev/null \
             | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1 || true)
        if [ -n "$ip" ] && is_public_ipv4 "$ip"; then
            printf '%s' "$ip"
            return 0
        fi
    done
    return 1
}

# 取本机对外可用的局域网 IP：只查路由表，不联网
detect_ip() {
    local ip=""
    if command -v ip >/dev/null 2>&1; then
        ip=$(ip route get 1.1.1.1 2>/dev/null \
             | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)
    fi
    [ -n "$ip" ] || ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    [ -n "$ip" ] || ip=$(hostname -i 2>/dev/null | awk '{print $1}' || true)
    [ -n "$ip" ] || ip=$(ipconfig 2>/dev/null | awk '/IPv4/{print $NF; exit}' | tr -d '\r' || true)
    [ -n "$ip" ] || ip="127.0.0.1"
    printf '%s' "$ip"
}

# 最后一步：把后端地址打出来，形如 http://1.2.3.4:7031/api/
print_backend_url() {
    local lan pub
    lan=$(detect_ip)
    pub=$(detect_public_ip 2>/dev/null || true)

    printf '\n────────────────────────────────────────────\n'
    if [ -n "$pub" ]; then
        printf ' 后端地址: http://%s:%s/api/\n' "$pub" "$APP_PORT"
        if [ "$pub" != "$lan" ]; then
            printf ' 内网地址: http://%s:%s/api/\n' "$lan" "$APP_PORT"
        fi
    else
        printf ' 后端地址: http://%s:%s/api/\n' "$lan" "$APP_PORT"
        printf ' （没有用公网 IP；有公网 IP 的话用 PUBLIC_IP=<地址> 指定）\n'
    fi
    printf ' 本机访问: http://127.0.0.1:%s/api/\n' "$APP_PORT"
    if [ -n "$pub" ]; then
        printf ' 外网访问不通先看安全组/防火墙有没有放行 %s/tcp\n' "$APP_PORT"
    else
        printf ' 局域网内其它设备用第一条；访问不通检查防火墙 %s/tcp\n' "$APP_PORT"
    fi
    printf '────────────────────────────────────────────\n'
}

cmd_up() {
    load_env
    log "启动应用（端口 $APP_PORT）"
    compose up -d
    wait_health db
    wait_health app
    compose ps
    ensure_files "${1:-}"
    print_backend_url
}

cmd_verify() {
    load_env
    log "容器状态"
    compose ps

    log "数据库连接"
    compose logs app 2>&1 | grep -E 'Started database\[db\]' | tail -1 \
        || warn "日志里没有 'Started database[db]'"

    log "HTTP"
    printf '  /          -> '; curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 "http://127.0.0.1:${APP_PORT}/" || echo '?'
    printf '  /admin/db  -> '; curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 "http://127.0.0.1:${APP_PORT}/admin/db" || echo '?'
    printf '  /api/      -> '; curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 "http://127.0.0.1:${APP_PORT}/api/" || echo '?'

    log "数据"
    echo "  表数量: $(table_count)"
    echo "  上传文件: $(files_count || echo 0) 个"
    print_counts
    print_backend_url
}

cmd_help() {
    cat <<'EOF'
用法：bash build-from-source.sh <命令>

  deps     装 Docker + compose 插件 + 镜像加速 + JDK 21 + git（需要 root）
           deps --no-jdk：不装 JDK（用预编译 jar 时不需要）
  fetch    下载 Windows 上编好的 jar（默认 Gitee 分片），不现场编译
           已有完整包时跳过；重下：fetch --force
  build    用 jar 打 docker 镜像（默认走预编译包）
           build --from-source：在服务器上 ./gradlew bootJar
  base     只拉基础镜像（直连 docker.io 很慢，会挨个试镜像站）
  db       启动数据库、导入 alumni-dump.sql、打印行数
           已建过库时跳过；要换成最新导出：db --force（先删库）
  files    把 work-files.tar.gz 解进容器 /app/work/files 并改属主
           已有文件时跳过；要覆盖：files --force
  up       启动应用并等待健康，顺带导入上传文件
  verify   验收：容器 / 数据库连接 / HTTP / 数据
  all      deps + build + db + up + verify
  mirror   测各个 Docker apt 源的速度，挑最快的（装依赖前跑一下很有用）

  up / verify 结束会打印后端地址，形如 http://1.2.3.4:7031/api/
            （优先查公网出口 IP；查不到用内网 IP，可 PUBLIC_IP=<地址> 指定）
  Docker 源默认用中科大；换源：sudo DOCKER_APT_MIRROR=<地址> bash build-from-source.sh deps

离线环境请改用 debian-deploy.sh（镜像 tar.gz 那条路）。
EOF
}

case "${1:-help}" in
    deps)   cmd_deps "${2:-}" ;;
    fetch)  cmd_fetch "${2:-}" ;;
    build)  cmd_build "${2:-}" ;;
    base)   ensure_base_image ;;
    db)     cmd_db "${2:-}" ;;
    files)  cmd_files "${2:-}" ;;
    up)     cmd_up "${2:-}" ;;
    verify) cmd_verify ;;
    mirror) cmd_mirror ;;
    all)
        if [ "${2:-}" = "--from-source" ]; then
            cmd_deps ""
            cmd_build "--from-source"
        else
            cmd_deps "--no-jdk"
            cmd_build ""
        fi
        cmd_db
        cmd_up
        cmd_verify
        ;;
    *) cmd_help ;;
esac
