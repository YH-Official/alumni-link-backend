#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# 在一台全新的 Debian 上从源码构建并部署校友录后端。
#
#   sudo bash build-from-source.sh all      # 一条命令走完
#
# 也可以分步：
#   sudo bash build-from-source.sh deps     # 装 Docker + JDK 21 + git（需要 root）
#   bash build-from-source.sh build         # 构建 jar 和镜像
#   bash build-from-source.sh db            # 建库 + 导入 alumni-dump.sql
#   bash build-from-source.sh up            # 启动应用 + 导入 work-files.tar.gz
#   bash build-from-source.sh files         # 只导入上传文件（图片）
#   bash build-from-source.sh verify        # 验收
#   bash build-from-source.sh public-url    # 给 7031 分配一个 https 网址
#
# 只想发个公网链接、不跑构建：bash instabox-public-url.sh --port 7031
#
# 前提：在仓库根目录执行（docker-compose.yml、gradlew、alumni-dump.sql 都在这）。
# 离线/无网环境不要用这个脚本，用 debian-deploy.sh + 镜像 tar.gz。
# ─────────────────────────────────────────────────────────────
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

APP_IMAGE="${ALUMNI_IMAGE:-alumni-link:1.0.0}"
DUMP="$HERE/alumni-dump.sql"
FILES_TGZ="$HERE/work-files.tar.gz"
APP_UID=10001            # 镜像里 app 用户的 uid，见 Dockerfile
DOCKER_MIRROR="${DOCKER_APT_MIRROR:-https://mirrors.aliyun.com/docker-ce}"
JDK_TARBALL_VERSION="${JDK_TARBALL_VERSION:-21.0.13.1_2}"
JDK_TUNA="https://mirrors.tuna.tsinghua.edu.cn/Adoptium/21/jdk"

# ── InstaBox 公网 HTTPS 网址（public-url 命令用）─────────────
# ★★★ 在这里填 API Key ★★★
# dashboard.instabox.sh → API keys 生成，要给 machines:read + machines:write。
# 环境变量 INSTABOX_API_KEY 优先于这里。
INSTABOX_API_KEY="${INSTABOX_API_KEY:-ibk_g5se7fntki44nngy6qj6r57m6vdyvuikb34oabcqsls6xc4xooiq}"
INSTABOX_API_URL="${INSTABOX_API_URL:-https://api.instabox.sh}"
# 发布成 public（谁拿到链接都能开）还是 private（只给拿到带 token 链接的人）
PUBLIC_ACCESS="${PUBLIC_ACCESS:-public}"
IBX_JSON=false                      # public-url --json：stdout 只留接口返回的 JSON

log()  {
    # --json 时日志走 stderr，保证 stdout 只有 JSON
    if [ "${IBX_JSON:-false}" = true ]; then
        printf '\033[1;36m==> %s\033[0m\n' "$*" >&2
    else
        printf '\n\033[1;36m==> %s\033[0m\n' "$*"
    fi
}
warn() { printf '\033[1;33m[注意]\033[0m %s\n' "$*" >&2; }
die()  { printf '\n\033[1;31m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "这一步要 root：sudo bash $0 ${1:-}"; }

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

    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL --max-time 30 "$DOCKER_MIRROR/linux/debian/gpg" \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg \
        || die "下载 Docker GPG 公钥失败，检查网络或换 DOCKER_APT_MIRROR=https://download.docker.com"
    chmod a+r /etc/apt/keyrings/docker.gpg

    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] $DOCKER_MIRROR/linux/debian ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list

    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
    docker --version
    docker compose version
}

