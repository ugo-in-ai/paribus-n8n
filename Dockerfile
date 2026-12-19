# Single-container bundle: n8n + Evolution API behind Nginx
# Tuned for Render Free Tier (512 MB RAM, 750 hrs/mo = 24/7 for 1 service)

# --- Stage 1: Export n8n runtime, node binary, and non-musl libs ---
FROM docker.n8n.io/n8nio/n8n:latest AS n8n_exporter
USER root
RUN set -eux; \
    mkdir -p /n8n-bundle/lib; \
    N8N_NODE="$(command -v node)"; \
    N8N_BIN="$(command -v n8n)"; \
    N8N_REAL="$(readlink -f "$N8N_BIN")"; \
    cp -aL "$N8N_NODE" /n8n-bundle/node; \
    cp -a /usr/local /n8n-bundle/usr_local; \
    if [ -d /usr/lib/node_modules ]; then \
      cp -a /usr/lib/node_modules /n8n-bundle/usr_lib_node_modules; \
    fi; \
    case "$N8N_REAL" in \
      /usr/local/*) printf '/opt/n8n-bundle/usr_local/%s\n' "${N8N_REAL#/usr/local/}" > /n8n-bundle/entry.txt ;; \
      /usr/lib/node_modules/*) printf '/opt/n8n-bundle/usr_lib_node_modules/%s\n' "${N8N_REAL#/usr/lib/node_modules/}" > /n8n-bundle/entry.txt ;; \
      *) echo "Unexpected n8n path: $N8N_REAL" >&2; exit 1 ;; \
    esac; \
    for tok in $(ldd "$N8N_NODE" 2>/dev/null || true); do \
      case "$tok" in \
        /lib/ld-musl*) ;; \
        /usr/lib/*|/lib/*) [ -e "$tok" ] && cp -aL "$tok" /n8n-bundle/lib/ || true ;; \
      esac; \
    done

# --- Stage 2: Evolution API + n8n + Nginx reverse proxy ---
FROM evoapicloud/evolution-api:latest

RUN apk add --no-cache nginx curl ca-certificates && \
    mkdir -p /run/nginx /home/node/.n8n /tmp/nginx

COPY --from=n8n_exporter /n8n-bundle /opt/n8n-bundle

# Wrapper to launch n8n with its own matched Node binary + libs + capped heap
RUN printf '%s\n' \
    '#!/bin/sh' \
    'ENTRY="$(cat /opt/n8n-bundle/entry.txt)"' \
    'export LD_LIBRARY_PATH="/opt/n8n-bundle/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"' \
    'exec /opt/n8n-bundle/node --max-old-space-size="${N8N_MAX_OLD_SPACE_SIZE:-190}" "$ENTRY" "$@"' \
    > /usr/local/bin/run-n8n && \
    chmod +x /usr/local/bin/run-n8n && \
    /usr/local/bin/run-n8n --version

# Pre-generate Evolution API Prisma Client for PostgreSQL at build time
# to eliminate the ~220 MB runtime Prisma generation spike on 512 MB RAM
RUN cd /evolution && \
    DATABASE_PROVIDER=postgresql \
    DATABASE_CONNECTION_URI="postgresql://postgres:postgres@127.0.0.1:5432/postgres?schema=evolution" \
    node runWithProvider.js "npx prisma generate --schema ./prisma/DATABASE_PROVIDER-schema.prisma" && \
    if [ -f /evolution/.env ]; then \
      sed -i 's/^SERVER_PORT=.*/SERVER_PORT=8081/' /evolution/.env; \
    fi

# Nginx template (__PORT__ replaced at boot with ${PORT:-8080})
# Keeps n8n at root "/" (avoids N8N_PATH subpath bugs), routes Evolution paths cleanly
RUN printf '%s\n' \
    'worker_processes 1;' \
    'pid /run/nginx/nginx.pid;' \
    'error_log /dev/stderr warn;' \
    '' \
    'events {' \
    '    worker_connections 256;' \
    '}' \
    '' \
    'http {' \
    '    include /etc/nginx/mime.types;' \
    '    default_type application/octet-stream;' \
    '    access_log off;' \
    '    sendfile on;' \
    '    keepalive_timeout 30;' \
    '    client_max_body_size 50M;' \
    '' \
    '    map $http_upgrade $connection_upgrade {' \
    '        default upgrade;' \
    '        "" close;' \
    '    }' \
    '' \
    '    map $http_x_forwarded_proto $forwarded_proto {' \
    '        default $http_x_forwarded_proto;' \
    '        "" $scheme;' \
    '    }' \
    '' \
    '    map $http_referer $referer_backend {' \
    '        default http://127.0.0.1:5678;' \
    '        ~*/manager(/|$|\?) http://127.0.0.1:8081;' \
    '    }' \
    '' \
    '    map $host $default_backend {' \
    '        default $referer_backend;' \
    '        ~*^evolution\. http://127.0.0.1:8081;' \
    '        ~*^evo\. http://127.0.0.1:8081;' \
    '        ~*^n8n\. http://127.0.0.1:5678;' \
    '    }' \
    '' \
    '    server {' \
    '        listen 0.0.0.0:__PORT__;' \
    '        server_name _;' \
    '' \
    '        proxy_http_version 1.1;' \
    '        proxy_buffering off;' \
    '        proxy_read_timeout 300s;' \
    '        proxy_send_timeout 300s;' \
    '        proxy_set_header Host $host;' \
    '        proxy_set_header X-Real-IP $remote_addr;' \
    '        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;' \
    '        proxy_set_header X-Forwarded-Proto $forwarded_proto;' \
    '        proxy_set_header X-Forwarded-Host $host;' \
    '        proxy_set_header Upgrade $http_upgrade;' \
    '        proxy_set_header Connection $connection_upgrade;' \
    '' \
    '        location = /healthz-bundle {' \
    '            default_type text/plain;' \
    '            return 200 "ok\n";' \
    '        }' \
    '' \
    '        location /evo/ {' \
    '            proxy_pass http://127.0.0.1:8081/;' \
    '        }' \
    '' \
    '        location ~ ^/(manager|license|instance|message|chat|group|profile|label|call|socket\.io)(/|$) {' \
    '            proxy_pass http://127.0.0.1:8081;' \
    '        }' \
    '' \
    '        location ~ ^/(rest|webhook|webhook-test|webhook-waiting|form|form-test|form-waiting|healthz)(/|$) {' \
    '            proxy_pass http://127.0.0.1:5678;' \
    '        }' \
    '' \
    '        location / {' \
    '            proxy_pass $default_backend;' \
    '        }' \
    '    }' \
    '}' \
    > /etc/nginx/nginx.conf.template

