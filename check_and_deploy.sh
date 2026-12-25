#!/usr/bin/env bash
# Coolify image auto-update checker.
# - Kiểm tra digest ảnh bằng `docker buildx imagetools` (có sẵn trên runner, không cần tải binary).
# - Hỗ trợ nhiều Coolify host trong 1 config.
# - Chỉ deploy các app/service đang chạy bình thường (bỏ qua app chưa deploy / đang lỗi).
# - State lưu trong GitHub Actions cache (.state/state.json), KHÔNG commit vào repo.
# - Log mặc định ngắn gọn; đặt DEBUG=1 để xem chi tiết. DRY_RUN=1 để chỉ in kế hoạch.
set -euo pipefail

DEBUG="${DEBUG:-0}"
DRY_RUN="${DRY_RUN:-0}"
RATE_LIMIT_SLEEP="${RATE_LIMIT_SLEEP:-60}"
BASE_DIR="$(pwd)"
CONFIG_FILE="${CONFIG_FILE:-config.json}"
STATE_DIR="${STATE_DIR:-$BASE_DIR/.state}"
STATE_FILE="$STATE_DIR/state.json"
CHANGED_MARKER="$BASE_DIR/.state-changed"
DOCKER_CFG_DIR="${DOCKER_CFG_DIR:-${RUNNER_TEMP:-/tmp}/cui-docker-config}"
export DOCKER_CONFIG="$DOCKER_CFG_DIR"

log()  { printf '%s\n' "$*"; }
dbg()  { [ "$DEBUG" = "1" ] && printf '[debug] %s\n' "$*" || true; }
warn() { printf 'warn: %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
add_mask() { [ -n "${1:-}" ] && echo "::add-mask::$1" || true; }
short_digest() { local d="${1:-}"; d="${d#sha256:}"; printf '%s' "${d:0:12}"; }

# Bộ đếm cho summary cuối
CHECKED=0; UPDATED=0; FAILED=0; SKIPPED=0; BASELINED=0; NO_DIGEST=0; HOSTS_OK=0

TMP_FILES=""
cleanup() {
    for t in $TMP_FILES; do rm -f "$t"; done
    rm -rf "$DOCKER_CFG_DIR"
}
trap cleanup EXIT

rm -f "$CHANGED_MARKER"
mkdir -p "$STATE_DIR" "$DOCKER_CFG_DIR"

# ---------- 1. Lấy config ----------
if [ -n "${CONFIG_URL:-}" ] && [ -n "${MY_CONFIG_PAT:-}" ]; then
    tmp_cfg=$(mktemp); TMP_FILES="$TMP_FILES $tmp_cfg"
    if curl -fsSL --max-time 60 -o "$tmp_cfg" -H "Authorization: token $MY_CONFIG_PAT" "$CONFIG_URL"; then
        CONFIG_FILE="$tmp_cfg"
    else
        die "không tải được config từ CONFIG_URL"
    fi
fi
[ -s "$CONFIG_FILE" ] || die "không tìm thấy config ($CONFIG_FILE). Đặt CONFIG_URL + MY_CONFIG_PAT hoặc để sẵn config.json"
jq -e 'type == "object"' "$CONFIG_FILE" > /dev/null 2>&1 || die "config không phải JSON hợp lệ"

add_mask "${COOLIFY_TOKEN:-}"

# ---------- 2. State ----------
STATE_CHANGED=0
if [ -s "$STATE_FILE" ] && jq -e 'type == "object"' "$STATE_FILE" > /dev/null 2>&1; then
    dbg "state loaded"
else
    [ -e "$STATE_FILE" ] && warn "state hỏng/trống, ghi lại từ đầu"
    printf '{"version":2,"hosts":{}}\n' > "$STATE_FILE"
fi

# baseline = ghi nhận digest hiện tại cho resource chưa có trong state, không deploy
# deploy   = resource chưa có trong state thì deploy luôn
MISSING_POLICY=$(jq -r '.missing_policy // "baseline"' "$CONFIG_FILE" 2>/dev/null || true)
case "$MISSING_POLICY" in baseline|deploy) ;; *) MISSING_POLICY="baseline" ;; esac