configure_registry_mirror() {
    local f=/etc/docker/daemon.json
    if [ -f "$f" ] && grep -q 'registry-mirrors' "$f"; then
        log "registry-mirrors 已配置，跳过"
        return 0
    fi
    if [ -f "$f" ]; then
        warn "$f 已存在但不含 registry-mirrors，不覆盖。若拉不到基础镜像，"
        warn "请手动往里加：\"registry-mirrors\": [\"https://docker.1ms.run\"]"
        return 0
    fi
    log "配置镜像加速（拉 eclipse-temurin 基础镜像用）"
    mkdir -p /etc/docker
    cat > "$f" <<'EOF'
{
  "registry-mirrors": ["https://docker.1ms.run", "https://docker.m.daocloud.io"]
}
EOF
    systemctl restart docker
}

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
    need_root deps
    check_os
    install_docker
    configure_registry_mirror
    install_jdk
    log "装 git / curl / jq（public-url 要用）"
    # docker 已预装时 install_docker 会提前返回，这里补一次索引刷新；失败也继续
    apt-get update -y >/dev/null 2>&1 || warn "apt-get update 失败，用现有索引继续"
    DEBIAN_FRONTEND=noninteractive apt-get install -y git curl jq \
        || die "装 git/curl/jq 失败，检查 apt 源"
    # uuidgen 只用来生成请求 id：有的源里没有 uuid-runtime（Debian 13 上就常见），
    # 装不上不算错，发布链接时会用 /proc/sys/kernel/random/uuid 兜底。
    if ! command -v uuidgen >/dev/null 2>&1; then
        if detect_pkg_manager; then
            install_tool uuidgen \
                || warn "uuidgen 装不上（源里没有 uuid-runtime），发布链接时用 /proc/sys/kernel/random/uuid 兜底"
        else
            warn "没有包管理器，uuidgen 用 /proc/sys/kernel/random/uuid 兜底"
        fi
    fi
    log "依赖就绪"
    docker --version
    docker compose version
    javac -version
    warn "普通用户想免 sudo 用 docker：sudo usermod -aG docker \$USER 然后重新登录"
}