# Staggered supervisor entrypoint:
# 1. Start Nginx immediately so Render sees open port ${PORT:-8080}
# 2. Start Evolution API on 127.0.0.1:8081 (skipping runtime prisma migrate by default)
# 3. Wait up to 25s for Evolution API, then start n8n on 127.0.0.1:5678
# 4. Monitor both PIDs every 5s and restart either if it exits
RUN printf '%s\n' \
    '#!/bin/sh' \
    'set -u' \
    '' \
    'PUBLIC_PORT="${PORT:-8080}"' \
    'EVO_HEAP="${EVO_MAX_OLD_SPACE_SIZE:-150}"' \
    'N8N_HEAP="${N8N_MAX_OLD_SPACE_SIZE:-190}"' \
    '' \
    'sed "s/__PORT__/${PUBLIC_PORT}/g" /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf' \
    'nginx -t -c /etc/nginx/nginx.conf' \
    'nginx -c /etc/nginx/nginx.conf' \
    'echo "[bundle] Nginx listening on 0.0.0.0:${PUBLIC_PORT}"' \
    '' \
    'start_evolution() {' \
    '  (' \
    '    cd /evolution' \
    '    if [ "${RUN_EVO_MIGRATIONS:-false}" = "true" ]; then' \
    '      echo "[bundle] Running Evolution Prisma migrations..."' \
    '      env -u PORT -u NODE_OPTIONS SERVER_PORT=8081 sh -c "./Docker/scripts/deploy_database.sh" || true' \
    '    fi' \
    '    echo "[bundle] Starting Evolution API on 127.0.0.1:8081 (heap ${EVO_HEAP}MB)..."' \
    '    exec env -u PORT -u NODE_OPTIONS SERVER_PORT=8081 node --max-old-space-size="${EVO_HEAP}" --network-family-autoselection-attempt-timeout=1000 dist/main.js' \
    '  ) &' \
    '  EVO_PID=$!' \
    '}' \
    '' \
    'start_n8n() {' \
    '  (' \
    '    echo "[bundle] Starting n8n on 127.0.0.1:5678 (heap ${N8N_HEAP}MB)..."' \
    '    exec env -u PORT -u NODE_OPTIONS HOME=/home/node N8N_USER_FOLDER=/home/node/.n8n N8N_PORT=5678 N8N_LISTEN_ADDRESS=127.0.0.1 N8N_PATH=/ N8N_PROTOCOL=https N8N_PROXY_HOPS=1 N8N_MAX_OLD_SPACE_SIZE="${N8N_HEAP}" N8N_RUNNERS_ENABLED=false N8N_DIAGNOSTICS_ENABLED=false N8N_TEMPLATES_ENABLED=false N8N_VERSION_NOTIFICATIONS_ENABLED=false EXECUTIONS_DATA_PRUNE=true EXECUTIONS_DATA_MAX_AGE=336 /usr/local/bin/run-n8n start' \
    '  ) &' \
    '  N8N_PID=$!' \
    '}' \
    '' \
    'cleanup() {' \
    '  echo "[bundle] Shutting down..."' \
    '  kill "${N8N_PID:-}" "${EVO_PID:-}" 2>/dev/null || true' \
    '  nginx -s quit 2>/dev/null || true' \
    '  wait 2>/dev/null || true' \
    '  exit 0' \
    '}' \
    'trap cleanup INT TERM' \
    '' \
    'start_evolution' \
    '' \
    'echo "[bundle] Waiting up to 25s for Evolution API before starting n8n..."' \
    'i=0' \
    'while [ "$i" -lt 25 ]; do' \
    '  if curl -fsS http://127.0.0.1:8081/ >/dev/null 2>&1; then' \
    '    echo "[bundle] Evolution API is responding."' \
    '    break' \
    '  fi' \
    '  sleep 1' \
    '  i=$((i + 1))' \
    'done' \
    '' \
    'start_n8n' \
    '' \
    'while true; do' \
    '  if ! kill -0 "$EVO_PID" 2>/dev/null; then' \
    '    echo "[bundle] Evolution API exited; restarting..."' \
    '    start_evolution' \
    '  fi' \
    '  if ! kill -0 "$N8N_PID" 2>/dev/null; then' \
    '    echo "[bundle] n8n exited; restarting..."' \
    '    start_n8n' \
    '  fi' \
    '  sleep 5' \
    'done' \
    > /start.sh && \
    chmod +x /start.sh

EXPOSE 8080
ENTRYPOINT ["/start.sh"]
