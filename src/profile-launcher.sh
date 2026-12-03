#!/bin/sh
set -eu

# Pterodactyl Minecraft Multi-Profile Manager v2.2.2
# One Pterodactyl server + one allocation, many stored Minecraft profiles.

CONTAINER_ROOT="${CONTAINER_ROOT:-/home/container}"
PROFILE_ROOT="${PROFILE_ROOT:-${CONTAINER_ROOT}/servers}"
BACKUP_ROOT="${BACKUP_ROOT:-${CONTAINER_ROOT}/profile-backups}"
JAVA_ROOT="${JAVA_ROOT:-${CONTAINER_ROOT}/.multijava}"
STATE_ROOT="${STATE_ROOT:-${CONTAINER_ROOT}/.multi-profile-state}"

PROFILE="${SERVER_PROFILE:-default}"
GLOBAL_BACKUP_ON_SWITCH="${AUTO_BACKUP_ON_SWITCH:-true}"
GLOBAL_BACKUP_KEEP="${BACKUP_KEEP:-5}"
ACCEPT_EULA_VALUE="${ACCEPT_EULA:-false}"

log()  { printf '%s\n' "[Multi-Profile] $*"; }
warn() { printf '%s\n' "[Multi-Profile] WARNING: $*" >&2; }
die()  { printf '%s\n' "[Multi-Profile] ERROR: $*" >&2; exit 1; }

is_true() {
    case "${1:-false}" in
        1|true|TRUE|yes|YES|on|ON) return 0 ;;
        *) return 1 ;;
    esac
}

valid_profile_name() {
    name="${1:-}"
    [ -n "$name" ] || return 1
    case "$name" in
        .|..|.*|*..*|/*|*/*|*\\*|*[[:space:]]*) return 1 ;;
    esac
    case "$name" in
        *\**|*\?*|*\[*|*\]*) return 1 ;;
    esac
    return 0
}