cmd_build() {
    cd "$HERE"
    has_jdk21 || die "没有 JDK 21。先跑：sudo bash $0 deps"
    [ -x gradlew ] || chmod +x gradlew

    log "构建 fat jar（首次约 10 分钟）"
    ./gradlew bootJar

    local jar
    jar=$(ls -1 build/libs/*-fat.jar 2>/dev/null | head -1 || true)
    [ -n "$jar" ] || die "没有生成 *-fat.jar，看上面的 Gradle 输出"
    echo "  产物: $jar（$(du -h "$jar" | cut -f1)）"

    log "构建镜像 $APP_IMAGE"
    docker build -t "$APP_IMAGE" .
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
        "tar -xzf /tmp/work-files.tar.gz -C /app/work && chown -R ${APP_UID}:${APP_UID} /app/work/files && rm -f /tmp/work-files.tar.gz"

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

cmd_up() {
    load_env
    log "启动应用（端口 $APP_PORT）"
    compose up -d
    wait_health db
    wait_health app
    compose ps
    ensure_files "${1:-}"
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

    log "数据"
    echo "  表数量: $(table_count)"
    echo "  上传文件: $(files_count || echo 0) 个"
    print_counts
}

# ── 公网 HTTPS 网址（InstaBox）───────────────────────────────
# 接口文档：POST /v1/machines/{id}/ports
#   https://instabox.sh/docs/api-reference/give-one-http-port-of-a-sandbox-an-https-url-public-or-private
# 把机器上的一个 HTTP 端口发布成 https://<端口>-<机器>.<域名>，并自动认出当前 machine id。

# curl、jq 是硬依赖；uuidgen 装不上不算错（UUID 有别的办法生成），
# 有的发行版/镜像源里根本没有 uuid-runtime —— Debian 13 (trixie) 上就常见。
PM=""
SUDO=""

detect_pkg_manager() {
    [ -n "$PM" ] && return 0
    local candidate
    for candidate in apt-get dnf yum apk zypper pacman; do
        if command -v "$candidate" >/dev/null 2>&1; then PM="$candidate"; break; fi
    done
    [ -n "$PM" ] || return 1
    if [ "$(id -u)" -ne 0 ]; then
        command -v sudo >/dev/null 2>&1 || return 1
        SUDO="sudo"
    fi
    return 0
}

package_candidates() {              # 一个命令对应的候选包名（空格分隔，按顺序试）
    case "$1:$2" in
        uuidgen:apt-get) echo "uuid-runtime util-linux" ;;
        uuidgen:apk)     echo "util-linux-misc util-linux" ;;
        uuidgen:*)       echo "util-linux" ;;
        *)               echo "$1" ;;
    esac
}

refresh_index() {                   # 刷索引，失败也不致命（离线/源坏也能继续）
    case "$PM" in
        apt-get) $SUDO apt-get update -y >/dev/null 2>&1 || true ;;
        apk)     $SUDO apk update >/dev/null 2>&1 || true ;;
        pacman)  $SUDO pacman -Sy >/dev/null 2>&1 || true ;;
        *)       : ;;
    esac
}

install_package() {                 # install_package <包名> → 0/1
    case "$PM" in
        apt-get) DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y "$1" >/dev/null 2>&1 ;;
        apk)     $SUDO apk add --no-cache "$1" >/dev/null 2>&1 ;;
        pacman)  $SUDO pacman -S --noconfirm --needed "$1" >/dev/null 2>&1 ;;
        *)       $SUDO "$PM" install -y "$1" >/dev/null 2>&1 ;;
    esac
}

install_tool() {                    # install_tool <命令> → 0/1，逐个候选包试
    local tool="$1" pkg
    for pkg in $(package_candidates "$tool" "$PM"); do
        if install_package "$pkg" && command -v "$tool" >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

ensure_port_deps() {                # 缺 curl / jq / uuidgen 就自己装，uuidgen 可选
    local tool
    local -a missing=()
    for tool in curl jq uuidgen; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    [ "${#missing[@]}" -eq 0 ] && return 0

    if detect_pkg_manager; then
        log "安装依赖：${missing[*]}"
        refresh_index
        for tool in "${missing[@]}"; do
            install_tool "$tool" || {
                if [ "$tool" = uuidgen ]; then
                    warn "uuidgen 装不上（这个源里没有 uuid-runtime），改用 /proc/sys/kernel/random/uuid"
                fi
            }
        done
    else
        warn "没有可用的包管理器，不自动装依赖"
    fi

    for tool in curl jq; do
        command -v "$tool" >/dev/null 2>&1 \
            || die "缺 $tool，自动安装也没成功；请手动装（Debian: apt-get install -y $tool）"
    done
    command -v uuidgen >/dev/null 2>&1 || warn "没有 uuidgen，请求 id 用 /proc/sys/kernel/random/uuid 生成"
}

# 生成一个 UUID：有 uuidgen 就用，没有就从内核随机数里拼
gen_uuid() {
    if command -v uuidgen >/dev/null 2>&1; then
        uuidgen && return 0
    fi
    if [ -r /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
        return 0
    fi
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 16
        return 0
    fi
    printf '%04x%04x-%04x-%04x-%04x-%04x%04x%04x' \
        "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM" "$RANDOM"
}

require_instabox_key() {
    case "$INSTABOX_API_KEY" in
        *'在这里换成你自己的'*)
            die "先在脚本顶部填 INSTABOX_API_KEY（dashboard.instabox.sh → API keys，要有 machines:read + machines:write）" ;;
        ibk_*) ;;
        '')    die "INSTABOX_API_KEY 是空的" ;;
        *)     die "INSTABOX_API_KEY 形状不对（应该 ibk_ 开头）" ;;
    esac
}

IBX_BODY=""                         # 接口响应落在这个临时文件里
IBX_IDEMPOTENCY=""

ibx_api() {                         # ibx_api <GET|POST|DELETE> <path> [body] → 打印状态码
    local method="$1" path="$2" payload="${3:-}" code
    local -a headers=(
        -H "X-API-Key: $INSTABOX_API_KEY"
        -H 'Content-Type: application/json'
        -H 'Accept: application/json'
    )
    if [ -n "$IBX_IDEMPOTENCY" ]; then
        headers+=(-H "Idempotency-Key: $IBX_IDEMPOTENCY")
    fi
    if [ -n "$payload" ]; then
        code=$(curl -sS --max-time 30 -o "$IBX_BODY" -w '%{http_code}' -X "$method" \
                    "$INSTABOX_API_URL$path" "${headers[@]}" --data "$payload" 2>/dev/null) || code=000
    else
        code=$(curl -sS --max-time 30 -o "$IBX_BODY" -w '%{http_code}' -X "$method" \
                    "$INSTABOX_API_URL$path" "${headers[@]}" 2>/dev/null) || code=000
    fi
    printf '%s' "$code"
}

ibx_error_text() {                  # 把 {"error":{code,message,hint}} 压成一行
    local code_text message hint
    code_text=$(jq -r '.error.code // empty' "$IBX_BODY" 2>/dev/null || true)
    message=$(jq -r '.error.message // empty' "$IBX_BODY" 2>/dev/null || true)
    hint=$(jq -r '.error.hint // empty' "$IBX_BODY" 2>/dev/null || true)
    if [ -z "$code_text" ] && [ -z "$message" ]; then
        head -c 300 "$IBX_BODY" 2>/dev/null || true
        return 0
    fi
    printf '%s%s%s' "${code_text:-error}" \
        "${message:+: $message}" "${hint:+（$hint）}"
}

ibx_machine_list() {                # 每行：id<TAB>name<TAB>state
    local cursor="" path code out=""
    while :; do
        path="/v1/machines?limit=100"
        [ -n "$cursor" ] && path="$path&cursor=$cursor"
        code=$(ibx_api GET "$path")
        case "$code" in
            200) ;;
            401) die "API Key 无效或已过期：$(ibx_error_text)" ;;
            403) die "API Key 少了 machines:read 权限：$(ibx_error_text)" ;;
            000) die "连不上 $INSTABOX_API_URL，检查网络" ;;
            *)   die "列 machine 失败（HTTP $code）：$(ibx_error_text)" ;;
        esac
        out="$out$(jq -r '.machines[] | [.id, .name, .state] | @tsv' "$IBX_BODY" 2>/dev/null || true)"$'\n'
        cursor=$(jq -r '.nextCursor // empty' "$IBX_BODY" 2>/dev/null || true)
        [ -n "$cursor" ] || break
    done
    printf '%s' "$out"
}

# 认出「当前这台 machine」的 id：
#   --machine / MACHINE_ID / INSTABOX_MACHINE_ID / SANDBOX_ID
#   → 沙箱内身份文件 → 主机名 instabox-<name> 反查 → 组织里只剩一台
ibx_machine_id() {
    local override="${1:-}" id host name matches count file
    local pattern='^m_[a-z2-7]{26}$'

    if [ -n "$override" ]; then
        [[ "$override" =~ $pattern ]] \
            || die "--machine 给的 id 不合法（要 m_ 加 26 位小写 base32）：$override"
        printf '%s' "$override"
        return 0
    fi

    for name in MACHINE_ID INSTABOX_MACHINE_ID SANDBOX_ID; do
        id="$(eval "printf '%s' \"\${$name:-}\"")"
        if [[ "$id" =~ $pattern ]]; then
            printf '%s' "$id"
            return 0
        fi
    done

    for file in "${HOME:-/root}/MACHINE.md" /data/MACHINE.md \
                /run/instabox/machine-id /run/instabox/machine \
                /etc/instabox/machine-id /var/run/instabox/machine-id; do
        [ -r "$file" ] || continue
        id=$(grep -aoE 'm_[a-z2-7]{26}' "$file" 2>/dev/null | head -1 || true)
        if [ -n "$id" ]; then
            printf '%s' "$id"
            return 0
        fi
    done

    local list
    list="$(ibx_machine_list)" || exit 1

    host=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || true)
    if [ -n "$host" ]; then
        name="${host#instabox-}"
        matches=$(printf '%s' "$list" | awk -F'\t' -v n="$name" '$2 == n { print $1 }')
        count=$(printf '%s' "$matches" | grep -c . || true)
        if [ "$count" -eq 1 ]; then
            printf '%s' "$matches"
            return 0
        fi
    fi

    count=$(printf '%s' "$list" | awk -F'\t' '{ print $1 }' | grep -c . || true)
    if [ "$count" -eq 1 ]; then
        warn "没认出当前是哪台，组织里只有一台 machine，就用它"
        printf '%s' "$list" | awk -F'\t' 'NR==1 { print $1 }'
        return 0
    fi

    printf '\n 组织里共 %s 台 machine，没法确定是哪一台：\n' "$count" >&2
    printf '%s' "$list" | awk -F'\t' '{ printf "   %s  %-20s (%s)\n", $1, $2, $3 }' >&2
    warn "用 --machine m_xxx 指定，或者设 MACHINE_ID=m_xxx"
    return 1
}

ibx_publish_port() {                # ibx_publish_port <port> <name> <access> <rotate> → 打印链接
    local port="$1" name="$2" access="$3" rotate="${4:-false}" payload code url
    payload=$(jq -nc --argjson port "$port" --arg name "$name" --arg access "$access" \
        --argjson rotate "$rotate" \
        '{ port: $port, name: $name, protocol: "http" }
         + (if $access == "private" then { access: "private" } else {} end)
         + (if $rotate then { rotateToken: true } else {} end)')

    code=$(ibx_api POST "/v1/machines/$IBX_MACHINE_ID/ports" "$payload")
    case "$code" in
        200|201) ;;
        400) die "发布被拒绝（HTTP 400）：$(ibx_error_text)" ;;
        401) die "API Key 无效（HTTP 401）：$(ibx_error_text)" ;;
        403) die "API Key 缺 machines:write 权限（HTTP 403）：$(ibx_error_text)" ;;
        404) die "找不到 machine $IBX_MACHINE_ID（HTTP 404）：$(ibx_error_text)" ;;
        429) die "这台 machine 已经有 16 个端口在发布状态（HTTP 429），先 unpublish 一个" ;;
        503) die "这台机器所在区域还没启用公网端口（HTTP 503）：$(ibx_error_text)" ;;
        000) die "连不上 $INSTABOX_API_URL，检查网络" ;;
        *)   die "发布失败（HTTP $code）：$(ibx_error_text)" ;;
    esac

    if [ "$access" = private ]; then
        url=$(jq -r '.tokenUrl // .url // empty' "$IBX_BODY" 2>/dev/null || true)
    else
        url=$(jq -r '.url // empty' "$IBX_BODY" 2>/dev/null || true)
    fi
    [ -n "$url" ] || die "接口没返回 url，原文：$(head -c 400 "$IBX_BODY")"
    printf '%s' "$url"
}

public_url_usage() {
    cat <<'EOF'
用法：bash build-from-source.sh public-url [选项]

  --port, -p N      要发布的端口，默认取 .env 的 APP_PORT，再默认 7031（1024-65535）
  --private         私有：链接里带 token，只有拿到链接的人能打开
  --rotate-token    配合 --private：换掉旧的 token，旧链接立刻失效
  --public          公开（默认，谁拿到链接都能开）
  --name, -n TEXT   端口在面板里的名字，默认 "alumni-link <端口>"
  --machine, -m ID  手动指定 machine id（m_ 开头），不做自动识别
  --json            只输出接口返回的 JSON（日志走 stderr）
  --url URL         换 API 地址，默认 https://api.instabox.sh
  -h, --help        这份说明

自动识别 machine id 的顺序：--machine → MACHINE_ID/INSTABOX_MACHINE_ID/SANDBOX_ID
→ 沙箱内身份文件（~/MACHINE.md、/run/instabox/machine-id …）→ 主机名 instabox-<name>
反查组织列表 → 组织里只剩一台时用它。都对不上会列出现有 machine 让你手动指定。

API Key 写在脚本顶部 INSTABOX_API_KEY（dashboard.instabox.sh → API keys，要
machines:read + machines:write）；curl / jq / uuidgen 缺了脚本会自己装。
发布端口不会起服务，端口上得先有东西在听。
EOF
}

cmd_public_url() {                  # 参数见 public_url_usage
    # 端口默认跟 .env 里的 APP_PORT 走（只读这一行，不校验数据库密码），再默认 7031
    if [ -z "${APP_PORT:-}" ] && [ -r "$HERE/.env" ]; then
        APP_PORT=$(sed -n 's/^APP_PORT=[[:space:]]*//p' "$HERE/.env" | tail -1 | tr -d '"'\'' \r')
    fi
    local port="${APP_PORT:-7031}" access="$PUBLIC_ACCESS" rotate=false
    local name="" machine_override="" show_json=false url state body
    while [ $# -gt 0 ]; do
        case "$1" in
            --port|-p)      port="${2:?--port 需要一个端口号}"; shift 2 ;;
            --private)      access=private; shift ;;
            --public)       access=public; shift ;;
            --rotate-token) rotate=true; shift ;;
            --name|-n)      name="${2:?--name 需要一个名字}"; shift 2 ;;
            --machine|-m)   machine_override="${2:?--machine 需要一个 m_ 开头的 id}"; shift 2 ;;
            --json)         show_json=true; IBX_JSON=true; shift ;;
            --url)          INSTABOX_API_URL="${2:?--url 需要一个地址}"; shift 2 ;;
            -h|--help)      public_url_usage; return 0 ;;
            *)              die "public-url 不认识的参数：$1（public-url --help 看用法）" ;;
        esac
    done
    case "$port" in ''|*[!0-9]*) die "端口必须是数字：$port" ;; esac
    [ "$port" -ge 1024 ] && [ "$port" -le 65535 ] \
        || die "InstaBox 只能发布 1024-65535 的端口（现在是 $port）"
    [ -n "$name" ] || name="alumni-link $port"
    if [ "$rotate" = true ] && [ "$access" != private ]; then
        die "--rotate-token 只能配合 --private 用（公开端口没有 token）"
    fi

    require_instabox_key
    ensure_port_deps
    IBX_IDEMPOTENCY="$(gen_uuid || true)"
    body="$(mktemp)"
    IBX_BODY="$body"

    log "识别当前 machine"
    IBX_MACHINE_ID="$(ibx_machine_id "$machine_override")" || { rm -f "$body"; exit 1; }
    log "machine: $IBX_MACHINE_ID"

    state=$(ibx_api GET "/v1/machines/$IBX_MACHINE_ID" || true)
    if [ "$state" = 200 ]; then
        state=$(jq -r '.state // empty' "$IBX_BODY" 2>/dev/null || true)
        if [ -n "$state" ] && [ "$state" != running ]; then
            warn "这台 machine 现在是 $state；链接能发布，但要等它 running 才打得开"
        fi
    fi
    if command -v ss >/dev/null 2>&1 && ! ss -ltn 2>/dev/null | awk '{ print $4 }' | grep -qE "[:.]$port\$"; then
        warn "本机 $port 端口现在没人监听，链接会 404/502，先确认应用起来了"
    fi

    log "发布 $port 端口（$access）"
    url="$(ibx_publish_port "$port" "$name" "$access" "$rotate")"

    if [ "$show_json" = true ]; then
        cat "$body"; printf '\n'
        rm -f "$body"
        return 0
    fi
    rm -f "$body"

    cat <<EOF