state_get_app() { jq -r --arg h "$1" --arg u "$2" '.hosts[$h].app[$u] // empty' "$STATE_FILE"; }
state_get_git() { jq -r --arg h "$1" --arg u "$2" '.hosts[$h].git[$u] // empty' "$STATE_FILE"; }
state_get_svc() { jq -r --arg h "$1" --arg u "$2" --arg i "$3" '.hosts[$h].svc[$u][$i] // empty' "$STATE_FILE"; }

state_set_app() {
    local tmp; tmp=$(mktemp); TMP_FILES="$TMP_FILES $tmp"
    jq --arg h "$1" --arg u "$2" --arg d "$3" \
        '.version = 2 | .hosts //= {} | .hosts[$h] //= {} | .hosts[$h].app //= {} | .hosts[$h].app[$u] = $d' \
        "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
    STATE_CHANGED=1
}
state_set_git() {
    local tmp; tmp=$(mktemp); TMP_FILES="$TMP_FILES $tmp"
    jq --arg h "$1" --arg u "$2" --arg s "$3" \
        '.version = 2 | .hosts //= {} | .hosts[$h] //= {} | .hosts[$h].git //= {} | .hosts[$h].git[$u] = $s' \
        "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
    STATE_CHANGED=1
}
state_set_svc() {
    local tmp; tmp=$(mktemp); TMP_FILES="$TMP_FILES $tmp"
    jq --arg h "$1" --arg u "$2" --arg i "$3" --arg d "$4" \
        '.version = 2 | .hosts //= {} | .hosts[$h] //= {} | .hosts[$h].svc //= {} | .hosts[$h].svc[$u] //= {} | .hosts[$h].svc[$u][$i] = $d' \
        "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
    STATE_CHANGED=1
}

# ---------- 3. Registry login + digest ----------
# docker login một lần, dùng chung DOCKER_CONFIG riêng (bị xoá khi job kết thúc)
while IFS= read -r reg; do
    [ -n "$reg" ] || continue
    server=$(jq -r '.server // empty' <<< "$reg")
    user=$(jq -r '.user // empty' <<< "$reg")
    pass=$(jq -r '.pass // empty' <<< "$reg")
    [ -n "$server" ] || continue
    add_mask "$pass"
    login_host="$server"
    case "$server" in
        index.docker.io|registry-1.docker.io|docker.io) login_host="docker.io" ;;
    esac
    if [ -n "$user" ]; then
        if printf '%s' "$pass" | timeout 30 docker login "$login_host" -u "$user" --password-stdin > /dev/null 2>&1; then
            dbg "registry login ok: $server"
        else
            warn "registry login thất bại: $server"
        fi
    fi
done < <(jq -c '.registries[]?' "$CONFIG_FILE" 2>/dev/null || true)

# Trả về sha256:... của digest (index digest với image multi-arch), rỗng nếu lỗi
image_digest() {
    local ref="$1" d raw
    d=$(timeout 45 docker buildx imagetools inspect --format '{{json .Manifest}}' "$ref" 2>/dev/null \
        | jq -r '.digest // empty' 2>/dev/null || true)
    case "$d" in sha256:*) printf '%s' "$d"; return 0 ;; esac
    # fallback: băm raw manifest
    raw="$DOCKER_CFG_DIR/raw.$$"
    if timeout 45 docker buildx imagetools inspect --raw "$ref" > "$raw" 2>/dev/null; then
        if [ "$(head -c 1 "$raw" 2>/dev/null)" = "{" ]; then
            d=$(sha256sum "$raw" | awk '{print "sha256:"$1}')
            rm -f "$raw"
            printf '%s' "$d"
            return 0
        fi
    fi
    rm -f "$raw"
    return 1
}

# ---------- 4. HTTP + deploy ----------
api_get() { # url
    curl -fsS --max-time 60 -H "Authorization: Bearer $CUR_TOKEN" "$1"
}

