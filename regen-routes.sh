#!/usr/bin/env bash
#
# regen-routes.sh — generate friendly subfolder routes for containers.
#
# Two generic declaration mechanisms, both workspace-agnostic — this script
# never knows which app a container belongs to:
#
# 1. Name convention: every running container on the Docker network whose
#    name starts with "<PREFIX>_" (PREFIX defaults to "sanjeman") gets a URL
#    path by stripping the prefix and turning "_" into "/":
#
#      sanjeman_sanjup_api   ->  /sanjup/api
#      sanjeman_core         ->  /core
#
#    When the first segment starts with "ws" and at least one more segment
#    follows, the container is a WORKSPACE container and its routes go into a
#    per-workspace subdomain server block instead of the apex:
#
#      sanjeman_ws1_core     ->  ws1.codespacex.ir/core
#      sanjeman_ws1          ->  /ws1      (no further segment: apex, as above)
#
# 2. Labels — for containers whose routes don't map 1:1 to their name
#    (multi-prefix SPAs, same-origin API prefixes, non-root ports):
#
#      starter-kit.routes   comma-separated URL prefixes to route to the
#                           container, path PRESERVED (e.g. a dev server
#                           behind /panel that also owns /api and /sso)
#      starter-kit.port     upstream port (default 80)
#
# One nginx location is emitted per prefix (longest path first, so nested
# routes win) and nginx is reloaded. Apex locations land in app-routes.conf;
# workspace locations in a generated server block per workspace under
# conf.d/workspaces/ (stale files removed each run), included statically via
# codespacex-workspaces.conf — the exact server_name beats the subdomain
# wildcard in codespacex.ir.conf. The existing subdomain and literal-name
# (/sanjeman_sanjup_api) routes keep working. Re-run this after you add or
# remove a container — it is fully automatic, no per-container config here.
# After the reload every routed upstream name is resolved inside the nginx
# container; a name answering on more than one container is a round-robin
# between stacks and warns (see the check below).
#
# Override defaults via env:
#   APP_ROUTE_PREFIX=sanjeman  APP_DOCKER_NETWORK=app  NGINX_CONTAINER=nginx
#
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="$SCRIPT_DIR/src/conf.d/app-routes"
OUT_FILE="$CONF_DIR/app-routes.conf"
WS_DIR="$SCRIPT_DIR/src/conf.d/workspaces"

NGINX_CONTAINER="${NGINX_CONTAINER:-nginx}"
NETWORK="${APP_DOCKER_NETWORK:-app}"
PREFIX="${APP_ROUTE_PREFIX:-sanjeman}"

mkdir -p "$CONF_DIR" "$WS_DIR"

# Escape regex metacharacters in a derived path (only "." realistically appears).
escape_regex() { printf '%s' "$1" | sed 's/\./\\./g'; }

# Container label lookup; empty string when the label is absent.
container_label() {
    local value
    value="$(docker inspect "$1" \
        --format "{{index .Config.Labels \"$2\"}}" 2>/dev/null || true)"
    # docker's template prints "<no value>" for a missing map key
    [ "$value" = "<no value>" ] && value=""
    printf '%s' "$value"
}

# The workspace a container belongs to: "<PREFIX>_<ws>_<rest...>" where <ws>
# starts with "ws" and <rest> is non-empty -> "<ws>"; anything else -> ""
# (apex routes). sanjeman_ws1 alone is NOT a workspace container.
workspace_of() { # workspace_of <container>
    local rest first
    case "$1" in
        ${PREFIX}_*) ;;
        *) return 0 ;;
    esac
    rest="${1#"${PREFIX}"_}"
    first="${rest%%_*}"
    if [[ "$first" == ws* ]] && [ "$first" != "$rest" ]; then
        printf '%s' "$first"
    fi
    return 0
}

# --- gather candidate containers on the network -----------------------------
# Any container qualifies if it either follows the name convention or
# declares starter-kit.routes — the rest are none of this script's business.
containers="$(docker network inspect "$NETWORK" \
    --format '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null || true)"

if [ -z "$containers" ]; then
    echo "No containers found on network '$NETWORK'."
fi