list_profiles() {
    if [ ! -d "$PROFILE_ROOT" ]; then return 0; fi
    for d in "$PROFILE_ROOT"/*; do
        [ -d "$d" ] || continue
        basename "$d"
    done | sort
}

trim_value() {
    value="$(printf '%s' "$1" | tr -d '\r')"
    case "$value" in
        \"*\") value="${value#\"}"; value="${value%\"}" ;;
        \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    printf '%s' "$value"
}

reset_profile_config() {
    PROFILE_NAME="$PROFILE"
    CFG_SERVER_TYPE="auto"
    CFG_MINECRAFT_VERSION="auto"
    CFG_JAVA_VERSION="auto"
    CFG_LAUNCH_MODE="auto"
    CFG_SERVER_JAR="auto"
    CFG_SERVER_SCRIPT="run.sh"
    CFG_SCRIPT_SHELL=auto
    CFG_JAVA_ARGS=""
    CFG_XMS_MB="128"
    CFG_MEMORY_PERCENT="95"
    CFG_SCRIPT_MEMORY_MODE="manager"
    CFG_BACKUP_ON_SWITCH="$GLOBAL_BACKUP_ON_SWITCH"
    CFG_BACKUP_KEEP="$GLOBAL_BACKUP_KEEP"
    CFG_BACKUP_EXCLUDE_LOGS="true"
}

load_profile_config() {
    dir="$1"
    reset_profile_config
    cfg="$dir/profile.conf"
    if [ ! -f "$cfg" ]; then
        log "No profile.conf found; using automatic detection defaults."
        return 0
    fi
    while IFS= read -r raw || [ -n "$raw" ]; do
        line="$(printf '%s' "$raw" | tr -d '\r')"
        case "$line" in
            ''|\#*) continue ;;
            *=*) ;;
            *) warn "Ignoring malformed profile.conf line: $line"; continue ;;
        esac
        key="${line%%=*}"
        value="${line#*=}"
        value="$(trim_value "$value")"
        case "$key" in
            NAME) PROFILE_NAME="$value" ;;
            SERVER_TYPE) CFG_SERVER_TYPE="$value" ;;
            MINECRAFT_VERSION) CFG_MINECRAFT_VERSION="$value" ;;
            JAVA_VERSION) CFG_JAVA_VERSION="$value" ;;
            LAUNCH_MODE) CFG_LAUNCH_MODE="$value" ;;
            SERVER_JAR) CFG_SERVER_JAR="$value" ;;
            SERVER_SCRIPT_SHELL) CFG_SCRIPT_SHELL="$value" ;;
            SERVER_SCRIPT) CFG_SERVER_SCRIPT="$value" ;;
            JAVA_ARGS) CFG_JAVA_ARGS="$value" ;;
            XMS_MB) CFG_XMS_MB="$value" ;;
            MEMORY_PERCENT) CFG_MEMORY_PERCENT="$value" ;;
            SCRIPT_MEMORY_MODE) CFG_SCRIPT_MEMORY_MODE="$value" ;;
            BACKUP_ON_SWITCH) CFG_BACKUP_ON_SWITCH="$value" ;;
            BACKUP_KEEP) CFG_BACKUP_KEEP="$value" ;;
            BACKUP_EXCLUDE_LOGS) CFG_BACKUP_EXCLUDE_LOGS="$value" ;;
            *) warn "Unknown profile.conf key ignored: $key" ;;
        esac
    done < "$cfg"
}

validate_profile_config() {
    case "$CFG_SCRIPT_MEMORY_MODE" in manager|script) ;; *) die "SCRIPT_MEMORY_MODE must be manager or script." ;; esac
    case "$CFG_SERVER_TYPE" in
        auto|paper|purpur|folia|spigot|vanilla|fabric|quilt|forge|neoforge|mohist|magma|arclight|generic) ;;
        *) die "Invalid SERVER_TYPE '$CFG_SERVER_TYPE' in profile.conf." ;;
    esac
    case "$CFG_JAVA_VERSION" in
        auto|8|11|16|17|21|25) ;;
        *) die "Invalid JAVA_VERSION '$CFG_JAVA_VERSION'. Allowed: auto, 8, 11, 16, 17, 21, 25." ;;
    esac
    case "$CFG_LAUNCH_MODE" in
        auto|jar|script) ;;
        *) die "Invalid LAUNCH_MODE '$CFG_LAUNCH_MODE'. Allowed: auto, jar, script." ;;
    esac
    case "$CFG_MEMORY_PERCENT" in ''|*[!0-9]*) die "MEMORY_PERCENT must be an integer from 10 to 100." ;; esac
    [ "$CFG_MEMORY_PERCENT" -ge 10 ] && [ "$CFG_MEMORY_PERCENT" -le 100 ] || die "MEMORY_PERCENT must be from 10 to 100."
    case "$CFG_XMS_MB" in ''|*[!0-9]*) die "XMS_MB must be a non-negative integer." ;; esac
    case "$CFG_BACKUP_KEEP" in ''|*[!0-9]*) die "BACKUP_KEEP must be an integer." ;; esac
}

write_default_profile_config_if_missing() {
    dir="$1"
    cfg="$dir/profile.conf"
    [ -f "$cfg" ] && return 0
    {
        printf '%s\n' '# Minecraft Multi-Profile configuration'
        printf '%s\n' '# "auto" lets the manager detect what it can.'
        printf 'NAME=%s\n' "$PROFILE"
        cat <<'EOF'
SERVER_TYPE=auto
MINECRAFT_VERSION=auto
JAVA_VERSION=auto
LAUNCH_MODE=auto
SERVER_JAR=auto
SERVER_SCRIPT=run.sh
JAVA_ARGS=
XMS_MB=128
MEMORY_PERCENT=95
SCRIPT_MEMORY_MODE=manager
# Uncomment to override the Startup backup defaults for this profile.
# BACKUP_ON_SWITCH=true
# BACKUP_KEEP=5
BACKUP_EXCLUDE_LOGS=true
EOF
    } > "$cfg"
    log "Created default profile.conf in $(basename "$dir")."
}

set_property() {
    key="$1"
    value="$2"
    file="$3"
    [ -f "$file" ] || : > "$file"
    if grep -qE "^${key}=" "$file" 2>/dev/null; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then printf '\n' >> "$file"; fi
        printf '%s=%s\n' "$key" "$value" >> "$file"
    fi
}

first_match() {
    for pattern in "$@"; do
        for f in $pattern; do
            [ -f "$f" ] || continue
            printf '%s\n' "$f"
            return 0
        done
    done
    return 1
}

count_root_jars() {
    count=0
    for f in ./*.jar; do [ -f "$f" ] || continue; count=$((count + 1)); done
    printf '%s\n' "$count"
}

detect_server_type_from_logs() {
    [ -f logs/latest.log ] || return 1
    if grep -qiE 'Loading Paper |This server is running Paper|Paper version ' logs/latest.log 2>/dev/null; then printf '%s\n' "paper"; return 0; fi
    if grep -qiE 'Loading Purpur |This server is running Purpur|Purpur version ' logs/latest.log 2>/dev/null; then printf '%s\n' "purpur"; return 0; fi
    if grep -qiE 'Loading Folia |This server is running Folia|Folia version ' logs/latest.log 2>/dev/null; then printf '%s\n' "folia"; return 0; fi
    if grep -qiE 'This server is running CraftBukkit|This server is running Spigot|Spigot version ' logs/latest.log 2>/dev/null; then printf '%s\n' "spigot"; return 0; fi
    if grep -qiE 'Fabric Loader|fabricloader' logs/latest.log 2>/dev/null; then printf '%s\n' "fabric"; return 0; fi
    return 1
}

detect_server_type() {
    if [ "$CFG_SERVER_TYPE" != "auto" ]; then DETECTED_SERVER_TYPE="$CFG_SERVER_TYPE"; return 0; fi
    if [ "$CFG_SERVER_JAR" = auto ] && [ "$CFG_LAUNCH_MODE" != script ]; then
        count=0
        for candidate in ./paper*.jar ./purpur*.jar ./folia*.jar ./spigot*.jar ./craftbukkit*.jar ./fabric-server*.jar ./quilt-server*.jar ./mohist*.jar ./magma*.jar ./arclight*.jar ./forge-*.jar ./neoforge-*.jar ./minecraft_server*.jar ./minecraft-server*.jar ./server.jar; do
            [ -f "$candidate" ] || continue
            count=$((count + 1))
        done
        [ "$count" -le 1 ] || die "Multiple possible server jars. Set SERVER_JAR and SERVER_TYPE in profile.conf."
    fi
    if [ -f "${CFG_SERVER_SCRIPT:-run.sh}" ]; then
        if [ -d libraries/net/neoforged/neoforge ]; then DETECTED_SERVER_TYPE="neoforge"; return 0; fi
        if [ -d libraries/net/minecraftforge/forge ]; then DETECTED_SERVER_TYPE="forge"; return 0; fi
    fi
    if first_match "./fabric-server-launch.jar" "./fabric-server-mc*.jar" "./fabric-server*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="fabric"; return 0; fi
    if first_match "./quilt-server-launch.jar" "./quilt-server*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="quilt"; return 0; fi
    if first_match "./purpur*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="purpur"; return 0; fi
    if first_match "./folia*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="folia"; return 0; fi
    if first_match "./paper*.jar" "./paperclip*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="paper"; return 0; fi
    if first_match "./spigot*.jar" "./craftbukkit*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="spigot"; return 0; fi
    if first_match "./mohist*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="mohist"; return 0; fi
    if first_match "./magma*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="magma"; return 0; fi
    if first_match "./arclight*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="arclight"; return 0; fi
    if [ -d libraries/net/minecraftforge/forge ] || first_match "./forge-*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="forge"; return 0; fi
    if [ -d libraries/net/neoforged/neoforge ] || first_match "./neoforge-*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="neoforge"; return 0; fi
    if first_match "./minecraft_server*.jar" "./minecraft-server*.jar" >/dev/null 2>&1; then DETECTED_SERVER_TYPE="vanilla"; return 0; fi
    log_type="$(detect_server_type_from_logs || true)"
    if [ -n "$log_type" ]; then DETECTED_SERVER_TYPE="$log_type"; return 0; fi
    if [ -f ./server.jar ]; then DETECTED_SERVER_TYPE="generic"; return 0; fi
    jars="$(count_root_jars)"
    if [ "$jars" -eq 1 ]; then DETECTED_SERVER_TYPE="generic"; return 0; fi
    die "Could not safely detect a runnable server type. Add SERVER_TYPE and SERVER_JAR/SERVER_SCRIPT to profile.conf."
}

select_server_jar() {
    if [ "$CFG_SERVER_JAR" != "auto" ]; then [ -f "$CFG_SERVER_JAR" ] || die "Configured SERVER_JAR not found: $CFG_SERVER_JAR"; DETECTED_SERVER_JAR="$CFG_SERVER_JAR"; return 0; fi
    case "$DETECTED_SERVER_TYPE" in
        paper) patterns="./paper*.jar ./paperclip*.jar" ;; purpur) patterns="./purpur*.jar" ;; folia) patterns="./folia*.jar" ;;
        spigot) patterns="./spigot*.jar ./craftbukkit*.jar" ;; fabric) patterns="./fabric-server-launch.jar ./fabric-server-mc*.jar ./fabric-server*.jar" ;;
        quilt) patterns="./quilt-server-launch.jar ./quilt-server*.jar" ;; forge) patterns="./forge-*.jar" ;; neoforge) patterns="./neoforge-*.jar" ;;
        mohist) patterns="./mohist*.jar" ;; magma) patterns="./magma*.jar" ;; arclight) patterns="./arclight*.jar" ;;
        vanilla) patterns="./minecraft_server*.jar ./minecraft-server*.jar ./server.jar" ;; generic) patterns="./server.jar" ;; *) patterns="" ;;
    esac
    candidates=""; count=0
    for pattern in $patterns; do
        for f in $pattern; do
            [ -f "$f" ] || continue
            if printf '%s' "$candidates" | grep -Fqx -- "$f"; then continue; fi
            candidates="${candidates}${f}
"; count=$((count + 1))
        done
    done
    if [ "$count" -eq 0 ]; then
        root_count="$(count_root_jars)"
        if [ "$root_count" -eq 1 ]; then for f in ./*.jar; do [ -f "$f" ] || continue; DETECTED_SERVER_JAR="${f#./}"; return 0; done; fi
        die "No runnable server jar was found. Set SERVER_JAR in profile.conf."
    fi
    if [ "$count" -gt 1 ]; then
        warn "Multiple possible server jars were found:"
        printf '%s' "$candidates" | sed '/^$/d' | sed 's/^/[Multi-Profile]   - /' >&2
        die "Refusing to guess. Set SERVER_JAR=<filename> in profile.conf."
    fi
    DETECTED_SERVER_JAR="$(printf '%s' "$candidates" | sed '/^$/d' | head -n 1)"
    DETECTED_SERVER_JAR="${DETECTED_SERVER_JAR#./}"
}

detect_launch_mode() {
    if [ "$CFG_LAUNCH_MODE" != "auto" ]; then DETECTED_LAUNCH_MODE="$CFG_LAUNCH_MODE"; else
        case "$DETECTED_SERVER_TYPE" in forge|neoforge) if [ -f "$CFG_SERVER_SCRIPT" ]; then DETECTED_LAUNCH_MODE="script"; else DETECTED_LAUNCH_MODE="jar"; fi ;; *) DETECTED_LAUNCH_MODE="jar" ;; esac
    fi
    if [ "$DETECTED_LAUNCH_MODE" = "script" ]; then [ -f "$CFG_SERVER_SCRIPT" ] || die "Startup script not found: $CFG_SERVER_SCRIPT"; DETECTED_SERVER_JAR=""; else select_server_jar; fi
}

extract_version_from_text() {
    text="$1"
    printf '%s\n' "$text" | grep -Eo '(^|[^0-9])((2[6-9]|[3-9][0-9])\.[0-9]+(\.[0-9]+)?|1\.[0-9]+(\.[0-9]+)?)([^0-9]|$)' | sed -E 's/^[^0-9]*//; s/[^0-9.].*$//' | head -n 1 || true
}