────────────────────────────────────────────────────────────
 machine : $IBX_MACHINE_ID
 名字    : $name
 端口    : $port（$access）
 链接    : $url
EOF
    if [ "$access" = private ]; then
        printf ' 提示：链接里带 token，只发给该看的人；加 --rotate-token 重新发布会换掉旧的。\n'
    fi
    printf '────────────────────────────────────────────────────────────\n'
}

cmd_help() {
    cat <<'EOF'
用法：bash build-from-source.sh <命令>

  deps     装 Docker + compose 插件 + 镜像加速 + JDK 21 + git（需要 root）
  build    ./gradlew bootJar 并构建 docker 镜像
  db       启动数据库、导入 alumni-dump.sql、打印行数
           已建过库时跳过；要换成最新导出：db --force（先删库）
  files    把 work-files.tar.gz 解进容器 /app/work/files 并改属主
           已有文件时跳过；要覆盖：files --force
  up       启动应用并等待健康，顺带导入上传文件
  verify   验收：容器 / 数据库连接 / HTTP / 数据
  all      deps + build + db + up + verify，最后发布公网 HTTPS 网址

  public-url   给本机端口（默认 7031）分配一个 InstaBox https 网址并打印
               bash build-from-source.sh public-url [--port 8080] [--private|--public]
                    [--rotate-token] [--name TEXT] [--machine m_xxx] [--json] [--url URL]
               自动认 machine id（--machine → MACHINE_ID 等环境变量 → 沙箱身份文件
               → 主机名 instabox-<name> 反查 → 只剩一台），链接默认公开。
               需要先在脚本顶部填 INSTABOX_API_KEY（machines:read + machines:write），
               curl / jq / uuidgen 缺什么它会自己装上。详细选项：public-url --help

离线环境请改用 debian-deploy.sh（镜像 tar.gz 那条路）。
EOF
}

case "${1:-help}" in
    deps)   cmd_deps ;;
    build)  cmd_build ;;
    db)     cmd_db "${2:-}" ;;
    files)  cmd_files "${2:-}" ;;
    up)     cmd_up "${2:-}" ;;
    verify) cmd_verify ;;
    public-url)
        shift || true
        cmd_public_url "$@"
        ;;
    all)
        cmd_deps
        cmd_build
        cmd_db
        cmd_up
        cmd_verify
        log "分配公网 HTTPS 网址"
        if [ -n "${INSTABOX_API_KEY:-}" ] && [[ "${INSTABOX_API_KEY}" == ibk_* ]]; then
            # 子 shell 里跑：网址没拿到不影响前面已经部署好的服务
            ( cmd_public_url ) || warn "公网链接没拿到，见上面的错误；填好 key 后单独跑：bash $0 public-url"
        else
            warn "没填 INSTABOX_API_KEY，跳过公网链接。填好后跑：bash $0 public-url"
        fi
        ;;
    *) cmd_help ;;
esac