# --- derive paths per container, dedupe per server block, longest-first ------
# rows: "<zeropadded length>|<path>|<container>|<port>|<block>"; block is the
# workspace name, or "" for the apex block. Dedupe is per block: /core may
# exist on the apex AND inside one workspace block. A block:path claimed twice
# by the SAME container (label + name rule saying the same thing) is not a
# conflict; only two DIFFERENT containers claiming one block:path warn.
rows=""
declare -A owner=()   # "block:path" -> container that claimed it first
add_path() { # add_path <block> <path> <container> <port>
    local block="$1" path="$2" container="$3" port="$4" key
    key="${block}:${path}"
    if [ -n "${owner[$key]-}" ]; then
        if [ "${owner[$key]}" != "$container" ]; then
            echo "WARN: '/$path' already mapped in ${block:-apex} by '${owner[$key]}'; skipping '$container'" >&2
        fi
        return
    fi
    owner["$key"]="$container"
    rows+="$(printf '%05d|%s|%s|%s|%s\n' "${#path}" "$path" "$container" "$port" "$block")"$'\n'
}

while IFS= read -r c; do
    [ -z "$c" ] && continue
    ws="$(workspace_of "$c")"

    declared="$(container_label "$c" "starter-kit.routes")"
    if [ -n "$declared" ]; then
        port="$(container_label "$c" "starter-kit.port")"
        IFS=',' read -ra parts <<< "$declared"
        for path in "${parts[@]}"; do
            path="$(printf '%s' "$path" | sed -e 's/^\s*\/\s*//' -e 's/\s*$//')"
            [ -z "$path" ] && continue
            add_path "$ws" "$path" "$c" "${port:-80}"
        done
    fi

    case "$c" in
        ${PREFIX}_*)
            rest="${c#"${PREFIX}"_}"          # strip "sanjeman_"
            [ -z "$rest" ] && continue      # bare prefix, nothing to map
            [ -z "$ws" ] || rest="${rest#*_}"  # workspace container: drop the "ws1" segment
            [ -z "$rest" ] && continue      # "sanjeman_ws1_": nothing after the workspace segment
            path="${rest//_//}"             # "_" -> "/"
            port="$(container_label "$c" "starter-kit.port")"
            add_path "$ws" "$path" "$c" "${port:-80}"
            ;;
    esac
done <<< "$containers"

# longest path first, so /sanjup/api is matched before /sanjup
mapfile -t sorted < <(printf '%s' "$rows" | grep -v '^$' | sort -rn || true)

# --- emit one nginx location per prefix --------------------------------------
emit_block() {
    local path="$1" container="$2" port="$3" rx upstream
    rx="$(escape_regex "$path")"
    # ":port" suffix only when the container is not on the default port, so
    # name-convention output stays byte-identical to the pre-label era.
    upstream="$container"
    [ "$port" != "80" ] && [ -n "$port" ] && upstream="${container}:${port}"
    cat <<EOF
    # ${container}  ->  /${path}
    # The request path is PRESERVED: the full URI is forwarded unchanged, so
    # this behaves exactly like  <container>.codespacex.ir/<path>. The app is
    # expected to be mounted with /<path> as its route prefix (the subfolder is
    # part of every route in the app).
    location ~ ^/${rx}(/.*)?\$ {
        resolver 127.0.0.11 ipv6=off;

        set \$upstream "${upstream}";

        proxy_http_version 1.1;
        proxy_set_header Host              \$http_host;
        proxy_set_header Scheme            \$scheme;
        proxy_set_header SERVER_PORT       \$server_port;
        proxy_set_header REMOTE_ADDR       \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade           \$http_upgrade;
        proxy_set_header Connection        \$connection_upgrade;

        proxy_connect_timeout 300;
        proxy_pass http://\$upstream\$request_uri;
    }
EOF
}

tmp="$(mktemp)"
{
    echo "# AUTO-GENERATED by regen-routes.sh — do not edit by hand."
    echo "# prefix='${PREFIX}'  network='${NETWORK}'"
    echo "# regenerate: ./regen-routes.sh"
    echo
    if [ "${#sorted[@]}" -eq 0 ]; then
        echo "# (no matching containers right now)"
    fi
    for line in "${sorted[@]}"; do
        # row format: LEN|path|container|port|block
        path="$(printf '%s' "$line" | cut -d'|' -f2)"
        container="$(printf '%s' "$line" | cut -d'|' -f3)"
        port="$(printf '%s' "$line" | cut -d'|' -f4)"
        block="$(printf '%s' "$line" | cut -d'|' -f5)"
        [ -n "$block" ] && continue      # workspace rows go to their own file
        emit_block "$path" "$container" "$port"
    done
} > "$tmp"