detect_version_from_logs() {
    [ -f logs/latest.log ] || return 1
    v="$(grep -Eo 'for Minecraft [0-9]+(\.[0-9]+){1,2}' logs/latest.log 2>/dev/null | tail -n 1 | awk '{print $NF}' || true)"; [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    v="$(grep -Eo '\(MC: [0-9]+(\.[0-9]+){1,2}\)' logs/latest.log 2>/dev/null | tail -n 1 | sed 's/(MC: //;s/)//' || true)"; [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    v="$(grep -Eo 'Starting minecraft server version [0-9]+(\.[0-9]+){1,2}' logs/latest.log 2>/dev/null | tail -n 1 | awk '{print $NF}' || true)"; [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    v="$(grep -Eo 'Loading Minecraft [0-9]+(\.[0-9]+){1,2}' logs/latest.log 2>/dev/null | tail -n 1 | awk '{print $NF}' || true)"; [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    return 1
}

unique_version() {
    unique="$(printf '%s\n' "$1" | sed '/^$/d' | sort -u)"
    [ -n "$unique" ] || return 1
    count="$(printf '%s\n' "$unique" | wc -l | tr -d '[:space:]')"
    [ "$count" -le 1 ] || return 2
    printf '%s\n' "$unique"
}

detect_version_from_versions_dir() {
    [ -d versions ] || return 1
    candidates=""
    for entry in versions/*; do
        [ -e "$entry" ] || continue
        base="$(basename "$entry")"; v="$(extract_version_from_text "$base")"
        [ -n "$v" ] || continue
        candidates="$candidates$v
"
    done
    unique_version "$candidates"
}

detect_version_from_libraries() {
    candidates=""
    for d in libraries/net/minecraftforge/forge/* libraries/net/fabricmc/intermediary/*; do
        [ -d "$d" ] || continue
        base="$(basename "$d")"; v="$(extract_version_from_text "$base")"
        [ -n "$v" ] || continue
        candidates="$candidates$v
"
    done
    for d in libraries/net/neoforged/neoforge/*; do
        [ -d "$d" ] || continue
        base="$(basename "$d")"; major="$(printf '%s' "$base" | cut -d. -f1)"; minor="$(printf '%s' "$base" | cut -d. -f2)"
        case "$major:$minor" in *[!0-9:]*|:*|*:) continue ;; esac
        v=""
        if [ "$major" -ge 26 ]; then v="$major.$minor"; elif [ "$major" -ge 20 ]; then v="1.$major.$minor"; fi
        [ -n "$v" ] || continue
        candidates="$candidates$v
"
    done
    unique_version "$candidates"
}

read_jar_version_json() (
    archive="$1"
    if command -v unzip >/dev/null 2>&1; then
        unzip -p "$archive" version.json 2>/dev/null | head -c 8192
    elif command -v jar >/dev/null 2>&1; then
        archive="$(cd "$(dirname "$archive")" && pwd)/$(basename "$archive")"
        meta_tmp="$(mktemp -d "${TMPDIR:-/tmp}/multi-profile-meta.XXXXXX")" || return 1
        trap 'rm -rf "$meta_tmp"' EXIT
        trap 'exit 1' HUP INT TERM
        cd "$meta_tmp" || return 1
        jar xf "$archive" version.json >/dev/null 2>&1 || return 1
        [ -f version.json ] && head -c 8192 version.json
    else
        warn "JAR metadata unavailable: neither unzip nor JDK jar is installed. Set MINECRAFT_VERSION explicitly if logs or caches are stale."
        return 1
    fi
)

detect_version_from_jar_metadata() {
    jar="$1"
    [ -n "$jar" ] && [ -f "$jar" ] || return 1
    content="$(read_jar_version_json "$jar" || true)"
    [ -n "$content" ] || return 1
    v="$(printf '%s' "$content" | grep -Eo '"id"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    v="$(extract_version_from_text "$v")"
    [ -n "$v" ] && { printf '%s\n' "$v"; return 0; }
    return 1
}

detect_minecraft_version() {
    if [ "$CFG_MINECRAFT_VERSION" != "auto" ] && [ -n "$CFG_MINECRAFT_VERSION" ]; then DETECTED_MINECRAFT_VERSION="$CFG_MINECRAFT_VERSION"; return 0; fi
    v=""
    # The selected artifact is stronger evidence than logs or leftover caches.
    if [ -n "$DETECTED_SERVER_JAR" ]; then
        v="$(detect_version_from_jar_metadata "$DETECTED_SERVER_JAR" || true)"
        [ -n "$v" ] || v="$(extract_version_from_text "$DETECTED_SERVER_JAR")"
    fi
    if [ -z "$v" ] && [ "$DETECTED_LAUNCH_MODE" = script ]; then
        refs="$(sed -nE 's@.*libraries/net/minecraftforge/forge/([0-9.]+)-[^/ ]+/unix_args\.txt.*@\1@p' "$CFG_SERVER_SCRIPT")"
        if [ -n "$refs" ]; then
            v="$(unique_version "$refs")" || die "Multiple script Minecraft versions. Set MINECRAFT_VERSION."
        elif v="$(detect_version_from_libraries)"; then :; else
            [ "$?" -ne 2 ] || die "Multiple library Minecraft versions. Set MINECRAFT_VERSION."
        fi
    fi
    [ -n "$v" ] || v="$(detect_version_from_logs || true)"
    if [ -z "$v" ]; then
        if v="$(detect_version_from_versions_dir)"; then :; else
            status=$?
            [ "$status" -ne 2 ] || die "Multiple cached Minecraft versions are ambiguous. Set MINECRAFT_VERSION in profile.conf."
        fi
    fi
    if [ -z "$v" ]; then
        if v="$(detect_version_from_libraries)"; then :; else
            status=$?
            [ "$status" -ne 2 ] || die "Multiple library Minecraft versions are ambiguous. Set MINECRAFT_VERSION in profile.conf."
        fi
    fi
    if [ -z "$v" ]; then DETECTED_MINECRAFT_VERSION="unknown"; else DETECTED_MINECRAFT_VERSION="$v"; fi
}

java_for_minecraft_version() {
    version="$1"; stype="$2"
    case "$version" in 2[6-9].*|[3-9][0-9].*) printf '25\n'; return 0 ;; 1.*) ;; *) return 1 ;; esac
    minor="$(printf '%s' "$version" | cut -d. -f2)"; patch="$(printf '%s' "$version" | cut -d. -f3)"; [ -n "$patch" ] || patch=0
    case "$minor:$patch" in *[!0-9:]*|:*) return 1 ;; esac
    case "$stype" in
        paper|purpur|folia)
            if [ "$minor" -le 11 ]; then printf '8\n'; elif [ "$minor" -le 15 ]; then printf '11\n'; elif [ "$minor" -eq 16 ] && [ "$patch" -le 4 ]; then printf '11\n'; elif [ "$minor" -eq 16 ]; then printf '16\n'; elif [ "$minor" -le 19 ]; then printf '17\n'; else printf '21\n'; fi
            return 0 ;;
    esac
    if [ "$minor" -le 16 ]; then printf '8\n'; elif [ "$minor" -eq 17 ]; then printf '16\n'; elif [ "$minor" -le 19 ]; then printf '17\n'; elif [ "$minor" -eq 20 ]; then if [ "$patch" -ge 5 ]; then printf '21\n'; else printf '17\n'; fi; else printf '21\n'; fi
}

select_java_version() {
    if [ "$CFG_JAVA_VERSION" != "auto" ]; then SELECTED_JAVA_VERSION="$CFG_JAVA_VERSION"; return 0; fi
    if [ "$DETECTED_MINECRAFT_VERSION" = "unknown" ]; then die "Minecraft version could not be detected, so Java cannot be selected safely. Set MINECRAFT_VERSION or JAVA_VERSION in profile.conf."; fi
    SELECTED_JAVA_VERSION="$(java_for_minecraft_version "$DETECTED_MINECRAFT_VERSION" "$DETECTED_SERVER_TYPE" || true)"
    [ -n "$SELECTED_JAVA_VERSION" ] || die "No automatic Java rule for Minecraft '$DETECTED_MINECRAFT_VERSION'. Set JAVA_VERSION in profile.conf."
}

detect_arch() {
    case "$(uname -m)" in x86_64|amd64) printf 'x64\n' ;; aarch64|arm64) printf 'aarch64\n' ;; armv7l|armv7) printf 'arm\n' ;; *) die "Unsupported CPU architecture for automatic Java download: $(uname -m)" ;; esac
}

ensure_java() {
    version="$1"; target="${JAVA_ROOT}/temurin-${version}"
    if [ -x "${target}/bin/java" ]; then JAVA_BIN="${target}/bin/java"; JAVA_HOME_SELECTED="$target"; return 0; fi
    if command -v java >/dev/null 2>&1; then
        current="$(java -version 2>&1 | sed -nE 's/^(openjdk|java) version "(1\.)?([0-9]+).*/\3/p' | head -n 1)"
        if [ "$current" = "$version" ]; then JAVA_BIN="$(command -v java)"; JAVA_HOME_SELECTED="$(dirname "$(dirname "$JAVA_BIN")")"; return 0; fi
    fi
    command -v curl >/dev/null 2>&1 || die "curl is required to download Java automatically."
    command -v tar >/dev/null 2>&1 || die "tar is required to install Java automatically."
    arch="$(detect_arch)"; api="https://api.adoptium.net/v3/binary/latest/${version}/ga/linux/${arch}/jre/hotspot/normal/eclipse"
    mkdir -p "$JAVA_ROOT"
    tmp="${JAVA_ROOT}/.install-java-${version}-$$"; archive="${tmp}.tar.gz"
    rm -rf "$tmp" "$archive"; mkdir -p "$tmp"
    log "Java ${version} is not cached. Downloading Eclipse Temurin JRE (${arch})..."
    if ! curl --fail --location --retry 3 --connect-timeout 20 -A "Pterodactyl-Multi-Profile/2.2.2 (local-server-manager)" -o "$archive" "$api"; then rm -rf "$tmp" "$archive"; die "Failed to download Java ${version} from Adoptium."; fi
    if ! tar -xzf "$archive" -C "$tmp"; then rm -rf "$tmp" "$archive"; die "Failed to extract Java ${version}."; fi
    found="$(find "$tmp" -type f -path '*/bin/java' | head -n 1 || true)"
    [ -n "$found" ] || { rm -rf "$tmp" "$archive"; die "Downloaded Java archive did not contain bin/java."; }
    home="$(dirname "$(dirname "$found")")"
    rm -rf "$target"; mv "$home" "$target"; rm -rf "$tmp" "$archive"
    [ -x "${target}/bin/java" ] || die "Java ${version} installation finished but bin/java is missing."
    JAVA_BIN="${target}/bin/java"; JAVA_HOME_SELECTED="$target"
}

backup_profile() {
    profile="$1"; reason="${2:-manual}"
    valid_profile_name "$profile" || { warn "Skipping backup for invalid profile name '$profile'."; return 0; }
    src="${PROFILE_ROOT}/${profile}"
    [ -d "$src" ] || { warn "Skipping backup; profile no longer exists: $profile"; return 0; }
    keep="$GLOBAL_BACKUP_KEEP"; enabled="$GLOBAL_BACKUP_ON_SWITCH"; exclude_logs="true"; cfg="$src/profile.conf"
    if [ -f "$cfg" ]; then
        while IFS= read -r raw || [ -n "$raw" ]; do
            line="$(printf '%s' "$raw" | tr -d '\r')"
            case "$line" in BACKUP_ON_SWITCH=*) enabled="$(trim_value "${line#*=}")" ;; BACKUP_KEEP=*) keep="$(trim_value "${line#*=}")" ;; BACKUP_EXCLUDE_LOGS=*) exclude_logs="$(trim_value "${line#*=}")" ;; esac
        done < "$cfg"
    fi
    is_true "$enabled" || { log "Backup-on-switch disabled for '$profile'."; return 0; }
    case "$keep" in ''|*[!0-9]*) keep=5 ;; esac
    dest="${BACKUP_ROOT}/${profile}"; mkdir -p "$dest"
    stamp="$(date '+%Y%m%d-%H%M%S')-$$"; out="${dest}/${profile}-${stamp}-${reason}.tar.gz"
    tmp_backup="$(mktemp "$dest/.switch.XXXXXXXX")"
    out="${out%.tar.gz}-${tmp_backup##*.}.tar.gz"
    log "Backing up previous profile '$profile' -> $out"
    if is_true "$exclude_logs"; then
        if ! tar -czf "$tmp_backup" -C "$src" --exclude='./logs' --exclude='./cache' --exclude='./crash-reports' .; then rm -f "$tmp_backup"; die "Profile backup failed for '$profile'. Refusing to start the next profile."; fi
    else
        if ! tar -czf "$tmp_backup" -C "$src" .; then rm -f "$tmp_backup"; die "Profile backup failed for '$profile'. Refusing to start the next profile."; fi
    fi
    mv "$tmp_backup" "$out"
    if [ "$keep" -eq 0 ]; then return 0; fi
    idx=0
    (cd "$dest" && ls -1t -- "$profile"-????????-??????-*-switch*.tar.gz 2>/dev/null) |
        while IFS= read -r f; do
            suffix="${f#"$profile"-}"
            printf '%s\n' "$suffix" | grep -Eq '^[0-9]{8}-[0-9]{6}-[0-9]+-switch(-[[:alnum:]]{8})?\.tar\.gz$' || continue
            idx=$((idx + 1))
            if [ "$idx" -gt "$keep" ]; then rm -f "$dest/$f"; fi
        done
}

handle_profile_switch_backup() {
    mkdir -p "$STATE_ROOT"
    state_file="${STATE_ROOT}/last_profile"; previous=""
    [ -f "$state_file" ] && previous="$(cat "$state_file" 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$previous" ] && [ "$previous" != "$PROFILE" ]; then log "Profile switch detected: $previous -> $PROFILE"; if [ "$(cat "$STATE_ROOT/backed_up" 2>/dev/null || true)" != "$previous" ]; then
        backup_profile "$previous" "switch"
        printf '%s\n' "$previous" > "$STATE_ROOT/backed_up"
    fi; fi
}

launch_and_track() {
    printf '%s\n' "$PROFILE" > "$STATE_ROOT/last_attempt"
    # Keep the server as PID 1 and preserve console stdin. Observe the same
    # readiness message as the Egg, then pass the remaining output through.
    export STATE_ROOT PROFILE
    exec bash -c 'exec "$@" > >(while IFS= read -r line || [[ -n $line ]]; do
        printf "%s\n" "$line"
        if [[ $line == *"Done ("* && $line == *"For help"* ]]; then
            printf "%s\n" "$PROFILE" > "$STATE_ROOT/ready.tmp" &&
                mv "$STATE_ROOT/ready.tmp" "$STATE_ROOT/last_profile" &&
                rm -f "$STATE_ROOT/backed_up"
            exec cat
        fi
    done) 2>&1' launcher "$@"
}

normalize_script_java_args() {
    # HotSpot recognizes quotes but treats backslashes literally; do not use shell escaping.
    printf '%s\n' "$CFG_JAVA_ARGS" | awk '
        function fail(message) { print message > "/dev/stderr"; bad=1; exit 1 }
        function emit(raw, plain, first, last) {
            if (raw == "") return
            plain=raw; first=substr(raw,1,1); last=substr(raw,length(raw),1)
            if ((first == "\"" || first == "\047") && last == first) plain=substr(raw,2,length(raw)-2)
            if (pending != "") {
                if (plain == "" || plain ~ /^-/) fail("JAVA_ARGS: missing value for " pending)
                output=output separator pending "=" raw; separator=" "; pending=""; return
            }
            if (plain ~ /^@/ || plain ~ /^(-cp|-classpath|--class-path|-p|--module-path|--upgrade-module-path|-m|--module|-jar|--source)(=|$)/)
                fail("JAVA_ARGS contains a launcher-only token: " plain ". Move classpath, launch targets and @argfiles into SERVER_SCRIPT.")
            if (plain ~ /^(--add-opens|--add-exports|--add-reads|--add-modules|--limit-modules|--enable-native-access)$/) { pending=plain; return }
            output=output separator raw; separator=" "
        }
        {
            for (i=1;i<=length($0);i++) {
                c=substr($0,i,1)
                if (quoted != "") { word=word c; if (c == quoted) quoted=""; continue }
                if (c == "\"" || c == "\047") { quoted=c; word=word c; continue }
                if (c ~ /[[:space:]]/) { emit(word); word=""; continue }
                word=word c
            }
            if (quoted != "") fail("JAVA_ARGS contains an unfinished quote.")
            emit(word); word=""
        }
        END {
            if (bad) exit 1
            if (pending != "") fail("JAVA_ARGS: missing value for " pending)
            print output
        }'
}

valid_profile_name "$PROFILE" || { printf '%s\n' "[Multi-Profile] Invalid SERVER_PROFILE '$PROFILE'." >&2; printf '%s\n' "[Multi-Profile] Allowed: Unicode letters/numbers (including Korean), dot, underscore, hyphen. No paths or spaces." >&2; exit 1; }
PROFILE_DIR="${PROFILE_ROOT}/${PROFILE}"
if [ ! -d "$PROFILE_DIR" ]; then printf '%s\n' "[Multi-Profile] ERROR: Profile '$PROFILE' does not exist." >&2; printf '%s\n' "[Multi-Profile] Available profiles:" >&2; list_profiles | sed 's/^/[Multi-Profile]   - /' >&2; exit 1; fi
load_profile_config "$PROFILE_DIR"
if [ "$PROFILE_NAME" = "Unnamed Profile" ] || [ -z "$PROFILE_NAME" ]; then PROFILE_NAME="$PROFILE"; fi
validate_profile_config
cd "$PROFILE_DIR"
detect_server_type
detect_launch_mode
SCRIPT_JAVA_ARGS=""
if [ "$DETECTED_LAUNCH_MODE" = "script" ]; then
    case "$CFG_SCRIPT_SHELL" in
        auto) case "$(head -n 1 "$CFG_SERVER_SCRIPT" | tr -d '\r')" in
            '#!/bin/bash'|'#!/usr/bin/bash'|'#!/usr/bin/env bash') CFG_SCRIPT_SHELL=bash ;;
            *) CFG_SCRIPT_SHELL=sh ;;
        esac ;;
        bash|sh) ;;
        *) die "SERVER_SCRIPT_SHELL must be auto, sh or bash." ;;
    esac
    command -v "$CFG_SCRIPT_SHELL" >/dev/null || die "Missing script interpreter: $CFG_SCRIPT_SHELL"
    SCRIPT_JAVA_ARGS="$(normalize_script_java_args)" || die "Invalid JAVA_ARGS for script mode. Use JVM options here; keep launcher-only options in SERVER_SCRIPT."