http_post() { # url body_file -> in ra http code
    local code
    code=$(curl -sS --max-time 120 -o "$2" -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $CUR_TOKEN" "$1" || true)
    printf '%s' "$code"
}

deploy_app() { # uuid
    local uuid="$1" body code
    body=$(mktemp)
    code=$(http_post "$CUR_URL/api/v1/deploy?uuid=$uuid&force=true" "$body")
    if [ "$code" = "429" ]; then
        dbg "429, thử lại sau ${RATE_LIMIT_SLEEP}s"
        sleep "$RATE_LIMIT_SLEEP"
        code=$(http_post "$CUR_URL/api/v1/deploy?uuid=$uuid&force=true" "$body")
    fi
    if [ "$code" = "200" ]; then
        dbg "queued deploy: $(head -c 300 "$body" 2>/dev/null || true)"
        rm -f "$body"
        return 0
    fi
    warn "[$CUR_NAME] deploy app ${uuid:0:8} lỗi HTTP $code"
    dbg "body: $(head -c 500 "$body" 2>/dev/null || true)"
    rm -f "$body"
    return 1
}

# Service: dùng /services/{uuid}/restart?latest=true (nút "Pull Latest Images & Restart");
# /deploy với Service không pull image mới. Fallback /deploy nếu server cũ trả 404/405.
deploy_svc() { # uuid
    local uuid="$1" body code
    body=$(mktemp)
    code=$(http_post "$CUR_URL/api/v1/services/$uuid/restart?latest=true" "$body")
    if [ "$code" = "404" ] || [ "$code" = "405" ]; then
        dbg "restart?latest=true không có (HTTP $code), thử /deploy"
        code=$(http_post "$CUR_URL/api/v1/deploy?uuid=$uuid&force=true" "$body")
    fi
    if [ "$code" = "429" ]; then
        dbg "429, thử lại sau ${RATE_LIMIT_SLEEP}s"
        sleep "$RATE_LIMIT_SLEEP"
        code=$(http_post "$CUR_URL/api/v1/services/$uuid/restart?latest=true" "$body")
    fi
    if [ "$code" = "200" ]; then
        dbg "queued service restart: $(head -c 200 "$body" 2>/dev/null || true)"
        rm -f "$body"
        return 0
    fi
    warn "[$CUR_NAME] deploy service ${uuid:0:8} lỗi HTTP $code"
    dbg "body: $(head -c 500 "$body" 2>/dev/null || true)"
    rm -f "$body"
    return 1
}

# Trạng thái "đang chạy bình thường" (bỏ qua chưa deploy / exited / lỗi / unhealthy)
is_running_ok() {
    local s="${1:-}"
    case "$s" in
        running|running:*) ;;
        *) return 1 ;;
    esac
    case "$s" in
        *unhealthy*) return 1 ;;
    esac
    return 0
}

# ---------- 5. Config flags ----------
GIT_ENABLED=$(jq -r 'if .git.enabled? == false then "false" else "true" end' "$CONFIG_FILE" 2>/dev/null || true)
GIT_MODE=$(jq -r '.git.mode? // "commit"' "$CONFIG_FILE" 2>/dev/null || true)
GIT_APPS_RAW=$(jq -c '.git.apps? // []' "$CONFIG_FILE" 2>/dev/null || true)
GIT_TOKENS_JSON=$(jq -c '.git.tokens? // {}' "$CONFIG_FILE" 2>/dev/null || true)
COMPOSE_ENABLED=$(jq -r 'if .compose.enabled? == false then "false" else "true" end' "$CONFIG_FILE" 2>/dev/null || true)
COMPOSE_SERVICES_RAW=$(jq -c '.compose.services? // []' "$CONFIG_FILE" 2>/dev/null || true)
COMPOSE_FILTER_TEMPLATES=$(jq -r 'if .compose.filter_templates? == false then "false" else "true" end' "$CONFIG_FILE" 2>/dev/null || true)
[ -n "$GIT_APPS_RAW" ] || GIT_APPS_RAW="[]"
[ -n "$GIT_TOKENS_JSON" ] || GIT_TOKENS_JSON="{}"
[ -n "$COMPOSE_SERVICES_RAW" ] || COMPOSE_SERVICES_RAW="[]"
[ "$GIT_MODE" = "always" ] && warn "git.mode=always: app git sẽ deploy lại ở MỌI lần chạy"