# --- one subdomain server block per workspace --------------------------------
# Mirrors the listen directives and the server-level charset/add_header lines
# of the wildcard block in codespacex.ir.conf (not its $subdomain proxying or
# logging lines); the exact server_name wins over its regex.
ws_tmp="$(mktemp -d)"
mapfile -t ws_names < <(printf '%s' "$rows" | grep -v '^$' | cut -d'|' -f5 | grep -v '^$' | sort -u || true)
for ws in "${ws_names[@]}"; do
    {
        echo "# AUTO-GENERATED by regen-routes.sh — do not edit by hand."
        echo "# regenerate: ./regen-routes.sh"
        echo
        echo "server {"
        echo "    listen 80;"
        echo "    listen 8081;"
        echo
        echo "    server_name ${ws}.codespacex.ir;"
        echo
        echo "    charset utf-8;"
        echo
        echo "    add_header X-Frame-Options \"SAMEORIGIN\";"
        echo "    add_header X-Content-Type-Options \"nosniff\";"
        echo
        echo "    # Unmatched paths on this subdomain are not served by anything."
        echo "    location / {"
        echo "        return 404;"
        echo "    }"
        echo
        for line in "${sorted[@]}"; do
            path="$(printf '%s' "$line" | cut -d'|' -f2)"
            container="$(printf '%s' "$line" | cut -d'|' -f3)"
            port="$(printf '%s' "$line" | cut -d'|' -f4)"
            block="$(printf '%s' "$line" | cut -d'|' -f5)"
            [ "$block" = "$ws" ] || continue
            emit_block "$path" "$container" "$port"
        done
        echo "}"
    } > "$ws_tmp/${ws}.conf"
done

# --- validate, then swap in (roll back both outputs on failure) -------------
backup=""
[ -f "$OUT_FILE" ] && backup="$(mktemp)" && cp "$OUT_FILE" "$backup"
ws_backup="$(mktemp -d)"
cp "$WS_DIR"/*.conf "$ws_backup"/ 2>/dev/null || true
cp "$tmp" "$OUT_FILE"
rm -f "$tmp"
# Copy the staged files in first (same-named files overwrite), then delete
# only the stale ones: a crash in between can cost at most files that the
# next run regenerates, never the whole directory.
cp "$ws_tmp"/*.conf "$WS_DIR"/ 2>/dev/null || true
for f in "$WS_DIR"/*.conf; do                 # stale workspace files
    [ -e "$f" ] || continue                   # glob didn't match anything
    [ -e "$ws_tmp/$(basename "$f")" ] || rm -f "$f"
done
rm -rf "$ws_tmp"

if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
    echo "ERROR: nginx config test failed; restoring previous config." >&2
    if [ -n "$backup" ]; then
        cp "$backup" "$OUT_FILE"
    else
        rm -f "$OUT_FILE"                     # no previous file: remove the rejected one
    fi
    rm -f "$WS_DIR"/*.conf
    cp "$ws_backup"/*.conf "$WS_DIR"/ 2>/dev/null || true
    docker exec "$NGINX_CONTAINER" nginx -t >&2 || true
    rm -f "$backup"
    rm -rf "$ws_backup"
    exit 1
fi
rm -f "$backup"
rm -rf "$ws_backup"
docker exec "$NGINX_CONTAINER" nginx -s reload

# --- warn when a routed upstream name answers on several containers ---------
# Compose registers the SERVICE name as a network alias next to the container
# name, so a fixed service name shared by several stacks makes them all answer
# to it — and nginx round-robins the generated routes between those containers.
# nginx keeps a DNS answer for its TTL, so the damage outlives the alias until
# the next reload. Hence this only warns: it never touches the config and never
# changes the exit code; a failing or empty lookup is just skipped (containers
# in the rows are running by construction, so "does not resolve" is not a
# state worth reporting here).
mapfile -t upstream_names < <(printf '%s' "$rows" | grep -v '^$' | cut -d'|' -f3 | sort -u || true)
for name in "${upstream_names[@]}"; do
    mapfile -t ips < <(docker exec "$NGINX_CONTAINER" getent ahostsv4 "$name" 2>/dev/null \
        | awk '{print $1}' | sort -u || true)
    [ "${#ips[@]}" -gt 1 ] || continue
    list="$(printf '%s, ' "${ips[@]}")"
    printf "WARN: upstream '%s' resolves to %s containers on network '%s' (%s) - nginx round-robins between them; a compose service name must not equal a routed container name.\n" \
        "$name" "${#ips[@]}" "$NETWORK" "${list%, }" >&2
done

# --- report -----------------------------------------------------------------
echo "Routes regenerated and nginx reloaded:"
if [ "${#sorted[@]}" -gt 0 ]; then
    for line in "${sorted[@]}"; do
        path="$(printf '%s' "$line" | cut -d'|' -f2)"
        container="$(printf '%s' "$line" | cut -d'|' -f3)"
        block="$(printf '%s' "$line" | cut -d'|' -f5)"
        if [ -n "$block" ]; then
            printf '  %-32s -> %s\n' "${block}.codespacex.ir/$path" "$container"
        else
            printf '  %-22s -> %s\n' "/$path" "$container"
        fi
    done
else
    echo "  (none)"
fi