fi
jar_args=""
if [ "$DETECTED_LAUNCH_MODE" = jar ]; then
    jar_args="$(printf '%s\n' "$CFG_JAVA_ARGS" | awk '{
        for (i=1;i<=length($0);i++) {
            c=substr($0,i,1)
            if (q!="") { if (c==q) q=""; else arg=arg c; continue }
            if (c=="\"" || c=="\047") { q=c; continue }
            if (c ~ /[[:space:]]/) { if (length(arg)) print arg; arg=""; continue }
            arg=arg c
        }
        if (q!="") exit 1
        if (length(arg)) print arg
    }')" || die "Unfinished quote in JAVA_ARGS."
fi
detect_minecraft_version
select_java_version
server_mem="${SERVER_MEMORY:-0}"
case "$server_mem" in ''|*[!0-9]*) server_mem=0 ;; esac
effective_xms_mb="$CFG_XMS_MB"; jvm_xmx_arg=""
if [ "$server_mem" -gt 0 ]; then xmx_mb=$((server_mem * CFG_MEMORY_PERCENT / 100)); [ "$xmx_mb" -ge 64 ] || xmx_mb=64; if [ "$effective_xms_mb" -gt "$xmx_mb" ]; then effective_xms_mb="$xmx_mb"; fi; jvm_xmx_arg="-Xmx${xmx_mb}M"; memory_summary="Xms=${effective_xms_mb}M / Xmx=${xmx_mb}M (${CFG_MEMORY_PERCENT}% of ${server_mem}M allocation)"; else memory_summary="Xms=${effective_xms_mb}M / Xmx=JVM auto (Pterodactyl memory limit: Unlimited)"; fi
printf '%s\n' "============================================================"
log "Manager version  : 2.2.2"
log "Profile          : $PROFILE (${PROFILE_NAME})"
log "Server type      : $DETECTED_SERVER_TYPE"
log "Minecraft version: $DETECTED_MINECRAFT_VERSION"
log "Java             : $SELECTED_JAVA_VERSION"
log "Launch mode      : $DETECTED_LAUNCH_MODE"
if [ "$DETECTED_LAUNCH_MODE" = "jar" ]; then log "Server jar       : $DETECTED_SERVER_JAR"; else log "Server script    : $CFG_SERVER_SCRIPT"; fi
log "Primary port     : ${SERVER_PORT}"
if [ "$DETECTED_LAUNCH_MODE" = "script" ] && [ "$CFG_SCRIPT_MEMORY_MODE" = "script" ]; then
    log "Memory           : controlled by SERVER_SCRIPT/user_jvm_args.txt (SCRIPT_MEMORY_MODE=script)"