# ---------- 6. Hosts ----------
HOSTS_JSON=$(jq -c --arg legacy_url "${COOLIFY_URL:-}" '
    if ((.hosts // []) | length) > 0 then
        .hosts | map({name: (.name // ""), url: (.url // ""), token: (.token // ""), token_env: (.token_env // "")})
    else
        [{name: "default", url: $legacy_url, token: "", token_env: "COOLIFY_TOKEN"}]
    end' "$CONFIG_FILE")

# Nhiều team trên cùng 1 Coolify URL: bật COOLIFY_TOKEN_2..COOLIFY_TOKEN_9 (cùng COOLIFY_URL).
# Đặt tên host bằng COOLIFY_TOKEN_<n>_NAME (mặc định team<n>).
for i in 2 3 4 5 6 7 8 9; do
    env_name="COOLIFY_TOKEN_$i"
    if [ -n "${!env_name:-}" ]; then
        already=$(printf '%s' "$HOSTS_JSON" | jq -r --arg e "$env_name" '[.[] | select(.token_env == $e)] | length')
        if [ "$already" = "0" ]; then
            name_env="COOLIFY_TOKEN_${i}_NAME"
            h_name="${!name_env:-team$i}"
            HOSTS_JSON=$(printf '%s' "$HOSTS_JSON" | jq -c \
                --arg n "$h_name" --arg u "${COOLIFY_URL:-}" --arg e "$env_name" \
                '. + [{name: $n, url: $u, token: "", token_env: $e}]')
        fi
    fi
done

process_host() {
    CUR_NAME="$1"; CUR_URL="${2%/}"; CUR_TOKEN="$3"

    if [ -z "$CUR_URL" ] || [ -z "$CUR_TOKEN" ]; then
        warn "[$CUR_NAME] thiếu url/token, bỏ qua host"
        return 0
    fi
    add_mask "$CUR_URL"; add_mask "$CUR_TOKEN"

    local h_key
    h_key=$(printf '%s' "$CUR_NAME" | tr -c 'A-Za-z0-9._-' '_')
    [ -n "$h_key" ] || h_key="default"

    local apps svcs detail
    if ! apps=$(api_get "$CUR_URL/api/v1/applications"); then
        warn "[$CUR_NAME] không lấy được danh sách applications"
        FAILED=$((FAILED + 1))
        return 0
    fi
    if ! jq -e 'type == "array"' <<< "$apps" > /dev/null 2>&1; then
        warn "[$CUR_NAME] phản hồi applications không hợp lệ"
        FAILED=$((FAILED + 1))
        return 0
    fi
    HOSTS_OK=$((HOSTS_OK + 1))

    # --- 6a. Applications ---
    while IFS= read -r app; do
        [ -n "$app" ] || continue
        local uuid name build_pack status present image tag ref remote old
        uuid=$(jq -r '.uuid // empty' <<< "$app")
        [ -n "$uuid" ] || continue
        name=$(jq -r '.name // .uuid' <<< "$app")
        build_pack=$(jq -r '.build_pack // empty' <<< "$app")
        status=$(jq -r '.status // empty' <<< "$app")
        present=$(jq -r 'if .container_present == false then "false" else "true" end' <<< "$app")
        CHECKED=$((CHECKED + 1))

        # 6a-i. App dạng Docker Image
        if [ "$build_pack" = "dockerimage" ]; then
            image=$(jq -r '.docker_registry_image_name // empty' <<< "$app")
            tag=$(jq -r '.docker_registry_image_tag // empty' <<< "$app")
            [ -n "$image" ] || continue
            ref="$image"
            if [ -n "$tag" ] && [ "$tag" != "null" ]; then ref="$image:$tag"; fi

            if [ "$present" = "false" ] || ! is_running_ok "$status"; then
                dbg "[$CUR_NAME] skip app ${uuid:0:8} ($name): status=${status:-none} present=$present"
                SKIPPED=$((SKIPPED + 1))
                continue
            fi

            remote=$(image_digest "$ref" || true)
            if [ -z "$remote" ]; then
                warn "[$CUR_NAME] không lấy được digest ${uuid:0:8} ($ref)"
                NO_DIGEST=$((NO_DIGEST + 1))
                continue
            fi
            old=$(state_get_app "$h_key" "$uuid")

            if [ "$old" = "$remote" ]; then
                dbg "[$CUR_NAME] ok ${uuid:0:8} $(short_digest "$remote")"
                continue
            fi
            if [ -z "$old" ] && [ "$MISSING_POLICY" = "baseline" ]; then
                dbg "[$CUR_NAME] baseline ${uuid:0:8} $(short_digest "$remote")"
                BASELINED=$((BASELINED + 1))
                [ "$DRY_RUN" = "1" ] || state_set_app "$h_key" "$uuid" "$remote"
                continue
            fi

            log "[$CUR_NAME] update app ${uuid:0:8} $(short_digest "$old") -> $(short_digest "$remote")"
            dbg "  ref=$ref name=$name"
            if [ "$DRY_RUN" = "1" ]; then UPDATED=$((UPDATED + 1)); continue; fi
            if deploy_app "$uuid"; then
                state_set_app "$h_key" "$uuid" "$remote"
                UPDATED=$((UPDATED + 1))
            else
                FAILED=$((FAILED + 1))
            fi
            continue
        fi

        # 6a-ii. App dạng Git
        [ "$GIT_ENABLED" = "true" ] || continue
        local git_repository git_branch branch sha old_sha repo_host git_token in_wl git_user
        git_repository=$(jq -r '.git_repository // empty' <<< "$app")
        [ -n "$git_repository" ] || continue
        git_branch=$(jq -r '.git_branch // empty' <<< "$app")

        in_wl=$(printf '%s' "$GIT_APPS_RAW" | jq -r --arg u "$uuid" '(length == 0) or (index($u) != null)' 2>/dev/null || true)
        [ "$in_wl" = "true" ] || continue

        if [ "$present" = "false" ] || ! is_running_ok "$status"; then
            dbg "[$CUR_NAME] skip git app ${uuid:0:8} ($name): status=${status:-none} present=$present"
            SKIPPED=$((SKIPPED + 1))
            continue
        fi

        branch="${git_branch:-main}"
        [ "$branch" = "null" ] && branch="main"

        git_token=""
        repo_host=""
        case "$git_repository" in
            https://*)
                repo_host=$(printf '%s' "$git_repository" | sed -E 's|^https://([^/]+)/.*|\1|')
                [ -n "$repo_host" ] && git_token=$(printf '%s' "$GIT_TOKENS_JSON" | jq -r --arg h "$repo_host" '.[$h] // empty' 2>/dev/null || true)
                ;;
        esac

        if [ -n "$git_token" ]; then
            add_mask "$git_token"
            case "$repo_host" in
                *gitlab*) git_user="oauth2" ;;
                *) git_user="x-access-token" ;;
            esac
            sha=$(GIT_TERMINAL_PROMPT=0 timeout 20 git -c "url.https://${git_user}:${git_token}@${repo_host}/.insteadOf=https://${repo_host}/" \
                ls-remote "$git_repository" "refs/heads/$branch" 2>/dev/null | awk '{print $1}' || true)
        else
            sha=$(GIT_TERMINAL_PROMPT=0 timeout 20 git ls-remote "$git_repository" "refs/heads/$branch" 2>/dev/null | awk '{print $1}' || true)
        fi

        if [ -z "$sha" ]; then
            dbg "[$CUR_NAME] skip git app ${uuid:0:8}: không resolve được sha"
            NO_DIGEST=$((NO_DIGEST + 1))
            continue
        fi
        old_sha=$(state_get_git "$h_key" "$uuid")

        if [ "$GIT_MODE" != "always" ] && [ "$sha" = "$old_sha" ]; then
            dbg "[$CUR_NAME] ok git ${uuid:0:8} ${sha:0:12}"
            continue
        fi
        if [ -z "$old_sha" ] && [ "$MISSING_POLICY" = "baseline" ]; then
            dbg "[$CUR_NAME] baseline git ${uuid:0:8} ${sha:0:12}"
            BASELINED=$((BASELINED + 1))
            [ "$DRY_RUN" = "1" ] || state_set_git "$h_key" "$uuid" "$sha"
            continue
        fi

        log "[$CUR_NAME] update git app ${uuid:0:8} ${old_sha:0:12} -> ${sha:0:12}"
        dbg "  repo=$git_repository@$branch name=$name"
        if [ "$DRY_RUN" = "1" ]; then UPDATED=$((UPDATED + 1)); continue; fi
        if deploy_app "$uuid"; then
            state_set_git "$h_key" "$uuid" "$sha"
            UPDATED=$((UPDATED + 1))
        else
            FAILED=$((FAILED + 1))
        fi
    done < <(printf '%s' "$apps" | jq -c '.[]')

    # --- 6b. Compose Services ---
    [ "$COMPOSE_ENABLED" = "true" ] || return 0
    if ! svcs=$(api_get "$CUR_URL/api/v1/services"); then
        warn "[$CUR_NAME] không lấy được danh sách services"
        FAILED=$((FAILED + 1))
        return 0
    fi
    if ! jq -e 'type == "array"' <<< "$svcs" > /dev/null 2>&1; then
        warn "[$CUR_NAME] phản hồi services không hợp lệ"
        FAILED=$((FAILED + 1))
        return 0
    fi

    while IFS= read -r svc; do
        [ -n "$svc" ] || continue
        local svc_uuid svc_name svc_type in_wl
        svc_uuid=$(jq -r '.uuid // empty' <<< "$svc")
        [ -n "$svc_uuid" ] || continue
        svc_name=$(jq -r '.name // .uuid' <<< "$svc")
        svc_type=$(jq -r '.service_type // empty' <<< "$svc")

        if [ "$COMPOSE_SERVICES_RAW" != "[]" ]; then
            in_wl=$(printf '%s' "$COMPOSE_SERVICES_RAW" | jq -r --arg u "$svc_uuid" 'index($u) != null' 2>/dev/null || true)
            [ "$in_wl" = "true" ] || continue
        elif [ "$COMPOSE_FILTER_TEMPLATES" = "true" ] && [ -n "$svc_type" ]; then
            continue
        fi

        CHECKED=$((CHECKED + 1))
        if ! detail=$(api_get "$CUR_URL/api/v1/services/$svc_uuid"); then
            warn "[$CUR_NAME] không lấy được chi tiết service ${svc_uuid:0:8}"
            FAILED=$((FAILED + 1))
            continue
        fi

        local svc_status comp bad
        svc_status=$(jq -r '.status // empty' <<< "$detail")
        if ! is_running_ok "$svc_status"; then
            dbg "[$CUR_NAME] skip service ${svc_uuid:0:8} ($svc_name): status=${svc_status:-none}"
            SKIPPED=$((SKIPPED + 1))
            continue
        fi

        # Duyệt các component (application/database) của service:
        # - component có status nhưng không ở trạng thái chạy bình thường -> bỏ qua cả service
        # - thu thập image của các component đang chạy
        local images="" comp comp_image comp_status
        bad="false"
        while IFS= read -r comp; do
            [ -n "$comp" ] || continue
            comp_image=$(jq -r '.image // empty' <<< "$comp")
            comp_status=$(jq -r '.status // empty' <<< "$comp")
            if [ -n "$comp_status" ] && ! is_running_ok "$comp_status"; then
                bad="true"
                dbg "[$CUR_NAME] service ${svc_uuid:0:8} có component lỗi/không chạy: $comp_status"
                break
            fi
            [ -n "$comp_image" ] && images="$images$comp_image"$'\n'
        done < <(jq -c '((.applications // []) + (.databases // []))[] | {image: (.image // ""), status: (.status // "")}' <<< "$detail")

        if [ "$bad" = "true" ]; then
            SKIPPED=$((SKIPPED + 1))
            continue
        fi
        images=$(printf '%s' "$images" | sort -u | sed '/^$/d')

        local changed="false" n_imgs=0 cur_digests="" old_svc img d
        while IFS= read -r img; do
            [ -n "$img" ] || continue
            d=$(image_digest "$img" || true)
            if [ -z "$d" ]; then
                warn "[$CUR_NAME] không lấy được digest service ${svc_uuid:0:8}: $img"
                NO_DIGEST=$((NO_DIGEST + 1))
                continue
            fi
            n_imgs=$((n_imgs + 1))
            cur_digests="$cur_digests$img"$'\t'"$d"$'\n'
            old_svc=$(state_get_svc "$h_key" "$svc_uuid" "$img")
            if [ -z "$old_svc" ]; then
                if [ "$MISSING_POLICY" = "baseline" ]; then
                    BASELINED=$((BASELINED + 1))
                    [ "$DRY_RUN" = "1" ] || state_set_svc "$h_key" "$svc_uuid" "$img" "$d"
                else
                    changed="true"
                fi
            elif [ "$old_svc" != "$d" ]; then
                changed="true"
            fi
        done < <(printf '%s\n' "$images")

        [ "$n_imgs" -gt 0 ] || continue

        if [ "$changed" != "true" ]; then
            dbg "[$CUR_NAME] ok service ${svc_uuid:0:8} ($n_imgs image)"
            continue
        fi

        log "[$CUR_NAME] update service ${svc_uuid:0:8} ($n_imgs image)"
        dbg "  name=$svc_name"
        if [ "$DRY_RUN" = "1" ]; then UPDATED=$((UPDATED + 1)); continue; fi
        if deploy_svc "$svc_uuid"; then
            while IFS=$'\t' read -r img d; do
                [ -n "$img" ] || continue
                state_set_svc "$h_key" "$svc_uuid" "$img" "$d"
            done <<< "$cur_digests"
            UPDATED=$((UPDATED + 1))
        else
            FAILED=$((FAILED + 1))
        fi
    done < <(printf '%s' "$svcs" | jq -c '.[]')
}

while IFS= read -r host; do
    [ -n "$host" ] || continue
    h_name=$(jq -r '.name // empty' <<< "$host")
    h_url=$(jq -r '.url // empty' <<< "$host")
    h_token=$(jq -r '.token // empty' <<< "$host")
    h_token_env=$(jq -r '.token_env // empty' <<< "$host")
    if [ -z "$h_token" ] && [ -n "$h_token_env" ]; then
        h_token="${!h_token_env:-}"
    fi
    if [ -z "$h_name" ] && [ -n "$h_url" ]; then
        h_name=$(printf '%s' "$h_url" | sed -E 's|^https?://([^/:]+).*|\1|')
    fi
    [ -n "$h_name" ] || h_name="default"
    process_host "$h_name" "$h_url" "$h_token" || warn "[$h_name] có lỗi khi xử lý host"
done < <(printf '%s' "$HOSTS_JSON" | jq -c '.[]')

# ---------- 7. Lưu state (chỉ khi có thay đổi) ----------
if [ "$STATE_CHANGED" = "1" ] && [ "$DRY_RUN" != "1" ]; then
    if jq -e . "$STATE_FILE" > /dev/null 2>&1; then
        : > "$CHANGED_MARKER"
    else
        warn "state không hợp lệ, không lưu"
    fi
fi

log "summary: hosts=$HOSTS_OK checked=$CHECKED updated=$UPDATED baselined=$BASELINED skipped=$SKIPPED nodigest=$NO_DIGEST failed=$FAILED"
[ "$FAILED" -eq 0 ]
