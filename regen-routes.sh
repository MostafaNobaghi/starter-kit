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
# 2. Labels — for containers whose routes don't map 1:1 to their name
#    (multi-prefix SPAs, same-origin API prefixes, non-root ports):
#
#      starter-kit.routes   comma-separated URL prefixes to route to the
#                           container, path PRESERVED (e.g. a dev server
#                           behind /panel that also owns /api and /sso)
#      starter-kit.port     upstream port (default 80)
#
# One nginx location is emitted per prefix (longest path first, so nested
# routes win) and nginx is reloaded. The existing subdomain and literal-name
# (/sanjeman_sanjup_api) routes keep working. Re-run this after you add or
# remove a container — it is fully automatic, no per-container config here.
#
# Override defaults via env:
#   APP_ROUTE_PREFIX=sanjeman  APP_DOCKER_NETWORK=app  NGINX_CONTAINER=nginx
#
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_DIR="$SCRIPT_DIR/src/conf.d/app-routes"
OUT_FILE="$CONF_DIR/app-routes.conf"

NGINX_CONTAINER="${NGINX_CONTAINER:-nginx}"
NETWORK="${APP_DOCKER_NETWORK:-app}"
PREFIX="${APP_ROUTE_PREFIX:-sanjeman}"

mkdir -p "$CONF_DIR"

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

# --- gather candidate containers on the network -----------------------------
# Any container qualifies if it either follows the name convention or
# declares starter-kit.routes — the rest are none of this script's business.
containers="$(docker network inspect "$NETWORK" \
    --format '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null || true)"

if [ -z "$containers" ]; then
    echo "No containers found on network '$NETWORK'."
fi

# --- derive paths per container, dedupe, keep longest-first ------------------
# rows: "<zeropadded length>|<path>|<container>|<port>"
rows=""
seen=""
add_path() { # add_path <path> <container> <port>
    local path="$1" container="$2" port="$3"
    case ",$seen," in
        *",$path,"*) echo "WARN: '/$path' already mapped; skipping '$container'" >&2; return ;;
    esac
    seen="${seen},${path}"
    rows+="$(printf '%05d|%s|%s|%s\n' "${#path}" "$path" "$container" "$port")"$'\n'
}

while IFS= read -r c; do
    [ -z "$c" ] && continue

    declared="$(container_label "$c" "starter-kit.routes")"
    if [ -n "$declared" ]; then
        port="$(container_label "$c" "starter-kit.port")"
        IFS=',' read -ra parts <<< "$declared"
        for path in "${parts[@]}"; do
            path="$(printf '%s' "$path" | sed -e 's/^\s*\/\s*//' -e 's/\s*$//')"
            [ -z "$path" ] && continue
            add_path "$path" "$c" "${port:-80}"
        done
    fi

    case "$c" in
        ${PREFIX}_*)
            rest="${c#${PREFIX}_}"          # strip "sanjeman_"
            [ -z "$rest" ] && continue      # bare prefix, nothing to map
            path="${rest//_//}"             # "_" -> "/"
            port="$(container_label "$c" "starter-kit.port")"
            add_path "$path" "$c" "${port:-80}"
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
        # row format: LEN|path|container|port
        path="$(printf '%s' "$line" | cut -d'|' -f2)"
        container="$(printf '%s' "$line" | cut -d'|' -f3)"
        port="$(printf '%s' "$line" | cut -d'|' -f4)"
        emit_block "$path" "$container" "$port"
    done
} > "$tmp"

# --- validate, then swap in (roll back on failure) --------------------------
backup=""
[ -f "$OUT_FILE" ] && backup="$(mktemp)" && cp "$OUT_FILE" "$backup"
cp "$tmp" "$OUT_FILE"
rm -f "$tmp"

if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
    echo "ERROR: nginx config test failed; restoring previous config." >&2
    [ -n "$backup" ] && cp "$backup" "$OUT_FILE"
    docker exec "$NGINX_CONTAINER" nginx -t >&2 || true
    rm -f "$backup"
    exit 1
fi
rm -f "$backup"
docker exec "$NGINX_CONTAINER" nginx -s reload

# --- report -----------------------------------------------------------------
echo "Routes regenerated and nginx reloaded:"
if [ "${#sorted[@]}" -gt 0 ]; then
    for line in "${sorted[@]}"; do
        path="$(printf '%s' "$line" | cut -d'|' -f2)"
        container="$(printf '%s' "$line" | cut -d'|' -f3)"
        printf '  %-22s -> %s\n' "/$path" "$container"
    done
else
    echo "  (none)"
fi