else
    log "Memory           : ${memory_summary}"
fi
printf '%s\n' "============================================================"
if is_true "${MULTI_DRY_RUN:-false}"; then log "Dry-run enabled; no files changed, backups created, Java downloaded or server executed."; exit 0; fi
command -v bash >/dev/null || die "The Java yolk must provide bash for startup tracking."
write_default_profile_config_if_missing "$PROFILE_DIR"
handle_profile_switch_backup
set_property "server-ip" "0.0.0.0" "server.properties"
set_property "server-port" "${SERVER_PORT}" "server.properties"
set_property "query.port" "${SERVER_PORT}" "server.properties"
if is_true "$ACCEPT_EULA_VALUE"; then printf 'eula=true\n' > eula.txt; fi
ensure_java "$SELECTED_JAVA_VERSION"
export JAVA_HOME="$JAVA_HOME_SELECTED"
export PATH="${JAVA_HOME_SELECTED}/bin:${PATH}"
log "Using Java binary: $JAVA_BIN"
"$JAVA_BIN" -version
if [ "$DETECTED_LAUNCH_MODE" = "script" ]; then
    # HotSpot reads _JAVA_OPTIONS after script/argfile options, including Java 8.
    # Preserve unrelated inherited options; manager profile options take precedence.
    script_options="$SCRIPT_JAVA_ARGS"
    if [ "$CFG_SCRIPT_MEMORY_MODE" = "manager" ]; then
        script_options="-Xms${effective_xms_mb}M${jvm_xmx_arg:+ ${jvm_xmx_arg}}${SCRIPT_JAVA_ARGS:+ ${SCRIPT_JAVA_ARGS}}"
    fi
    if [ -n "$script_options" ]; then
        export _JAVA_OPTIONS="${_JAVA_OPTIONS:+${_JAVA_OPTIONS} }$script_options"
        log "Script JVM settings are supplied through _JAVA_OPTIONS."
    fi
    launch_and_track "$CFG_SCRIPT_SHELL" "./$CFG_SERVER_SCRIPT" nogui
fi
set -- "-Xms${effective_xms_mb}M"
[ -z "$jvm_xmx_arg" ] || set -- "$@" "$jvm_xmx_arg"
if [ -n "$jar_args" ]; then
    while IFS= read -r arg; do set -- "$@" "$arg"; done <<ARGS
$jar_args
ARGS
fi
launch_and_track "$JAVA_BIN" "$@" -Dterminal.jline=false -Dterminal.ansi=true -jar "$DETECTED_SERVER_JAR" nogui
