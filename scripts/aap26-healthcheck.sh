#!/usr/bin/env bash
#
# aap26-healthcheck.sh
# ---------------------------------------------------------------------------
# Full health check for a containerized Ansible Automation Platform 2.6 node.
#
# Containerized AAP 2.6 runs as ROOTLESS Podman under the install user, managed
# by systemd *user* units (quadlets). Run this script AS THAT USER (not root,
# unless your install genuinely runs rootful).
#
# Usage:
#   ./aap26-healthcheck.sh --nodetype <GROUP> [options]
#
# Options:
#   --nodetype TYPE     Role of this node (required). Use the AAP 2.6 installer
#                         inventory group name for this host, or `aio` for an
#                         all-in-one node:
#                         automationgateway | automationcontroller |
#                         automationhub | automationeda |
#                         automationedacontroller | execution_nodes | hop_nodes |
#                         database | redis | aio
#   --preinstall        Pre-install checks (no existing AAP deployment).
#   --existing-installation
#                       Validate an existing deployment (default).
#   --api-host HOST     Base host for API probes (default: this node's FQDN on
#                         the HTTPS port for the selected --nodetype)
#   --log-lines N       Lines of container log to scan for errors (default: 200)
#   --check-iops        Opt-in fio disk IOPS probe (~30s; FAIL if below min)
#   --verbose, -v       Show extra detail (full container list, log excerpts)
#   --no-color          Disable colored output
#   --help, -h          Show this help
#
# Exit codes: 0 = no failures, 1 = one or more FAIL checks.
# ---------------------------------------------------------------------------

set -uo pipefail
# NOTE: deliberately NOT using `set -e`. Health checks expect non-zero exits
# from probed commands; failures are handled explicitly per check.

# ----------------------------- configuration -------------------------------
NODETYPE=""
API_HOST="https://localhost"
LOG_LINES=200
VERBOSE=0
USE_COLOR=1
TOKEN=""
TOKEN_FILE=""
TOKEN_SOURCE=""
EXTERNAL_DB=0      # set by --external-db; auto-detected otherwise
DB_HOST=""         # external DB host (optional), enables a reachability test
DB_PORT="5432"
DB_PORT_FROM_CLI=0 # 1 when --db-host HOST:PORT supplied an explicit port
DB_EXTERNAL=0      # resolved at runtime (flag OR no local postgres container)
SKIP_POSTGRES=0    # 1 = skip PostgreSQL checks (--skip-postgres)
PG_DATABASE=""     # component database (e.g. gateway_pg_database)
PG_USERNAME=""     # component DB user (e.g. gateway_pg_username)
PG_PASSWORD=""     # component DB password (e.g. gateway_pg_password)
PG_PASSWORD_FILE=""
PG_EXEC_MODE=""    # container | host | "" (unset until pg_init_context runs)
PG_CONTAINER=""    # local managed PostgreSQL container name
EXTERNAL_REDIS=0   # set by --external-redis; auto-detected otherwise
REDIS_HOST=""      # external Redis host (optional), enables a reachability test
REDIS_PORT="6379"
REDIS_MODE=""      # set by redis_normalize_mode (AAP default: cluster)
REDIS_EXTERNAL=0   # resolved at runtime (flag OR no local redis container)
# AAP component NGINX / external listener ports (inventory *_nginx_*_port).
GATEWAY_EXTERNAL_HTTPS_PORT="443"
GATEWAY_NGINX_HTTPS_PORT="8446"
GATEWAY_NGINX_HTTP_PORT="8083"
CONTROLLER_NGINX_HTTPS_PORT="8443"
CONTROLLER_NGINX_HTTP_PORT="8080"
HUB_NGINX_HTTPS_PORT="8444"
HUB_NGINX_HTTP_PORT="8081"
EDA_NGINX_HTTPS_PORT="8445"
EDA_NGINX_HTTP_PORT="8082"
AAP_ALL_DBS_CHECKED=0
RECEPTOR_PORT="27199"
RECEPTOR_TYPE=""   # inventory: receptor_type (control|hybrid|hop|execution)
# AAP PostgreSQL tuning targets for dedicated [database] hosts (validated natively).
PG_EXPECTED_MAX_CONNECTIONS="2000"
PG_EXPECTED_EFFECTIVE_IO_CONCURRENCY="200"
PG_EXPECTED_RANDOM_PAGE_COST="1.1"
PG_EXPECTED_SHARED_BUFFERS_RAM_PCT="25"
PG_EXPECTED_WORK_MEM_RAM_PCT="25"
PG_EXPECTED_MAINTENANCE_WORK_MEM_RAM_PCT="5"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
NO_HEADER=0
NO_SUMMARY=0
PREINSTALL=0       # 1 = pre-install checks (no existing AAP deployment)
CHECK_IOPS=0       # 1 = run optional fio IOPS probe (--check-iops)
MIN_DISK_IOPS=3000
IOPS_RUNTIME=30
IOPS_IODEPTH=32
IOPS_NUMJOBS=4
IOPS_BS="4k"
IOPS_RW="randread"
IOPS_SIZE="256M"
AAP_CONTAINER_PATTERN='automation|gateway|controller|pulp|hub|receptor|postgres|redis|eda|awx|aap|envoy'

# ----------------------------- arg parsing ---------------------------------
print_help() {
  cat <<'EOF'
aap26-healthcheck.sh - Health check for a containerized AAP 2.6 node.

Containerized AAP 2.6 runs as ROOTLESS Podman under the install user, managed
by systemd *user* units. Run this script AS THAT USER (not root, unless your
install genuinely runs rootful).

Usage:
  ./aap26-healthcheck.sh --nodetype <GROUP> [options]

Options:
  --nodetype TYPE     Role of this node (required). Use the AAP 2.6 installer
                        inventory group name, or `aio` for all-in-one:
                        automationgateway | automationcontroller |
                        automationhub | automationeda |
                         automationedacontroller | execution_nodes | hop_nodes |
                         database | redis | aio
  --api-host HOST     Base host for API probes (default: this node's FQDN on the
                        HTTPS port for the selected --nodetype; gateway 443,
                        controller 8443, hub 8444, eda 8445)
  --token TOKEN       Bearer token for authenticated API calls. NOTE: visible
                        in the process list / shell history; prefer the methods
                        below for anything sensitive.
  --token-file FILE   Read the bearer token from FILE (first line).
  --external-db       Database is external/managed (not an AAP Podman container).
                        On app nodes: skips the postgresql_admin_password secret
                        requirement (also auto-detected when no local postgres
                        container is found). On --nodetype database: treat the
                        host as native PostgreSQL — require psql, skip Podman.
  --db-host HOST[:PORT]
                      External database host (implies --external-db). Enables a
                        TCP reachability test to the DB (default port 5432).
  --skip-postgres     Skip PostgreSQL checks (SQL, listener, hstore, component
                        DBs). Also via AAP_HEALTHCHECK_SKIP_POSTGRES=1.
  --pg-database NAME  Component database name (inventory: gateway_pg_database,
                        controller_pg_database, hub_pg_database, etc.).
                        Defaults when unset: gateway, awx, pulp (PAH), eda.
  --pg-username USER  Component database user (inventory: gateway_pg_username,
                        controller_pg_username, hub_pg_username, etc.).
                        Defaults match the database names above when unset.
  --pg-password PASS  Component database password. Prefer --pg-password-file
                        or the matching inventory *_pg_password variable.
  --pg-password-file FILE
                      Read the component database password from FILE (first line).
  --external-redis    Redis is external/managed (not a local container).
                        Auto-detected when no local redis container is found.
  --redis-host HOST[:PORT]
                      External Redis host (implies --external-redis). Enables a
                        TCP reachability test to Redis (default port 6379).
  --receptor-type TYPE
                      Mesh node role from inventory receptor_type: control,
                        hybrid, hop, or execution. Usually exported from
                        inventory by the healthcheck playbook.
  --log-lines N       Lines of container log to scan for errors (default: 200)
  --check-iops        Opt-in fio random-I/O probe under $HOME (~30s). FAIL if
                        measured IOPS is below the minimum (default 3000).
                        Off by default. Also via AAP_HEALTHCHECK_CHECK_IOPS=1.
                        Skipped on external DB hosts and hop nodes. Missing fio
                        is a WARN when enabled. Tuning via AAP_HEALTHCHECK_MIN_DISK_IOPS
                        and AAP_HEALTHCHECK_IOPS_{RUNTIME,IODEPTH,NUMJOBS,BS,RW,SIZE}.
  --verbose, -v       Show extra detail (full container list, log excerpts)
  --no-color          Disable colored output
  --preinstall        Pre-install checks for a host with no existing AAP deployment.
                        Expects required ports to be free, no Podman leftovers
                        (containers/pods/images/volumes/networks/build cache —
                        equivalent to a clean `podman system reset -f`), no
                        podman secrets, and no active AAP systemd user units.
  --existing-installation
                      Validate an existing AAP deployment (default).
  --no-header         Omit the title and node-type/host/date banner (for report embedding)
  --no-summary        Omit the summary section at the end (for report embedding)
  --help, -h          Show this help

A token may also be supplied via the AAP_TOKEN environment variable.
Precedence: --token  >  --token-file  >  $AAP_TOKEN.

Pre-install mode may also be enabled with AAP_HEALTHCHECK_PREINSTALL=1.
--preinstall and --existing-installation are mutually exclusive.

Component database settings are read from the AAP installer inventory variable
names in the environment (gateway_pg_*, controller_pg_*, hub_pg_*, eda_pg_*,
postgresql_admin_* or postgres_admin_*, pg_port, etc.). The healthcheck
playbook exports matching inventory variables automatically.
PAH (Automation Hub) database defaults to 'pulp' when hub_pg_database is unset.
When postgres_admin_username and postgres_admin_password (or postgresql_admin_*)
are both set, server settings, hstore, database owner, and privilege checks are skipped.
Password precedence: --pg-password > --pg-password-file > inventory *_pg_password.

Exit codes: 0 = no failures, 1 = one or more FAIL checks.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --nodetype)  NODETYPE="${2:-}"; shift 2 ;;
    --nodetype=*) NODETYPE="${1#*=}"; shift ;;
    --api-host)  API_HOST="${2:-}"; shift 2 ;;
    --api-host=*) API_HOST="${1#*=}"; shift ;;
    --token)     TOKEN="${2:-}"; TOKEN_SOURCE="cli"; shift 2 ;;
    --token=*)   TOKEN="${1#*=}"; TOKEN_SOURCE="cli"; shift ;;
    --token-file)   TOKEN_FILE="${2:-}"; shift 2 ;;
    --token-file=*) TOKEN_FILE="${1#*=}"; shift ;;
    --external-db)  EXTERNAL_DB=1; shift ;;
    --db-host)      DB_HOST="${2:-}"; EXTERNAL_DB=1; shift 2 ;;
    --db-host=*)    DB_HOST="${1#*=}"; EXTERNAL_DB=1; shift ;;
    --skip-postgres) SKIP_POSTGRES=1; shift ;;
    --pg-database)  PG_DATABASE="${2:-}"; shift 2 ;;
    --pg-database=*) PG_DATABASE="${1#*=}"; shift ;;
    --pg-username)  PG_USERNAME="${2:-}"; shift 2 ;;
    --pg-username=*) PG_USERNAME="${1#*=}"; shift ;;
    --pg-password)  PG_PASSWORD="${2:-}"; shift 2 ;;
    --pg-password=*) PG_PASSWORD="${1#*=}"; shift ;;
    --pg-password-file)   PG_PASSWORD_FILE="${2:-}"; shift 2 ;;
    --pg-password-file=*) PG_PASSWORD_FILE="${1#*=}"; shift ;;
    --external-redis) EXTERNAL_REDIS=1; shift ;;
    --redis-host)     REDIS_HOST="${2:-}"; EXTERNAL_REDIS=1; shift 2 ;;
    --redis-host=*)   REDIS_HOST="${1#*=}"; EXTERNAL_REDIS=1; shift ;;
    --receptor-type)  RECEPTOR_TYPE="${2:-}"; shift 2 ;;
    --receptor-type=*) RECEPTOR_TYPE="${1#*=}"; shift ;;
    --log-lines) LOG_LINES="${2:-}"; shift 2 ;;
    --log-lines=*) LOG_LINES="${1#*=}"; shift ;;
    --check-iops) CHECK_IOPS=1; shift ;;
    -v|--verbose) VERBOSE=1; shift ;;
    --no-color)  USE_COLOR=0; shift ;;
    --preinstall) PREINSTALL=1; shift ;;
    --existing-installation) PREINSTALL=0; shift ;;
    --no-header) NO_HEADER=1; shift ;;
    --no-summary) NO_SUMMARY=1; shift ;;
    -h|--help)   print_help; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; echo "Try --help" >&2; exit 2 ;;
  esac
done

case "${AAP_HEALTHCHECK_PREINSTALL:-}" in
  1|true|yes|TRUE|YES) PREINSTALL=1 ;;
esac

case "${AAP_HEALTHCHECK_SKIP_POSTGRES:-}" in
  1|true|yes|TRUE|YES) SKIP_POSTGRES=1 ;;
esac

case "${AAP_HEALTHCHECK_CHECK_IOPS:-}" in
  1|true|yes|TRUE|YES) CHECK_IOPS=1 ;;
esac

[[ -n "${AAP_HEALTHCHECK_MIN_DISK_IOPS:-}" ]] && MIN_DISK_IOPS="${AAP_HEALTHCHECK_MIN_DISK_IOPS}"
[[ -n "${AAP_HEALTHCHECK_IOPS_RUNTIME:-}" ]] && IOPS_RUNTIME="${AAP_HEALTHCHECK_IOPS_RUNTIME}"
[[ -n "${AAP_HEALTHCHECK_IOPS_IODEPTH:-}" ]] && IOPS_IODEPTH="${AAP_HEALTHCHECK_IOPS_IODEPTH}"
[[ -n "${AAP_HEALTHCHECK_IOPS_NUMJOBS:-}" ]] && IOPS_NUMJOBS="${AAP_HEALTHCHECK_IOPS_NUMJOBS}"
[[ -n "${AAP_HEALTHCHECK_IOPS_BS:-}" ]] && IOPS_BS="${AAP_HEALTHCHECK_IOPS_BS}"
[[ -n "${AAP_HEALTHCHECK_IOPS_RW:-}" ]] && IOPS_RW="${AAP_HEALTHCHECK_IOPS_RW}"
[[ -n "${AAP_HEALTHCHECK_IOPS_SIZE:-}" ]] && IOPS_SIZE="${AAP_HEALTHCHECK_IOPS_SIZE}"

NODETYPE="$(echo "${NODETYPE}" | tr '[:upper:]' '[:lower:]')"
case "${NODETYPE}" in
  automationgateway|automationcontroller|automationhub|automationeda|automationedacontroller|execution_nodes|hop_nodes|database|redis|aio) ;;
  "") echo "ERROR: --nodetype is required." >&2; echo "Try --help" >&2; exit 2 ;;
  *)  echo "ERROR: invalid --nodetype '${NODETYPE}'." >&2
      echo "Valid: automationgateway, automationcontroller, automationhub, automationeda, automationedacontroller, execution_nodes, hop_nodes, database, redis, aio" >&2
      exit 2 ;;
esac

# ----------------------------- token resolution ----------------------------
# Precedence: --token > --token-file > $AAP_TOKEN
if [[ -z "${TOKEN}" && -n "${TOKEN_FILE}" ]]; then
  if [[ -r "${TOKEN_FILE}" ]]; then
    TOKEN="$(sed -n '1p' "${TOKEN_FILE}" | tr -d '\r\n')"
    TOKEN_SOURCE="file"
  else
    echo "ERROR: --token-file '${TOKEN_FILE}' is not readable." >&2; exit 2
  fi
fi
if [[ -z "${TOKEN}" && -n "${AAP_TOKEN:-}" ]]; then
  TOKEN="${AAP_TOKEN}"
  TOKEN_SOURCE="env"
fi

# Build curl auth args once. Empty array expands to nothing on bash 4.4+.
AUTH_ARGS=()
if [[ -n "${TOKEN}" ]]; then
  AUTH_ARGS=(-H "Authorization: Bearer ${TOKEN}")
fi

# Split --db-host HOST[:PORT] into host + port (default 5432).
if [[ -n "${DB_HOST}" && "${DB_HOST}" == *:* && "${DB_HOST}" != *:*:* ]]; then
  DB_PORT="${DB_HOST##*:}"
  DB_HOST="${DB_HOST%:*}"
  if [[ "${DB_PORT}" =~ ^[0-9]+$ ]]; then
    DB_PORT_FROM_CLI=1
  else
    DB_PORT="5432"
  fi
fi

# Split --redis-host HOST[:PORT] into host + port (default 6379).
if [[ -n "${REDIS_HOST}" && "${REDIS_HOST}" == *:* && "${REDIS_HOST}" != *:*:* ]]; then
  REDIS_PORT="${REDIS_HOST##*:}"
  REDIS_HOST="${REDIS_HOST%:*}"
  [[ "${REDIS_PORT}" =~ ^[0-9]+$ ]] || REDIS_PORT="6379"
fi

# Component DB credentials: CLI > password file > environment.
if [[ -z "${PG_PASSWORD}" && -n "${PG_PASSWORD_FILE}" ]]; then
  if [[ -r "${PG_PASSWORD_FILE}" ]]; then
    PG_PASSWORD="$(sed -n '1p' "${PG_PASSWORD_FILE}" | tr -d '\r\n')"
  else
    echo "ERROR: --pg-password-file '${PG_PASSWORD_FILE}' is not readable." >&2; exit 2
  fi
fi

# Installer inventory variable names (gateway_pg_*, controller_pg_*, etc.) are
# exported by the healthcheck playbook; applied per --nodetype when CLI flags
# are unset. Precedence: --pg-* / --db-host > inventory environment variables.
pg_inventory_prefix() {
  case "${1}" in
    automationgateway)        printf '%s' 'gateway' ;;
    automationcontroller)     printf '%s' 'controller' ;;
    automationhub)            printf '%s' 'hub' ;;
    automationeda|automationedacontroller) printf '%s' 'eda' ;;
    *)                        printf '%s' '' ;;
  esac
}

# Resolve PostgreSQL admin credentials from installer inventory (supports both
# postgresql_admin_* and postgres_admin_* variable names). Defined early because
# pg_load_from_inventory_env calls these when --nodetype database.
pg_admin_username() {
  printf '%s' "${postgresql_admin_username:-${postgres_admin_username:-}}"
}

pg_admin_password() {
  printf '%s' "${postgresql_admin_password:-${postgres_admin_password:-}}"
}

pg_load_global_pg_port() {
  pg_resolve_port
}

# Resolve DB_PORT from installer inventory. Precedence matches vars/main.yml
# aap_healthcheck_pg_port (CLI --db-host HOST:PORT wins when set).
pg_resolve_port() {
  [[ "${DB_PORT_FROM_CLI}" -eq 1 ]] && return 0
  local g val
  for g in postgresql_port gateway_pg_port controller_pg_port hub_pg_port eda_pg_port pg_port install_pg_port; do
    val="${!g:-}"
    if [[ "${val}" =~ ^[0-9]+$ ]]; then
      DB_PORT="${val}"
      return 0
    fi
  done
}

pg_resolve_inventory_db_host() {
  [[ "${NODETYPE}" == "database" ]] && return 1
  [[ -n "${DB_HOST}" ]] && return 0
  local prefix p h
  prefix="$(pg_inventory_prefix "${NODETYPE}")"
  if [[ -n "${prefix}" ]]; then
    h="${prefix}_pg_host"
    if [[ -n "${!h:-}" ]]; then
      DB_HOST="${!h}"
      EXTERNAL_DB=1
      return 0
    fi
  fi
  for p in gateway controller hub eda; do
    h="${p}_pg_host"
    if [[ -n "${!h:-}" ]]; then
      DB_HOST="${!h}"
      EXTERNAL_DB=1
      return 0
    fi
  done
  return 1
}

pg_load_from_inventory_env() {
  local prefix base varname val p

  prefix="$(pg_inventory_prefix "${NODETYPE}")"
  if [[ -n "${prefix}" ]]; then
    for base in pg_host pg_port pg_database pg_username pg_password; do
      varname="${prefix}_${base}"
      val="${!varname:-}"
      [[ -z "${val}" ]] && continue
      case "${base}" in
        pg_host)
          if [[ -z "${DB_HOST}" ]]; then
            DB_HOST="${val}"
            EXTERNAL_DB=1
          fi
          ;;
        pg_port)
          # Defer to pg_resolve_port so CLI --db-host HOST:PORT and
          # postgresql_port / *_pg_port precedence stay consistent.
          ;;
        pg_database) [[ -z "${PG_DATABASE}" ]] && PG_DATABASE="${val}" ;;
        pg_username) [[ -z "${PG_USERNAME}" ]] && PG_USERNAME="${val}" ;;
        pg_password) [[ -z "${PG_PASSWORD}" ]] && PG_PASSWORD="${val}" ;;
      esac
    done
  elif [[ "${NODETYPE}" == "database" ]]; then
    for p in gateway controller hub eda; do
      for base in pg_database pg_username pg_password; do
        varname="${p}_${base}"
        val="${!varname:-}"
        [[ -z "${val}" ]] && continue
        case "${base}" in
          pg_database) [[ -z "${PG_DATABASE}" ]] && PG_DATABASE="${val}" ;;
          pg_username) [[ -z "${PG_USERNAME}" ]] && PG_USERNAME="${val}" ;;
          pg_password) [[ -z "${PG_PASSWORD}" ]] && PG_PASSWORD="${val}" ;;
        esac
      done
    done
    [[ -z "${PG_USERNAME}" && -n "$(pg_admin_username)" ]] && PG_USERNAME="$(pg_admin_username)"
    [[ -z "${PG_PASSWORD}" && -n "$(pg_admin_password)" ]] && PG_PASSWORD="$(pg_admin_password)"
    pg_resolve_port
    return 0
  elif [[ "${NODETYPE}" == "aio" ]]; then
    for p in gateway controller hub eda; do
      for base in pg_host pg_port pg_database pg_username pg_password; do
        varname="${p}_${base}"
        val="${!varname:-}"
        [[ -z "${val}" ]] && continue
        case "${base}" in
          pg_host)
            [[ -z "${DB_HOST}" ]] && DB_HOST="${val}" && EXTERNAL_DB=1
            ;;
          pg_port)
            # Defer to pg_resolve_port for consistent precedence across components.
            ;;
          pg_database) [[ -z "${PG_DATABASE}" ]] && PG_DATABASE="${val}" ;;
          pg_username) [[ -z "${PG_USERNAME}" ]] && PG_USERNAME="${val}" ;;
          pg_password) [[ -z "${PG_PASSWORD}" ]] && PG_PASSWORD="${val}" ;;
        esac
      done
    done
  fi

  pg_resolve_port
  pg_resolve_inventory_db_host
}

pg_load_from_inventory_env

# Installer inventory receptor_* / receptor_type variables are exported by the
# healthcheck playbook. CLI --receptor-type overrides inventory.
receptor_load_from_inventory_env() {
  local val
  if [[ -z "${RECEPTOR_TYPE}" ]]; then
    val="${receptor_type:-}"
    [[ -n "${val}" ]] && RECEPTOR_TYPE="$(echo "${val}" | tr '[:upper:]' '[:lower:]')"
  else
    RECEPTOR_TYPE="$(echo "${RECEPTOR_TYPE}" | tr '[:upper:]' '[:lower:]')"
  fi
  for val in "${receptor_port:-}" "${receptor_listener_port:-}"; do
    [[ "${val}" =~ ^[0-9]+$ ]] && { RECEPTOR_PORT="${val}"; break; }
  done
}

receptor_load_from_inventory_env

# Installer inventory redis_* variables are exported by the healthcheck playbook.
# AAP default for redis_mode is cluster (growth inventories often set standalone).
redis_normalize_mode() {
  local mode="${REDIS_MODE:-${redis_mode:-cluster}}"
  mode="$(printf '%s' "${mode}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ -z "${mode}" ]] && mode="cluster"
  case "${mode}" in
    cluster|standalone) REDIS_MODE="${mode}" ;;
    *)
      warn "Unknown redis_mode '${mode}' — treating as cluster (AAP installer default)"
      REDIS_MODE="cluster"
      ;;
  esac
}

redis_parse_url_host() {
  local url="$1"
  [[ "${url}" =~ ^redis[s]?://([^:/]+)(:([0-9]+))? ]] || return 1
  REDIS_HOST="${BASH_REMATCH[1]}"
  [[ -n "${BASH_REMATCH[3]}" ]] && REDIS_PORT="${BASH_REMATCH[3]}"
  EXTERNAL_REDIS=1
  REDIS_EXTERNAL=1
  return 0
}

redis_host_is_local() {
  local h me short
  [[ -z "${REDIS_HOST}" ]] && return 1
  h="${REDIS_HOST%%:*}"
  me="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo '')"
  short="$(hostname 2>/dev/null || echo '')"
  [[ "${h}" == "localhost" || "${h}" == "127.0.0.1" ]] && return 0
  [[ -n "${me}" && "${h}" == "${me}" ]] && return 0
  [[ -n "${short}" && "${h}" == "${short}" ]] && return 0
  return 1
}

redis_load_from_inventory_env() {
  local val h port_var
  redis_normalize_mode
  if [[ "${NODETYPE}" != "redis" ]]; then
    for h in gateway_redis_host eda_redis_host redis_hostname redis_host; do
      val="${!h:-}"
      if [[ -n "${val}" ]]; then
        REDIS_HOST="${val}"
        EXTERNAL_REDIS=1
        break
      fi
    done
    if [[ -z "${REDIS_HOST}" ]]; then
      val="${gateway_redis_url:-}"
      [[ -n "${val}" ]] && redis_parse_url_host "${val}"
    fi
    if [[ -z "${REDIS_HOST}" ]]; then
      val="${eda_redis_url:-}"
      [[ -n "${val}" ]] && redis_parse_url_host "${val}"
    fi
    if [[ -z "${REDIS_HOST}" && "${REDIS_MODE}" == "standalone" && -n "${AAP_GATEWAY_PRIMARY_HOST:-}" ]]; then
      REDIS_HOST="${AAP_GATEWAY_PRIMARY_HOST}"
      EXTERNAL_REDIS=1
    fi
  fi
  for port_var in gateway_redis_port eda_redis_port redis_port; do
    val="${!port_var:-}"
    [[ "${val}" =~ ^[0-9]+$ ]] && REDIS_PORT="${val}" && break
  done
}

redis_load_from_inventory_env

ports_load_from_inventory_env() {
  local val
  GATEWAY_NGINX_HTTPS_PORT="${gateway_nginx_https_port:-8446}"
  GATEWAY_NGINX_HTTP_PORT="${gateway_nginx_http_port:-8083}"
  CONTROLLER_NGINX_HTTPS_PORT="${controller_nginx_https_port:-8443}"
  CONTROLLER_NGINX_HTTP_PORT="${controller_nginx_http_port:-8080}"
  HUB_NGINX_HTTPS_PORT="${hub_nginx_https_port:-8444}"
  HUB_NGINX_HTTP_PORT="${hub_nginx_http_port:-8081}"
  EDA_NGINX_HTTPS_PORT="${eda_nginx_https_port:-8445}"
  EDA_NGINX_HTTP_PORT="${eda_nginx_http_port:-8082}"
  pg_resolve_port
  for val in "${gateway_redis_port:-}" "${eda_redis_port:-}" "${redis_port:-}"; do
    [[ "${val}" =~ ^[0-9]+$ ]] && REDIS_PORT="${val}" && break
  done
}

ports_load_from_inventory_env

case "${RECEPTOR_TYPE}" in
  ""|control|hybrid|hop|execution) ;;
  *)
    echo "ERROR: invalid --receptor-type '${RECEPTOR_TYPE}'." >&2
    echo "Valid: control, hybrid, hop, execution" >&2
    exit 2
    ;;
esac

# Default mesh role from nodetype when inventory does not set receptor_type.
if [[ -z "${RECEPTOR_TYPE}" ]]; then
  case "${NODETYPE}" in
    automationcontroller) RECEPTOR_TYPE="hybrid" ;;
    execution_nodes)      RECEPTOR_TYPE="execution" ;;
    hop_nodes)            RECEPTOR_TYPE="hop" ;;
  esac
fi

# ----------------------------- expected secrets ----------------------------
# Podman secrets created by the containerized installer, grouped by component.
# Validated per node type below. 'database' secrets live on the node hosting
# the managed PostgreSQL; on a node using an external/remote DB they will be
# absent (and reported as FAIL) — move them out of the group for that topology.
SECRETS_DATABASE=(postgresql_admin_password)
SECRETS_GATEWAY=(gateway_secret_key gateway_db_password gateway_admin_password gateway_redis_url)
SECRETS_CONTROLLER=(controller_channels controller_resource_server controller_postgres controller_secret_key)
SECRETS_EDA=(eda_resource_server eda_secret_key eda_admin_password eda_db_password)
SECRETS_HUB=(hub_secret_key hub_settings hub_database_fields hub_resource_server)

# ----------------------------- output helpers ------------------------------
if [[ "${USE_COLOR}" -eq 1 && -t 1 ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BOLD=""; C_RST=""
fi

section() { printf '\n%s== %s ==%s\n' "${C_BOLD}${C_BLU}" "$1" "${C_RST}"; }
subsection() { printf '\n%s%s%s\n' "${C_BOLD}" "$1" "${C_RST}"; }
pass()    { printf '  %s[ PASS ]%s %s\n' "${C_GRN}" "${C_RST}" "$1"; PASS_COUNT=$((PASS_COUNT+1)); }
warn()    { printf '  %s[ WARN ]%s %s\n' "${C_YEL}" "${C_RST}" "$1"; WARN_COUNT=$((WARN_COUNT+1)); }
fail()    { printf '  %s[ FAIL ]%s %s\n' "${C_RED}" "${C_RST}" "$1"; FAIL_COUNT=$((FAIL_COUNT+1)); }
info()    { printf '  %s[ INFO ]%s %s\n' "${C_BLU}" "${C_RST}" "$1"; }
detail()  { [[ "${VERBOSE}" -eq 1 ]] && printf '         %s\n' "$1"; return 0; }

have() { command -v "$1" >/dev/null 2>&1; }

# True when this is an external/native PostgreSQL host (not AAP-managed Podman DB).
# Set by --external-db with --nodetype database (playbooks use this for add_host targets).
is_external_database_host() {
  [[ "${NODETYPE}" == "database" && "${EXTERNAL_DB}" -eq 1 ]]
}

# Match a single running container name by extended-regex pattern.
find_container() {
  have podman || return 0
  podman ps --format '{{.Names}}' 2>/dev/null | grep -E "$1" | head -n1
}

# Match all running container names by pattern.
find_containers() {
  have podman || return 0
  podman ps --format '{{.Names}}' 2>/dev/null | grep -E "$1"
}

# Run a command inside a container; prints output, returns its rc.
exec_in() {
  local c="$1"; shift
  podman exec "${c}" "$@" 2>/dev/null
}

# HTTP probe: returns the status code. Any code (even 401/403) proves the
# service is listening and serving HTTP; empty means connection failed.
http_code() {
  curl -sk -o /dev/null -m 10 "${AUTH_ARGS[@]}" -w '%{http_code}' "$1" 2>/dev/null
}

# ----------------------------- prerequisites -------------------------------
# Validate the RPMs the health check depends on are installed BEFORE running
# any checks. 'ss' (iproute), curl, and podman are all required. Aborts early
# if any are missing rather than producing a cascade of broken checks.
check_prerequisites() {
  section "Prerequisites"

  local -a required_cmds=(ss curl)
  local -a required_pkgs=(curl)
  if is_external_database_host; then
    required_cmds+=(psql)
    required_pkgs+=(postgresql)
    info "External/native database host — requiring psql (not Podman)"
  else
    required_cmds+=(podman)
    required_pkgs+=(podman)
  fi

  # Non-RPM host (or rpm not on PATH): fall back to verifying the commands.
  if ! have rpm; then
    warn "rpm unavailable — verifying required commands directly instead of RPMs"
    local missing=0 cmd
    for cmd in "${required_cmds[@]}"; do
      if have "${cmd}"; then pass "Command present: ${cmd}"
      else fail "Required command missing: ${cmd}"; missing=$((missing+1)); fi
    done
    if [[ "${missing}" -gt 0 ]]; then
      printf '\n  %sAborting: required tooling is missing.%s\n' "${C_RED}${C_BOLD}" "${C_RST}"
      summary; exit 1
    fi
    return
  fi

  local missing=0

  # 'ss' is shipped by 'iproute' on RHEL; some distros package it as 'iproute2'.
  if rpm -q iproute >/dev/null 2>&1; then
    pass "RPM installed: $(rpm -q iproute 2>/dev/null | head -n1) (provides ss)"
  elif rpm -q iproute2 >/dev/null 2>&1; then
    pass "RPM installed: $(rpm -q iproute2 2>/dev/null | head -n1) (provides ss)"
  else
    fail "Required RPM not installed: iproute (provides 'ss')"; missing=$((missing+1))
  fi

  local pkg
  for pkg in "${required_pkgs[@]}"; do
    if rpm -q "${pkg}" >/dev/null 2>&1; then
      pass "RPM installed: $(rpm -q "${pkg}" 2>/dev/null | head -n1)"
    elif [[ "${pkg}" == "postgresql" ]] && have psql; then
      # Client-only packages vary (postgresql, postgresql15, etc.); accept psql on PATH.
      pass "Command present: psql ($(command -v psql))"
    else
      fail "Required RPM not installed: ${pkg}"; missing=$((missing+1))
    fi
  done

  if [[ "${missing}" -gt 0 ]]; then
    printf '\n  %sAborting: install the missing RPM(s) before running.%s\n' "${C_RED}${C_BOLD}" "${C_RST}"
    summary; exit 1
  fi
}

# ----------------------------- preflight -----------------------------------
preflight() {
  section "Preflight"

  if is_external_database_host; then
    if ! have psql; then
      fail "psql not found in PATH — required for native/external database checks."
      summary; exit 1
    fi
    local psql_v
    psql_v="$(psql --version 2>/dev/null | head -n1 || echo 'psql')"
    pass "psql present (${psql_v})"
    info "External/native database host — skipping Podman preflight"
    if [[ "$(id -u)" -eq 0 ]]; then
      info "Running as root on external database host"
    else
      pass "Running as non-root user '$(id -un)'"
    fi
    return
  fi

  if ! have podman; then
    fail "podman not found in PATH — cannot inspect containerized AAP."
    summary; exit 1
  fi
  local pv; pv="$(podman version --format '{{.Client.Version}}' 2>/dev/null || echo '?')"
  pass "podman present (client ${pv})"

  # Rootless / runtime-dir context. systemd --user and the rootless podman
  # socket both depend on XDG_RUNTIME_DIR being set for the login session.
  if [[ "$(id -u)" -eq 0 ]]; then
    warn "Running as root. Containerized AAP is usually rootless under the install user — make sure that's intended."
  else
    pass "Running as non-root user '$(id -un)' (expected for rootless install)"
  fi

  if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
    warn "XDG_RUNTIME_DIR is not set — 'systemctl --user' and rootless podman may misbehave. Use a real login session (e.g. 'su - <user>' or 'machinectl shell')."
  else
    detail "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR}"
  fi

  if ! podman info >/dev/null 2>&1; then
    fail "'podman info' failed — Podman engine not reachable for this user."
  else
    local rootless; rootless="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null || echo '?')"
    pass "Podman engine reachable (rootless=${rootless})"
  fi

  # API authentication mode (never print the token itself).
  if [[ "${PREINSTALL}" -eq 0 ]]; then
    if [[ -n "${TOKEN}" ]]; then
      info "API auth: bearer token supplied (source: ${TOKEN_SOURCE})"
      [[ "${TOKEN_SOURCE}" == "cli" ]] && warn "Token passed on the command line is visible in 'ps' / shell history — prefer --token-file or \$AAP_TOKEN."
    else
      info "API auth: none — authenticated endpoints will report as auth-required, not failures."
    fi
  fi
}

# ----------------------------- SELinux -------------------------------------
# Containerized AAP runs rootless Podman; SELinux confinement (container_t +
# correctly labeled volumes) is what keeps the containers isolated. Disabled
# SELinux is unsupported; recent denials are a common root cause of containers
# failing to read mounts/sockets.
check_selinux() {
  section "SELinux"

  if ! have getenforce; then
    fail "getenforce not found — SELinux userspace tooling missing. Containerized AAP requires SELinux enabled (Enforcing)."
    return
  fi

  # Runtime mode.
  local mode; mode="$(getenforce 2>/dev/null)"
  case "${mode}" in
    Enforcing)  pass "Runtime mode: Enforcing" ;;
    Permissive) warn "Runtime mode: Permissive (supported but not recommended — denials are logged, not blocked)" ;;
    Disabled)   fail "Runtime mode: Disabled — unsupported for AAP; container labeling/isolation is off" ;;
    *)          warn "Runtime mode: unknown (${mode:-none})" ;;
  esac

  # Persistent config vs runtime (will the mode survive a reboot?).
  if [[ -r /etc/selinux/config ]]; then
    local cfg; cfg="$(awk -F= '/^[[:space:]]*SELINUX=/{print $2}' /etc/selinux/config 2>/dev/null | tr -d '[:space:]')"
    if [[ -n "${cfg}" ]]; then
      detail "Persistent setting: SELINUX=${cfg} (/etc/selinux/config)"
      if [[ "${mode}" == "Enforcing" && "${cfg}" != "enforcing" ]]; then
        warn "Runtime is Enforcing but config has SELINUX=${cfg} — mode will revert to '${cfg}' on reboot"
      elif [[ "${mode}" == "Disabled" && "${cfg}" == "enforcing" ]]; then
        warn "Config requests enforcing but runtime is Disabled — a relabel + reboot is needed to re-enable"
      fi
    fi
  fi

  # Loaded policy type (should be 'targeted').
  if have sestatus; then
    local pol
    pol="$(sestatus 2>/dev/null | awk -F: '/Loaded policy name/{gsub(/^[ \t]+/,"",$2);print $2}')"
    [[ -z "${pol}" ]] && pol="$(sestatus 2>/dev/null | awk -F: '/Policy from config file/{gsub(/^[ \t]+/,"",$2);print $2}')"
    if [[ "${pol}" == "targeted" ]]; then pass "Loaded policy: targeted"
    elif [[ -n "${pol}" ]]; then warn "Loaded policy: ${pol} (expected 'targeted')"
    fi
  fi

  # container-selinux policy module — required for correct rootless labeling.
  if ! is_external_database_host; then
    if have rpm; then
      if rpm -q container-selinux >/dev/null 2>&1; then
        pass "container-selinux installed ($(rpm -q --qf '%{VERSION}-%{RELEASE}' container-selinux 2>/dev/null))"
      else
        fail "container-selinux not installed — Podman cannot apply container_t / volume labels correctly"
      fi
    fi

    # Confinement actually applied: sample a running container's process label.
    if [[ "${PREINSTALL}" -eq 0 && "${mode}" != "Disabled" ]]; then
      local sample plabel
      sample="$(podman ps --format '{{.Names}}' 2>/dev/null | grep -viE 'receptor' | head -n1)"
      if [[ -n "${sample}" ]]; then
        plabel="$(podman inspect --format '{{.ProcessLabel}}' "${sample}" 2>/dev/null)"
        if echo "${plabel}" | grep -q 'container_t'; then
          pass "Containers confined (sample '${sample}': type $(echo "${plabel}" | cut -d: -f3))"
        elif echo "${plabel}" | grep -qiE 'spc_t|unconfined'; then
          warn "Container '${sample}' label '${plabel}' is privileged/unconfined — verify this is intended"
        elif [[ -z "${plabel}" ]]; then
          warn "Container '${sample}' has no SELinux process label — labeling may be disabled"
        else
          info "Container '${sample}' process label: ${plabel}"
        fi
      fi
    fi
  fi

  # Recent denials — the usual culprit behind 'permission denied' on mounts.
  scan_selinux_denials
}

# Best-effort recent-denial scan. Needs read access to the audit log or the
# journal; degrades to an INFO when the (often rootless) user lacks access.
scan_selinux_denials() {
  local denials="" src="" readable=0

  if have ausearch && { [[ -r /var/log/audit/audit.log ]] || [[ "$(id -u)" -eq 0 ]]; }; then
    readable=1; src="audit log"
    denials="$(ausearch -m AVC,USER_AVC,SELINUX_ERR -ts today 2>/dev/null | grep -iE 'denied' || true)"
  elif have journalctl && journalctl -n0 >/dev/null 2>&1; then
    readable=1; src="journal"
    denials="$(journalctl --since today 2>/dev/null | grep -iE 'avc:[[:space:]]*denied|SELinux is preventing' || true)"
  fi

  if [[ "${readable}" -eq 0 ]]; then
    info "Denial scan skipped — no read access to audit log/journal (run as root, or join the audit/systemd-journal group)."
    return
  fi

  if [[ -n "${denials}" ]]; then
    local count; count="$(echo "${denials}" | grep -c .)"
    warn "${count} recent SELinux denial(s) today (${src}) — investigate: ausearch -m AVC -ts today | audit2why"
    [[ "${VERBOSE}" -eq 1 ]] && echo "${denials}" | tail -n 5 | while read -r l; do detail "${l}"; done
  else
    pass "No SELinux denials recorded today (${src})"
  fi
}

# True when NAME is a non-localhost FQDN (contains a dot, not an IP literal).
hostname_is_fqdn() {
  local name="$1"
  [[ -n "${name}" ]] || return 1
  [[ "${name}" =~ ^[0-9.]+$ || "${name}" == *:* ]] && return 1
  [[ "${name}" == localhost* ]] && return 1
  [[ "${name}" == *.* ]]
}

# ----------------------------- hostname / FQDN -----------------------------
# Every AAP node (controller, gateway, hub, eda, execution) must have a fully
# qualified domain name as its hostname, resolvable across the cluster. The
# script runs per node; this validates the local machine's hostname.
EXPECTED_INSTALL_HOME_ROOT="/opt/AAP"

# Install user home must live under /opt/AAP (site standard for containerized
# installs — keeps AAP data off the default /home volume).
check_install_user_home() {
  section "Install user home directory"

  if is_external_database_host; then
    info "External/native database host — skipping /opt/AAP install-home check"
    return
  fi

  local user home root
  user="$(id -un)"
  home="$(getent passwd "${user}" 2>/dev/null | cut -d: -f6)"
  [[ -z "${home}" ]] && home="${HOME:-}"
  home="${home%/}"
  root="${EXPECTED_INSTALL_HOME_ROOT%/}"

  if [[ -z "${home}" ]]; then
    fail "Could not determine home directory for install user '${user}'"
    return
  fi

  info "Install user '${user}' home directory: ${home}"

  if [[ "${home}" == "${root}" || "${home}" == "${root}/"* ]]; then
    pass "Install user home is under ${root}"
  else
    fail "Install user home is '${home}' — expected under ${root} (e.g. ${root} or ${root}/${user})"
  fi
}

check_hostname() {
  section "Hostname (FQDN)"

  local static fqdn hn is_fqdn=0
  static="$(hostnamectl --static 2>/dev/null)"
  [[ -z "${static}" ]] && static="$(hostname 2>/dev/null)"
  fqdn="$(hostname -f 2>/dev/null)"

  # Cloud images often keep a short static name while hostname -f resolves the
  # internal FQDN — prefer the resolvable FQDN for pass/fail.
  if hostname_is_fqdn "${static}"; then
    hn="${static}"
  elif hostname_is_fqdn "${fqdn}"; then
    hn="${fqdn}"
    [[ -n "${static}" && "${static}" != "${fqdn}" ]] \
      && detail "static='${static}' is not an FQDN — using hostname -f='${fqdn}'"
  else
    hn="${static:-${fqdn}}"
  fi

  if [[ -z "${hn}" ]]; then
    fail "Could not determine the system hostname"
    return
  fi

  if [[ "${hn}" =~ ^[0-9.]+$ || "${hn}" == *:* ]]; then
    fail "Hostname '${hn}' is an IP address — AAP requires an FQDN"
  elif ! hostname_is_fqdn "${hn}"; then
    fail "Hostname '${hn}' is not fully qualified — AAP requires an FQDN (e.g. host.example.com)"
  else
    pass "System hostname is an FQDN: ${hn}"
    is_fqdn=1
  fi

  if [[ -n "${fqdn}" && -n "${static}" && "${static}" != "${fqdn}" && "${hn}" == "${static}" ]]; then
    detail "hostname -f='${fqdn}'"
  elif [[ -z "${fqdn}" ]]; then
    warn "'hostname -f' returned nothing — FQDN cannot be resolved (check /etc/hosts and DNS)"
  elif ! hostname_is_fqdn "${fqdn}"; then
    warn "'hostname -f' is not an FQDN ('${fqdn}') — check /etc/hosts and DNS"
  fi

  # Forward resolution (best-effort), only meaningful once it's a valid FQDN.
  if have getent && [[ "${is_fqdn}" -eq 1 ]]; then
    if getent hosts "${hn}" >/dev/null 2>&1; then
      pass "Hostname '${hn}' resolves"
    else
      warn "Hostname '${hn}' does not resolve via getent — AAP nodes must be resolvable across the cluster"
    fi
  fi
}

# ----------------------------- time sync -----------------------------------
# Clock skew silently breaks TLS validation, OAuth tokens, and the receptor
# mesh — and surfaces as confusing auth/cert errors elsewhere.
check_time_sync() {
  section "Time synchronization"
  if have timedatectl; then
    local synced; synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
    case "${synced}" in
      yes) pass "Clock is NTP-synchronized" ;;
      no)  fail "Clock is NOT NTP-synchronized — skew breaks TLS, tokens, and the receptor mesh" ;;
      *)   info "Could not determine NTP sync state via timedatectl" ;;
    esac
    if [[ "${VERBOSE}" -eq 1 ]] && have chronyc; then
      local off; off="$(chronyc tracking 2>/dev/null | awk -F': ' '/Last offset/{print $2}')"
      [[ -n "${off}" ]] && detail "chrony last offset:${off}"
    fi
  elif have chronyc; then
    if chronyc tracking >/dev/null 2>&1; then pass "chrony is tracking a time source"
    else warn "chronyc present but not tracking a source"; fi
  else
    info "No timedatectl/chronyc found — verify NTP time sync manually"
  fi
}

# ----------------------------- subuid / subgid ------------------------------
# Rootless Podman (and therefore EE execution) needs a subordinate UID/GID
# range for the install user; without it, containers fail to start.
check_subid() {
  section "User namespace mappings (rootless)"
  local u uid f
  u="$(id -un)"; uid="$(id -u)"
  for f in /etc/subuid /etc/subgid; do
    if [[ ! -r "${f}" ]]; then
      info "${f} not readable — cannot verify subordinate ID range for ${u}"
    elif grep -qE "^(${u}|${uid}):" "${f}" 2>/dev/null; then
      pass "${f}: subordinate ID range present for ${u}"
    else
      fail "${f}: no subordinate ID range for ${u} — rootless containers/EEs cannot start"
    fi
  done
}

# ----------------------------- host profile -------------------------------
# Collects a normalized host profile for node reports and cluster consistency
# checks. Emits a machine-readable JSON line for the playbook to parse.
collect_host_profile() {
  local u uid linger pol synced tz root_dev var_dev

  u="$(id -un 2>/dev/null || echo unknown)"
  uid="$(id -u 2>/dev/null || echo unknown)"
  HOST_PROFILE_CPUS="$(nproc 2>/dev/null || echo unknown)"

  if have free; then
    HOST_PROFILE_MEMORY_MB="$(free -m | awk '/^Mem:/{print $2}')"
    HOST_PROFILE_SWAP_TOTAL_MB="$(free -m | awk '/^Swap:/{print $2}')"
  elif [[ -r /proc/meminfo ]]; then
    HOST_PROFILE_MEMORY_MB="$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo)"
    HOST_PROFILE_SWAP_TOTAL_MB="$(awk '/^SwapTotal:/{printf "%d", $2/1024}' /proc/meminfo)"
  else
    HOST_PROFILE_MEMORY_MB="unknown"
    HOST_PROFILE_SWAP_TOTAL_MB="unknown"
  fi

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    HOST_PROFILE_OS="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-unknown}}")"
  else
    HOST_PROFILE_OS="unknown"
  fi

  HOST_PROFILE_KERNEL="$(uname -r 2>/dev/null || echo unknown)"
  HOST_PROFILE_TIMEZONE="unknown"
  HOST_PROFILE_NTP_SYNCHRONIZED="unknown"
  if have timedatectl; then
    HOST_PROFILE_TIMEZONE="$(timedatectl show -p Timezone --value 2>/dev/null || echo unknown)"
    synced="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    [[ -n "${synced}" ]] && HOST_PROFILE_NTP_SYNCHRONIZED="${synced}"
  fi

  if have getenforce; then
    HOST_PROFILE_SELINUX_MODE="$(getenforce 2>/dev/null || echo unknown)"
  else
    HOST_PROFILE_SELINUX_MODE="unknown"
  fi
  HOST_PROFILE_SELINUX_POLICY="unknown"
  if have sestatus; then
    pol="$(sestatus 2>/dev/null | awk -F: '/Loaded policy name/{gsub(/^[ \t]+/,"",$2);print $2}')"
    [[ -z "${pol}" ]] && pol="$(sestatus 2>/dev/null | awk -F: '/Policy from config file/{gsub(/^[ \t]+/,"",$2);print $2}')"
    [[ -n "${pol}" ]] && HOST_PROFILE_SELINUX_POLICY="${pol}"
  fi

  HOST_PROFILE_PODMAN_VERSION="n/a"
  HOST_PROFILE_PODMAN_ROOTLESS="n/a"
  if ! is_external_database_host && have podman; then
    HOST_PROFILE_PODMAN_VERSION="$(podman version --format '{{.Client.Version}}' 2>/dev/null || echo unknown)"
    HOST_PROFILE_PODMAN_ROOTLESS="$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null || echo unknown)"
  fi
  HOST_PROFILE_INSTALL_USER="${u}"

  if is_external_database_host; then
    HOST_PROFILE_SUBUID_CONFIGURED="n/a"
  elif grep -qE "^(${u}|${uid}):" /etc/subuid 2>/dev/null \
     && grep -qE "^(${u}|${uid}):" /etc/subgid 2>/dev/null; then
    HOST_PROFILE_SUBUID_CONFIGURED="yes"
  else
    HOST_PROFILE_SUBUID_CONFIGURED="no"
  fi

  HOST_PROFILE_LINGER_ENABLED="n/a"
  if ! is_external_database_host && have loginctl; then
    linger="$(loginctl show-user "${u}" -p Linger --value 2>/dev/null || true)"
    [[ -n "${linger}" ]] && HOST_PROFILE_LINGER_ENABLED="${linger}"
  elif ! is_external_database_host; then
    HOST_PROFILE_LINGER_ENABLED="unknown"
  fi

  HOST_PROFILE_FS_TYPE_ROOT="unknown"
  HOST_PROFILE_FS_TYPE_VAR="unknown"
  HOST_PROFILE_ROOT_DISK_TOTAL_GB="unknown"
  HOST_PROFILE_STORAGE_ROOT="unknown"
  HOST_PROFILE_STORAGE_VAR="unknown"
  if df -hP / >/dev/null 2>&1; then
    HOST_PROFILE_FS_TYPE_ROOT="$(df -PT / 2>/dev/null | awk 'NR==2{print $2}')"
    HOST_PROFILE_ROOT_DISK_TOTAL_GB="$(df -BG / 2>/dev/null | awk 'NR==2{gsub(/G$/,"",$2); print $2}')"
    HOST_PROFILE_STORAGE_ROOT="$(df -hP / 2>/dev/null | awk 'NR==2{printf "%s total, %s used, %s free (%s)", $2, $3, $4, $5}')"
  fi
  if df -hP /var >/dev/null 2>&1; then
    root_dev="$(df -P / 2>/dev/null | awk 'NR==2{print $1}')"
    var_dev="$(df -P /var 2>/dev/null | awk 'NR==2{print $1}')"
    HOST_PROFILE_FS_TYPE_VAR="$(df -PT /var 2>/dev/null | awk 'NR==2{print $2}')"
    HOST_PROFILE_STORAGE_VAR="$(df -hP /var 2>/dev/null | awk 'NR==2{printf "%s total, %s used, %s free (%s)", $2, $3, $4, $5}')"
    [[ "${var_dev}" == "${root_dev}" ]] && HOST_PROFILE_FS_TYPE_VAR="${HOST_PROFILE_FS_TYPE_ROOT}"
  fi

  if have rpm && rpm -q container-selinux >/dev/null 2>&1; then
    HOST_PROFILE_CONTAINER_SELINUX="$(rpm -q --qf '%{VERSION}-%{RELEASE}' container-selinux 2>/dev/null || echo installed)"
  elif is_external_database_host; then
    HOST_PROFILE_CONTAINER_SELINUX="n/a"
  else
    HOST_PROFILE_CONTAINER_SELINUX="not_installed"
  fi
}

report_host_profile_info() {
  section "Host profile"
  info "CPUs: ${HOST_PROFILE_CPUS} logical core(s)"
  info "Memory: ${HOST_PROFILE_MEMORY_MB} MB total, swap ${HOST_PROFILE_SWAP_TOTAL_MB:-?} MB"
  info "Storage /: ${HOST_PROFILE_STORAGE_ROOT}"
  [[ -n "${HOST_PROFILE_STORAGE_VAR}" && "${HOST_PROFILE_STORAGE_VAR}" != "unknown" ]] \
    && info "Storage /var: ${HOST_PROFILE_STORAGE_VAR}"
  info "OS: ${HOST_PROFILE_OS}"
  info "Kernel: ${HOST_PROFILE_KERNEL}"
  info "Timezone: ${HOST_PROFILE_TIMEZONE}"
  info "SELinux: ${HOST_PROFILE_SELINUX_MODE} (policy ${HOST_PROFILE_SELINUX_POLICY})"
  info "NTP synchronized: ${HOST_PROFILE_NTP_SYNCHRONIZED}"
  info "Podman: ${HOST_PROFILE_PODMAN_VERSION} (rootless=${HOST_PROFILE_PODMAN_ROOTLESS})"
  info "container-selinux: ${HOST_PROFILE_CONTAINER_SELINUX}"
  info "Install user: ${HOST_PROFILE_INSTALL_USER}"
  info "subuid/subgid configured: ${HOST_PROFILE_SUBUID_CONFIGURED}"
  info "systemd user linger: ${HOST_PROFILE_LINGER_ENABLED}"
}

json_escape() {
  local s="${1:-unknown}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "${s}"
}

emit_host_profile_json() {
  collect_host_profile
  printf 'AAP_HEALTHCHECK_PROFILE={"cpus":"%s","memory_mb":"%s","swap_total_mb":"%s","os":"%s","kernel":"%s","timezone":"%s","selinux_mode":"%s","selinux_policy":"%s","ntp_synchronized":"%s","podman_version":"%s","podman_rootless":"%s","install_user":"%s","subuid_configured":"%s","linger_enabled":"%s","fs_type_root":"%s","fs_type_var":"%s","root_disk_total_gb":"%s","storage_root":"%s","storage_var":"%s","container_selinux":"%s"}\n' \
    "$(json_escape "${HOST_PROFILE_CPUS}")" \
    "$(json_escape "${HOST_PROFILE_MEMORY_MB}")" \
    "$(json_escape "${HOST_PROFILE_SWAP_TOTAL_MB}")" \
    "$(json_escape "${HOST_PROFILE_OS}")" \
    "$(json_escape "${HOST_PROFILE_KERNEL}")" \
    "$(json_escape "${HOST_PROFILE_TIMEZONE}")" \
    "$(json_escape "${HOST_PROFILE_SELINUX_MODE}")" \
    "$(json_escape "${HOST_PROFILE_SELINUX_POLICY}")" \
    "$(json_escape "${HOST_PROFILE_NTP_SYNCHRONIZED}")" \
    "$(json_escape "${HOST_PROFILE_PODMAN_VERSION}")" \
    "$(json_escape "${HOST_PROFILE_PODMAN_ROOTLESS}")" \
    "$(json_escape "${HOST_PROFILE_INSTALL_USER}")" \
    "$(json_escape "${HOST_PROFILE_SUBUID_CONFIGURED}")" \
    "$(json_escape "${HOST_PROFILE_LINGER_ENABLED}")" \
    "$(json_escape "${HOST_PROFILE_FS_TYPE_ROOT}")" \
    "$(json_escape "${HOST_PROFILE_FS_TYPE_VAR}")" \
    "$(json_escape "${HOST_PROFILE_ROOT_DISK_TOTAL_GB}")" \
    "$(json_escape "${HOST_PROFILE_STORAGE_ROOT}")" \
    "$(json_escape "${HOST_PROFILE_STORAGE_VAR}")" \
    "$(json_escape "${HOST_PROFILE_CONTAINER_SELINUX}")"
}

# ----------------------------- pre-install state -----------------------------
# Before the AAP installer runs, the install user should have a clean Podman
# state: no running containers, no active AAP quadlets, and linger enabled.
# Podman storage must also be empty of leftovers equivalent to what
# `podman system reset -f` removes (containers, pods, images, volumes,
# non-default networks, build cache, machines).
check_preinstall_state() {
  section "Install readiness"

  if is_external_database_host; then
    info "External/native database host — skipping Podman/quadlet pre-install state checks"
    if have psql; then
      pass "psql available for native PostgreSQL checks"
    else
      fail "psql not found — required to validate native PostgreSQL before AAP install"
    fi
    return
  fi

  local u linger units secrets leftover
  local pods images volumes networks machines build_cache dirty=0
  local reset_hint="podman system reset -f"

  u="$(id -un)"
  if ! have loginctl; then
    warn "loginctl not available — cannot verify systemd user linger for ${u}"
  else
    linger="$(loginctl show-user "${u}" -p Linger --value 2>/dev/null || true)"
    if [[ "${linger}" == "yes" ]]; then
      pass "systemd user linger enabled for ${u}"
    else
      fail "systemd user linger not enabled for ${u} — run: loginctl enable-linger ${u}"
    fi
  fi

  subsection "Podman storage (must be clean before install)"

  # Containers (running + stopped/created) — reset removes all.
  leftover="$(podman ps -a --format '{{.Names}}' 2>/dev/null || true)"
  if [[ -n "${leftover}" ]]; then
    dirty=1
    fail "Podman container(s) present — remove before install (or: ${reset_hint}):"
    while read -r n; do [[ -n "${n}" ]] && detail "  ${n}"; done <<< "${leftover}"
  else
    pass "No podman containers (running or stopped)"
  fi

  # Pods
  if podman pod ps >/dev/null 2>&1; then
    pods="$(podman pod ps --format '{{.Name}}' 2>/dev/null || true)"
    if [[ -n "${pods}" ]]; then
      dirty=1
      fail "Podman pod(s) present — remove before install (or: ${reset_hint}):"
      while read -r n; do [[ -n "${n}" ]] && detail "  ${n}"; done <<< "${pods}"
    else
      pass "No podman pods"
    fi
  fi

  # Images
  images="$(podman images -q 2>/dev/null || true)"
  if [[ -n "${images}" ]]; then
    dirty=1
    local img_count
    img_count="$(printf '%s\n' "${images}" | grep -c . || true)"
    fail "${img_count} podman image(s) present — remove before install (or: ${reset_hint})"
    if [[ "${VERBOSE}" -eq 1 ]]; then
      podman images --format '{{.Repository}}:{{.Tag}} ({{.ID}})' 2>/dev/null \
        | while read -r i; do [[ -n "${i}" ]] && detail "  ${i}"; done
    fi
  else
    pass "No podman images"
  fi

  # Volumes
  volumes="$(podman volume ls -q 2>/dev/null || true)"
  if [[ -n "${volumes}" ]]; then
    dirty=1
    fail "Podman volume(s) present — remove before install (or: ${reset_hint}):"
    while read -r n; do [[ -n "${n}" ]] && detail "  ${n}"; done <<< "${volumes}"
  else
    pass "No podman volumes"
  fi

  # Networks — reset removes all except defaults recreated on next use.
  # Ignore built-in/default names that appear on a clean system.
  networks="$(podman network ls --format '{{.Name}}' 2>/dev/null \
    | grep -vE '^(podman|host|none|pasta|slirp4netns)$' || true)"
  if [[ -n "${networks}" ]]; then
    dirty=1
    fail "Non-default podman network(s) present — remove before install (or: ${reset_hint}):"
    while read -r n; do [[ -n "${n}" ]] && detail "  ${n}"; done <<< "${networks}"
  else
    pass "No non-default podman networks"
  fi

  # Build cache (shown by podman system df when present)
  if podman system df >/dev/null 2>&1; then
    build_cache="$(podman system df 2>/dev/null | awk 'BEGIN{IGNORECASE=1} $1=="Build" && $2=="Cache"{print $3; exit}')"
    if [[ -z "${build_cache}" || "${build_cache}" == "0" || "${build_cache}" == "0B" || "${build_cache}" == "0b" ]]; then
      pass "No podman build cache"
    else
      dirty=1
      fail "Podman build cache present (total ${build_cache}) — clear before install (or: ${reset_hint})"
    fi
  fi

  # Machines (mostly irrelevant on server installs, but covered by reset)
  if podman machine list -q >/dev/null 2>&1; then
    machines="$(podman machine list -q 2>/dev/null || true)"
    if [[ -n "${machines}" ]]; then
      dirty=1
      fail "Podman machine(s) present — remove before install (or: ${reset_hint}):"
      while read -r n; do [[ -n "${n}" ]] && detail "  ${n}"; done <<< "${machines}"
    else
      pass "No podman machines"
    fi
  fi

  if [[ "${dirty}" -eq 1 ]]; then
    info "To wipe all Podman storage for this user: ${reset_hint}"
  else
    pass "Podman storage is clean (equivalent to post '${reset_hint}')"
  fi

  if have systemctl; then
    units="$(systemctl --user list-units --type=service --state=active --no-legend 2>/dev/null \
      | awk '{print $1}' | grep -iE 'automation|receptor|postgres|redis|pulp|gateway|eda' || true)"
    if [[ -n "${units}" ]]; then
      fail "Active AAP-related systemd --user units detected — stop before install:"
      while read -r unit; do [[ -n "${unit}" ]] && detail "  ${unit}"; done <<< "${units}"
    else
      pass "No active AAP-related systemd --user units"
    fi
  else
    info "systemctl not available; skipping AAP unit check"
  fi

  # Secrets are not always listed in `podman system reset` docs, but leftover
  # installer secrets will conflict with a fresh AAP install.
  if podman secret ls >/dev/null 2>&1; then
    secrets="$(podman secret ls --format '{{.Name}}' 2>/dev/null || true)"
    if [[ -n "${secrets}" ]]; then
      fail "Podman secret(s) present — remove before install (podman secret rm -a):"
      while read -r s; do [[ -n "${s}" ]] && detail "  ${s}"; done <<< "${secrets}"
    else
      pass "No podman secrets present"
    fi
  fi
}

# ----------------------------- common checks -------------------------------
# Site default / inventory-driven HTTP timeout (cascades into Nginx/Envoy).
EXPECTED_CLIENT_REQUEST_TIMEOUT_DEFAULT=300
EXPECTED_HUB_SHARED_DATA_MOUNT_OPTS='rw,sync,hard,noatime,vers=4.1,context="system_u:object_r:container_file_t:s0"'

# Convert Nginx/Envoy timeout literals (300s, 300, 300000ms) to integer seconds.
timeout_to_seconds() {
  local raw="${1:-}" val unit
  raw="$(printf '%s' "${raw}" | tr -d '[:space:];')"
  [[ -z "${raw}" ]] && return 1
  if [[ "${raw}" =~ ^([0-9]+)(ms|s|m|h)?$ ]]; then
    val="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[2]:-s}"
    case "${unit}" in
      ms) printf '%s' "$((val / 1000))" ;;
      s|"") printf '%s' "${val}" ;;
      m) printf '%s' "$((val * 60))" ;;
      h) printf '%s' "$((val * 3600))" ;;
      *) return 1 ;;
    esac
    return 0
  fi
  return 1
}

# Verify client_request_timeout cascaded into ~/aap Nginx/Envoy configs.
# AAP derives inner timeouts downward from client_request_timeout:
#   Envoy request_timeout (+ gRPC auth) < client_request_timeout
#   Nginx/uWSGI read timeouts <= Envoy request_timeout
# So values below the inventory setting are expected; values above it are not.
# Scans only Nginx/Envoy-style config paths — excludes Controller/EDA/Hub
# project SCM and runtime data trees (e.g. */projects/*, */eda/data/*) that may
# define unrelated request_timeout variables.
# Runs for every node type; WARN when this host has no timeout configs.
check_client_request_timeout() {
  [[ "${PREINSTALL}" -eq 1 ]] && return 0

  section "client_request_timeout configuration"

  local expected found_any=0 too_high="" sample=""
  local aap_root conf_file line key val secs max_found=0
  # Installer default for client_request_timeout is 30s; used to detect stale configs.
  local installer_default=30

  expected="${client_request_timeout:-}"
  if [[ -z "${expected}" || ! "${expected}" =~ ^[0-9]+$ ]]; then
    expected="${EXPECTED_CLIENT_REQUEST_TIMEOUT_DEFAULT}"
    info "client_request_timeout not in environment — expecting site default ${expected}s"
  else
    info "Inventory client_request_timeout=${expected}s (inner Nginx/Envoy timeouts are derived and may be lower)"
  fi

  aap_root="${HOME}/aap"
  if [[ ! -d "${aap_root}" ]]; then
    warn "No ${aap_root} directory — cannot verify client_request_timeout on this node (${NODETYPE})"
    return 0
  fi

  while IFS= read -r conf_file; do
    [[ -f "${conf_file}" ]] || continue
    while IFS= read -r line; do
      key=""; val=""
      if [[ "${line}" =~ proxy_read_timeout[[:space:]]+([^[:space:];]+) ]]; then
        key="proxy_read_timeout"; val="${BASH_REMATCH[1]}"
      elif [[ "${line}" =~ uwsgi_read_timeout[[:space:]]+([^[:space:];]+) ]]; then
        key="uwsgi_read_timeout"; val="${BASH_REMATCH[1]}"
      elif [[ "${line}" =~ request_timeout:[[:space:]]*([^[:space:]\"]+) ]]; then
        key="request_timeout"; val="${BASH_REMATCH[1]%\}}"
        val="${val%\'}"
        val="${val%,}"
      else
        continue
      fi
      secs="$(timeout_to_seconds "${val}" || true)"
      [[ -z "${secs}" || ! "${secs}" =~ ^[0-9]+$ ]] && continue
      found_any=1
      sample="${sample:+${sample}; }${key}=${val} (${conf_file#"${HOME}/"})"
      if [[ "${secs}" -gt "${max_found}" ]]; then
        max_found="${secs}"
      fi
      if [[ "${secs}" -gt "${expected}" ]]; then
        too_high="${too_high:+${too_high}; }${key}=${val} in ${conf_file#"${HOME}/"}"
      fi
    done < <(grep -Eih 'proxy_read_timeout|uwsgi_read_timeout|request_timeout' "${conf_file}" 2>/dev/null || true)
  done < <(
    # Prune component project SCM and runtime data trees so unrelated
    # request_timeout vars (Ansible/EDA projects, job artifacts) are ignored.
    find "${aap_root}" \
      \( \
        -path '*/projects' -o -path '*/projects/*' -o \
        -path '*/job_execution' -o -path '*/job_execution/*' -o \
        -path '*/collections' -o -path '*/collections/*' -o \
        -path '*/.git' -o -path '*/.git/*' -o \
        -path '*/eda/data' -o -path '*/eda/data/*' -o \
        -path '*/eda/projects' -o -path '*/eda/projects/*' -o \
        -path '*/controller/data' -o -path '*/controller/data/*' -o \
        -path '*/hub/data' -o -path '*/hub/data/*' \
      \) -prune -o \
      -type f \( \
        -path '*/nginx/*' -o \
        -path '*/envoy/*' -o \
        -path '*/gateway*proxy/*' -o \
        -name '*.conf' \
      \) -print 2>/dev/null
  )

  if [[ -n "${too_high}" ]]; then
    fail "Timeout directive(s) under ${aap_root} exceed client_request_timeout=${expected}s (cascade broken): ${too_high}"
  elif [[ "${found_any}" -eq 0 ]]; then
    warn "No Nginx/Envoy timeout directives found under ${aap_root} on this ${NODETYPE} node"
  elif [[ "${expected}" -gt "${installer_default}" && "${max_found}" -le "${installer_default}" ]]; then
    warn "Timeouts under ${aap_root} look like installer defaults (max ${max_found}s) while client_request_timeout=${expected}s — re-run the installer after raising the inventory value. Found: ${sample}"
  else
    pass "Timeout directives under ${aap_root} respect cascade (all <= client_request_timeout=${expected}s; max observed ${max_found}s)"
    detail "${sample}"
  fi
}

# Optional fio IOPS probe (opt-in via --check-iops / AAP_HEALTHCHECK_CHECK_IOPS).
# Per-host System resources check only. FAIL when measured IOPS < MIN_DISK_IOPS.
check_disk_iops() {
  [[ "${CHECK_IOPS}" -eq 1 ]] || return 0

  if is_external_database_host; then
    info "External/native database host — skipping disk IOPS probe"
    return 0
  fi
  if [[ "${NODETYPE}" == "hop_nodes" || "${RECEPTOR_TYPE}" == "hop" ]]; then
    info "Hop node — skipping disk IOPS probe"
    return 0
  fi

  if ! have fio; then
    warn "fio not installed — cannot measure disk IOPS (install fio, or omit --check-iops)"
    return 0
  fi

  local probe_dir="${HOME:-/tmp}"
  [[ -d "${probe_dir}" && -w "${probe_dir}" ]] || probe_dir="/tmp"
  local probe_file json_file
  probe_file="$(mktemp "${probe_dir}/aap-iops.XXXXXX" 2>/dev/null || mktemp "/tmp/aap-iops.XXXXXX")"
  json_file="${probe_file}.json"
  # fio --filename creates/uses the file; remove any empty mktemp stub first.
  rm -f "${probe_file}"

  local fio_rc=0 measured="" fio_err=""
  # Prefer an async engine when it actually works. io_uring is often listed but
  # blocked for unprivileged users (EPERM on io_queue_init) — fall back to sync.
  local -a fio_engine=()
  local enghelp candidate
  enghelp="$(fio --enghelp 2>/dev/null | sed 's/^[[:space:]]*//' || true)"
  for candidate in io_uring libaio; do
    grep -qx "${candidate}" <<<"${enghelp}" || continue
    if fio --name=aap-iops-probe --filename="${probe_file}" \
        --ioengine="${candidate}" --rw=read --bs=4k --iodepth=1 --numjobs=1 \
        --size=4k --runtime=1 --time_based --direct=1 \
        --output-format=normal >/dev/null 2>&1; then
      fio_engine=(--ioengine="${candidate}")
      rm -f "${probe_file}"
      break
    fi
    rm -f "${probe_file}"
  done
  # Write JSON to a file: fio may print a non-JSON "note:" line on stdout.
  fio_err="$(fio --name=aap-iops \
    --filename="${probe_file}" \
    "${fio_engine[@]}" \
    --rw="${IOPS_RW}" \
    --bs="${IOPS_BS}" \
    --iodepth="${IOPS_IODEPTH}" \
    --numjobs="${IOPS_NUMJOBS}" \
    --size="${IOPS_SIZE}" \
    --runtime="${IOPS_RUNTIME}" \
    --time_based \
    --direct=1 \
    --group_reporting \
    --output-format=json \
    --output="${json_file}" 2>&1 >/dev/null)" || fio_rc=$?
  rm -f "${probe_file}"

  if [[ "${fio_rc}" -ne 0 ]]; then
    rm -f "${json_file}"
    fio_err="$(printf '%s' "${fio_err}" | tr '\n' ' ' | sed 's/[[:space:]]\+/ /g' | cut -c1-200)"
    if [[ -n "${fio_err}" ]]; then
      fail "fio failed (rc=${fio_rc}) during disk IOPS probe: ${fio_err}"
    else
      fail "fio failed (rc=${fio_rc}) during disk IOPS probe"
    fi
    return 0
  fi
  if [[ ! -s "${json_file}" ]]; then
    rm -f "${json_file}"
    fail "fio produced no JSON output during disk IOPS probe"
    return 0
  fi
  if ! have python3; then
    rm -f "${json_file}"
    fail "python3 not available — cannot parse fio JSON for disk IOPS"
    return 0
  fi

  # fio sometimes prefixes JSON with a "note:" line; parse from the first '{'.
  measured="$(python3 -c '
import json, sys
rw = (sys.argv[1] or "randread").lower()
path = sys.argv[2]
try:
    raw = open(path, "r", encoding="utf-8", errors="replace").read()
    start = raw.find("{")
    if start < 0:
        sys.exit(2)
    job = (json.loads(raw[start:]).get("jobs") or [{}])[0]
except Exception:
    sys.exit(2)
read_iops = float((job.get("read") or {}).get("iops") or 0)
write_iops = float((job.get("write") or {}).get("iops") or 0)
if rw in ("randwrite", "write"):
    print(int(round(write_iops)))
elif rw in ("randrw", "rw", "readwrite"):
    print(int(round(read_iops + write_iops)))
else:
    print(int(round(read_iops)))
' "${IOPS_RW}" "${json_file}" 2>/dev/null)" || measured=""
  rm -f "${json_file}"

  if [[ -z "${measured}" || ! "${measured}" =~ ^[0-9]+$ ]]; then
    fail "could not parse fio JSON output for disk IOPS"
    return 0
  fi

  if [[ "${measured}" -ge "${MIN_DISK_IOPS}" ]]; then
    pass "Disk IOPS ~${measured} on ${probe_dir} (${IOPS_RW}, ${IOPS_RUNTIME}s) — meets ${MIN_DISK_IOPS} minimum"
  else
    fail "Disk IOPS ~${measured} on ${probe_dir} (${IOPS_RW}, ${IOPS_RUNTIME}s) — below ${MIN_DISK_IOPS} IOPS minimum required for AAP"
  fi
}

common_checks() {
  check_hostname
  check_install_user_home
  check_time_sync
  if is_external_database_host; then
    info "External/native database host — skipping rootless subuid/subgid checks"
  else
    check_subid
  fi

  section "System resources"

  # Memory
  if have free; then
    local mem; mem="$(free -m | awk '/^Mem:/{printf "%d", $7}')"  # available MB
    if [[ -n "${mem}" && "${mem}" -lt 1024 ]]; then
      fail "Low available memory: ${mem} MB free"
    else
      pass "Available memory: ${mem} MB"
    fi
  fi

  # Load average vs core count
  if [[ -r /proc/loadavg ]]; then
    local la cores; la="$(awk '{print $1}' /proc/loadavg)"
    cores="$(nproc 2>/dev/null || echo 1)"
    info "Load average (1m): ${la} over ${cores} core(s)"
  fi

  # Disk space on key paths. Podman graphroot is where images/containers live.
  local graphroot=""
  if ! is_external_database_host && have podman; then
    graphroot="$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null)"
  fi
  local paths=(/ /var "${HOME}")
  [[ -n "${graphroot}" ]] && paths+=("${graphroot}")
  local seen=""
  for p in "${paths[@]}"; do
    [[ -d "${p}" ]] || continue
    case " ${seen} " in *" ${p} "*) continue ;; esac
    seen="${seen} ${p}"
    local usep; usep="$(df -P "${p}" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
    [[ -z "${usep}" ]] && continue
    if   [[ "${usep}" -ge 90 ]]; then fail "Disk ${p} is ${usep}% full"
    elif [[ "${usep}" -ge 80 ]]; then warn "Disk ${p} is ${usep}% full"
    else pass "Disk ${p} at ${usep}%"
    fi
  done

  check_disk_iops

  check_selinux

  check_client_request_timeout

  if [[ "${PREINSTALL}" -eq 1 ]]; then
    check_preinstall_state
  elif is_external_database_host; then
    info "External/native database host — skipping Podman container, secret, and AAP unit checks"
  else
    section "Systemd user units (AAP quadlets)"
    if have systemctl; then
      local failed
      failed="$(systemctl --user --failed --no-legend 2>/dev/null | awk '{print $1}')"
      if [[ -n "${failed}" ]]; then
        fail "Failed systemd --user units detected:"
        while read -r u; do [[ -n "${u}" ]] && printf '           - %s\n' "${u}"; done <<< "${failed}"
      else
        pass "No failed systemd --user units"
      fi
      if [[ "${VERBOSE}" -eq 1 ]]; then
        detail "AAP-related units:"
        systemctl --user list-units --type=service --no-legend 2>/dev/null \
          | grep -iE 'automation|receptor|postgres|redis|pulp|gateway|eda' \
          | while read -r line; do detail "  ${line}"; done
      fi
    else
      info "systemctl not available; skipping unit check"
    fi

    section "Containers"
    local total running
    total="$(podman ps -a --format '{{.Names}}' 2>/dev/null | grep -c . || true)"
    running="$(podman ps    --format '{{.Names}}' 2>/dev/null | grep -c . || true)"
    if [[ "${total}" -eq 0 ]]; then
      fail "No containers found at all — is this node provisioned?"
    else
      info "${running}/${total} containers running"
    fi

    # Containers that exist but are not running.
    local stopped
    stopped="$(podman ps -a --filter 'status=exited' --filter 'status=created' \
                --format '{{.Names}} ({{.Status}})' 2>/dev/null)"
    if [[ -n "${stopped}" ]]; then
      while read -r line; do [[ -n "${line}" ]] && fail "Not running: ${line}"; done <<< "${stopped}"
    else
      [[ "${total}" -gt 0 ]] && pass "No exited/created (stopped) containers"
    fi

    # Unhealthy containers (those with a healthcheck reporting unhealthy).
    local unhealthy
    unhealthy="$(podman ps --format '{{.Names}} {{.Status}}' 2>/dev/null | grep -i 'unhealthy' || true)"
    if [[ -n "${unhealthy}" ]]; then
      while read -r line; do [[ -n "${line}" ]] && fail "Unhealthy: ${line}"; done <<< "${unhealthy}"
    else
      pass "No containers reporting (unhealthy)"
    fi

    # Restart loops.
    while read -r name; do
      [[ -z "${name}" ]] && continue
      local rc; rc="$(podman inspect --format '{{.RestartCount}}' "${name}" 2>/dev/null || echo 0)"
      [[ -z "${rc}" ]] && rc=0
      if [[ "${rc}" -ge 5 ]]; then warn "${name} has restarted ${rc} times (possible crash loop)"; fi
    done <<< "$(podman ps --format '{{.Names}}' 2>/dev/null)"

    if [[ "${VERBOSE}" -eq 1 ]]; then
      detail "Full container list:"
      podman ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' 2>/dev/null \
        | while read -r line; do detail "  ${line}"; done
    fi

    section "Podman secrets"
    # Required secrets are validated per node type with 'podman secret exists'
    # (exit 0 = present). Secret-key mismatches/absences cause Fernet InvalidToken
    # errors on gateway preference init, so each expected secret must be present.
    if podman secret ls >/dev/null 2>&1; then
      local total_secrets
      total_secrets="$(podman secret ls --format '{{.Name}}' 2>/dev/null | grep -c . || true)"
      info "${total_secrets} podman secret(s) defined for this user"
      [[ "${VERBOSE}" -eq 1 ]] && podman secret ls --format '{{.Name}}' 2>/dev/null \
        | while read -r s; do detail "  ${s}"; done
      validate_secrets
    else
      fail "Cannot enumerate podman secrets for this user — secret validation skipped"
    fi

    scan_logs_common
  fi

  collect_host_profile
  report_host_profile_info
}

# Validate the podman secrets expected for this node type. Uses
# 'podman secret exists NAME'; ONLY exit code 0 counts as present.
validate_secrets() {
  # The database-admin secret only exists when AAP manages a local PostgreSQL;
  # with an external database it is absent by design, so drop it in that mode.
  local -a dbg=()
  if [[ "${DB_EXTERNAL}" -eq 1 ]]; then
    info "Database is external — not requiring ${SECRETS_DATABASE[*]} (managed outside AAP)"
  else
    dbg=("${SECRETS_DATABASE[@]}")
  fi

  local -a expected=()
  case "${NODETYPE}" in
    automationgateway)        expected=("${dbg[@]}" "${SECRETS_GATEWAY[@]}") ;;
    automationcontroller)     expected=("${dbg[@]}" "${SECRETS_CONTROLLER[@]}") ;;
    automationhub)            expected=("${dbg[@]}" "${SECRETS_HUB[@]}") ;;
    automationeda|automationedacontroller)
                              expected=("${dbg[@]}" "${SECRETS_EDA[@]}") ;;
    execution_nodes)
      info "Execution nodes carry no application secrets (Receptor uses TLS certs) — no podman secrets to validate."
      return ;;
    hop_nodes)
      info "Hop nodes carry no application secrets (Receptor uses TLS certs) — no podman secrets to validate."
      return ;;
    database)
      expected=("${SECRETS_DATABASE[@]}") ;;
    redis)
      info "Dedicated Redis hosts carry no application podman secrets — no podman secrets to validate."
      return ;;
    aio)        expected=("${dbg[@]}" "${SECRETS_GATEWAY[@]}" \
                          "${SECRETS_CONTROLLER[@]}" "${SECRETS_EDA[@]}" "${SECRETS_HUB[@]}") ;;
  esac

  local s missing=0
  for s in "${expected[@]}"; do
    if podman secret exists "${s}" >/dev/null 2>&1; then
      pass "Secret present: ${s}"
    else
      fail "Secret MISSING: ${s} ('podman secret exists ${s}' returned non-zero)"
      missing=$((missing+1))
    fi
  done
  [[ "${missing}" -eq 0 && "${#expected[@]}" -gt 0 ]] \
    && info "All ${#expected[@]} expected secret(s) for nodetype '${NODETYPE}' are present"
}

# Scan logs of all AAP-ish containers for error signatures.
scan_logs_common() {
  section "Log error scan (last ${LOG_LINES} lines/container)"
  local pattern='error|critical|traceback|fatal|invalidtoken|connection refused|could not connect'
  local any=0
  local max_display=5
  [[ "${VERBOSE}" -eq 1 ]] && max_display=20

  while read -r c; do
    [[ -z "${c}" ]] && continue
    local log matching hits shown line
    log="$(podman logs --tail "${LOG_LINES}" "${c}" 2>&1)"
    matching="$(printf '%s\n' "${log}" | grep -iE "${pattern}" || true)"
    [[ -z "${matching}" ]] && continue
    hits="$(printf '%s\n' "${matching}" | grep -c . || true)"
    any=1
    warn "${c}: ${hits} error-like line(s) in recent logs"
    shown=0
    while IFS= read -r line; do
      [[ -z "${line}" ]] && continue
      [[ "${shown}" -ge "${max_display}" ]] && break
      if [[ "${#line}" -gt 300 ]]; then
        line="${line:0:297}..."
      fi
      printf '         %s\n' "${line}"
      shown=$((shown + 1))
    done <<< "${matching}"
    if [[ "${hits}" -gt "${max_display}" ]]; then
      if [[ "${VERBOSE}" -eq 1 ]]; then
        info "${c}: showing ${max_display} of ${hits} matching line(s)"
      else
        info "${c}: showing ${max_display} of ${hits} matching line(s) — use --verbose for more"
      fi
    fi
  done <<< "$(find_containers 'automation|gateway|controller|pulp|hub|receptor|postgres|redis|eda')"
  [[ "${any}" -eq 0 ]] && pass "No error-like log lines found in recent output"
}

# ----------------------------- shared probes -------------------------------
redis_ping_check() {
  local c="${1:-}"
  if [[ -n "${c}" ]] && exec_in "${c}" redis-cli ping 2>/dev/null | grep -qiE '^PONG'; then
    pass "Redis container responding to PING (${c})"
    return 0
  fi
  if have redis-cli && [[ -n "${REDIS_HOST}" ]]; then
    if redis-cli -h "${REDIS_HOST}" -p "${REDIS_PORT}" ping 2>/dev/null | grep -qiE '^PONG'; then
      pass "External Redis responding to PING at ${REDIS_HOST}:${REDIS_PORT}"
      return 0
    fi
    warn "Redis at ${REDIS_HOST}:${REDIS_PORT} reachable but PING did not return PONG"
    return 1
  fi
  info "redis-cli not available — TCP reachability only for Redis"
  return 0
}

check_redis_cluster_bus() {
  [[ "${REDIS_MODE}" != "cluster" ]] && return 0
  if have ss && port_listening 16379; then
    pass "Redis cluster bus listening on 16379/tcp"
  else
    fail "REDIS_MODE=cluster but cluster bus 16379/tcp not listening"
  fi
}

check_redis() {
  local c; c="$(find_container 'redis')"

  if [[ -n "${c}" && "${REDIS_EXTERNAL}" -eq 0 ]]; then
    pass "Redis container present (${c})"
    redis_ping_check "${c}"
    if [[ "${REDIS_MODE}" == "cluster" ]]; then
      check_redis_cluster_bus
    elif have ss && port_listening 16379; then
      info "Redis cluster bus 16379/tcp listening — REDIS_MODE is not cluster"
    fi
    return
  fi

  info "Redis is external/managed (REDIS_MODE=${REDIS_MODE})"
  if [[ -n "${REDIS_HOST}" ]]; then
    check_tcp_reachable "External Redis" "${REDIS_HOST}" "${REDIS_PORT}"
    redis_ping_check ""
  elif [[ "${REDIS_MODE}" == "standalone" ]]; then
    warn "No Redis host resolved — for REDIS_MODE=standalone the installer defaults to the first [automationgateway] host"
  else
    info "Set inventory gateway_redis_host, eda_redis_host, redis_host, [redis] hosts, or pass --redis-host HOST[:PORT]"
  fi
}

check_redis_placement() {
  local strays
  strays="$(find_containers 'gateway|controller|pulp|hub|eda|postgres|receptor' || true)"
  if [[ -n "${strays}" ]]; then
    warn "Found non-Redis service containers on dedicated Redis host:"
    echo "${strays}" | while read -r s; do [[ -n "${s}" ]] && printf '           - %s\n' "${s}"; done
  else
    pass "No misplaced AAP application containers on Redis host"
  fi
}

check_redis_node() {
  section "Dedicated Redis host role checks"

  local c; c="$(find_container 'redis')"
  if [[ -n "${c}" ]]; then
    pass "Redis container present (${c})"
  else
    fail "No Redis container found on dedicated Redis host"
    return
  fi

  check_redis_placement

  if have ss && port_listening "${REDIS_PORT}"; then
    pass "Listening on ${REDIS_PORT}/tcp (Redis)"
  else
    fail "Not listening on ${REDIS_PORT}/tcp (Redis required for nodetype 'redis')"
  fi

  redis_ping_check "${c}"

  if [[ "${REDIS_MODE}" == "cluster" ]]; then
    check_redis_cluster_bus
  else
    info "Redis mode: ${REDIS_MODE}"
    if have ss && port_listening 16379; then
      info "Redis cluster bus 16379/tcp listening — REDIS_MODE is not cluster"
    fi
  fi
}

# External/managed databases configured with admin credentials are provisioned
# by the installer — skip settings, hstore, owner, and privilege validation then.
pg_skip_provisioned_db_checks() {
  [[ -n "$(pg_admin_username)" && -n "$(pg_admin_password)" ]]
}

pg_should_check_all_databases() {
  case "${NODETYPE}" in
    automationgateway|aio|database) return 0 ;;
    *) return 1 ;;
  esac
}

pg_maybe_check_version() {
  case "${NODETYPE}" in
    automationgateway|aio|database) pg_check_version ;;
  esac
}

pg_maybe_check_all_aap_databases() {
  [[ "${AAP_ALL_DBS_CHECKED}" -eq 1 ]] && return 0
  pg_should_check_all_databases || return 0
  [[ "${PG_EXEC_MODE}" != "host" && "${PG_EXEC_MODE}" != "container" && "${PG_EXEC_MODE}" != "local" ]] && return 0

  section "PostgreSQL AAP component databases"
  pg_check_all_aap_databases
  AAP_ALL_DBS_CHECKED=1
}

check_postgres() {
  if [[ "${SKIP_POSTGRES}" -eq 1 ]]; then
    info "PostgreSQL checks skipped (--skip-postgres / AAP_HEALTHCHECK_SKIP_POSTGRES)"
    return 0
  fi

  section "PostgreSQL"

  if ! pg_init_context; then
    return
  fi

  if ! pg_check_ready; then
    return
  fi

  pg_maybe_check_version
  if pg_skip_provisioned_db_checks; then
    info "PostgreSQL admin credentials supplied — skipping server settings, hstore, database owner, and privilege checks"
  else
    pg_check_server_settings
  fi
  pg_check_component_database
  if pg_should_check_hstore && ! pg_skip_provisioned_db_checks; then
    pg_check_hstore_extension
  fi
  pg_maybe_check_all_aap_databases
}

# Default component database/user names for containerized AAP when inventory vars
# are not supplied (installer-managed databases). PAH uses 'pulp'; override with
# hub_pg_database / hub_pg_username in inventory when customized.
pg_default_database() {
  case "${1}" in
    automationgateway)        printf '%s' "gateway" ;;
    automationcontroller)     printf '%s' "awx" ;;
    automationhub)            printf '%s' "pulp" ;;
    automationeda|automationedacontroller) printf '%s' "eda" ;;
    *)                        printf '%s' "postgres" ;;
  esac
}

pg_default_username() {
  pg_default_database "${1}"
}

# Resolve execution mode and connection parameters for PostgreSQL probes.
pg_init_context() {
  PG_EXEC_MODE=""
  PG_CONTAINER="$(find_container 'postgres')"

  if [[ "${NODETYPE}" == "database" ]]; then
    pg_resolve_port
    PG_USERNAME="$(pg_admin_username)"
    [[ -z "${PG_USERNAME}" ]] && PG_USERNAME="postgres"
    [[ -z "${PG_PASSWORD}" ]] && PG_PASSWORD="$(pg_admin_password)"
    PG_DATABASE="postgres"
    # External/native DB hosts (no AAP Podman postgres) always use local psql.
    if is_external_database_host; then
      if ! have psql; then
        fail "psql not found — required for native/external database host checks"
        return 1
      fi
      PG_EXEC_MODE="local"
      info "PostgreSQL mode: native/external server (psql on localhost:${DB_PORT})"
      return 0
    fi
    if [[ -n "${PG_CONTAINER}" ]]; then
      PG_EXEC_MODE="container"
      info "PostgreSQL mode: dedicated database host (${PG_CONTAINER})"
      return 0
    fi
    if have psql; then
      PG_EXEC_MODE="local"
      info "PostgreSQL mode: native/local server on database host"
      return 0
    fi
    fail "No PostgreSQL container or local psql client found on database host"
    return 1
  fi

  local db_user db_name
  db_name="${PG_DATABASE}"
  db_user="${PG_USERNAME}"
  [[ -z "${db_name}" ]] && db_name="$(pg_default_database "${NODETYPE}")"
  [[ -z "${db_user}" ]] && db_user="$(pg_default_username "${NODETYPE}")"
  PG_DATABASE="${db_name}"
  PG_USERNAME="${db_user}"

  if [[ -n "${PG_CONTAINER}" && "${EXTERNAL_DB}" -eq 0 ]]; then
    PG_EXEC_MODE="container"
    info "PostgreSQL mode: installer-managed container (${PG_CONTAINER})"
    return 0
  fi

  if [[ -n "${DB_HOST}" ]]; then
    if have psql; then
      PG_EXEC_MODE="host"
      info "PostgreSQL mode: external/customer-provided (${DB_HOST}:${DB_PORT})"
      return 0
    fi
    info "No local PostgreSQL container and 'psql' not on PATH — TCP reachability only"
    info "Install the PostgreSQL client (postgresql) or run this check from the database host"
    check_tcp_reachable "External PostgreSQL" "${DB_HOST}" "${DB_PORT}"
    return 1
  fi

  if [[ -n "${PG_CONTAINER}" ]]; then
    PG_EXEC_MODE="container"
    info "PostgreSQL mode: local container (${PG_CONTAINER})"
    return 0
  fi

  info "No PostgreSQL target — set inventory *_pg_host or pass --db-host HOST[:PORT]"
  return 1
}

# Run psql and print the first field of the first row (-Atqc).
pg_run_sql() {
  local sql="$1"
  local db="${2:-postgres}"
  local user="${3:-}"
  local out rc=0 pass=""

  [[ -z "${user}" ]] && user="${PG_USERNAME:-postgres}"

  local admin_user admin_pass
  admin_user="$(pg_admin_username)"
  admin_pass="$(pg_admin_password)"
  [[ -z "${admin_user}" ]] && admin_user="postgres"

  if [[ "${user}" == "postgres" || ( -n "${admin_user}" && "${user}" == "${admin_user}" ) ]]; then
    pass="${admin_pass}"
    [[ -z "${pass}" ]] && pass="${PG_PASSWORD}"
  else
    pass="${PG_PASSWORD}"
  fi

  if [[ "${PG_EXEC_MODE}" == "container" && -n "${PG_CONTAINER}" ]]; then
    if [[ -n "${pass}" ]]; then
      out="$(exec_in "${PG_CONTAINER}" env PGPASSWORD="${pass}" \
        psql -v ON_ERROR_STOP=1 -h localhost -p 5432 -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    else
      out="$(exec_in "${PG_CONTAINER}" psql -v ON_ERROR_STOP=1 -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    fi
  elif [[ "${PG_EXEC_MODE}" == "local" ]]; then
    if [[ -n "${pass}" ]]; then
      out="$(PGPASSWORD="${pass}" psql -v ON_ERROR_STOP=1 -h localhost -p "${DB_PORT}" \
        -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    else
      out="$(psql -v ON_ERROR_STOP=1 -h localhost -p "${DB_PORT}" \
        -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    fi
  elif [[ "${PG_EXEC_MODE}" == "host" && -n "${DB_HOST}" ]]; then
    if [[ -n "${pass}" ]]; then
      out="$(PGPASSWORD="${pass}" psql -v ON_ERROR_STOP=1 -h "${DB_HOST}" -p "${DB_PORT}" \
        -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    else
      out="$(psql -v ON_ERROR_STOP=1 -h "${DB_HOST}" -p "${DB_PORT}" \
        -U "${user}" -d "${db}" -Atqc "${sql}" 2>/dev/null)" || rc=$?
    fi
  else
    return 1
  fi

  if [[ ${rc} -eq 0 ]]; then
    printf '%s' "${out}"
    return 0
  fi
  return ${rc}
}

# Run SQL as a specific component user/password (restores PG_* afterward).
pg_run_sql_as() {
  local user="$1" pass="$2" db="$3" sql="$4"
  local saved_user="${PG_USERNAME}" saved_pass="${PG_PASSWORD}" out rc=0

  PG_USERNAME="${user}"
  PG_PASSWORD="${pass}"
  out="$(pg_run_sql "${sql}" "${db}" "${user}")" || rc=$?
  PG_USERNAME="${saved_user}"
  PG_PASSWORD="${saved_pass}"

  if [[ ${rc} -eq 0 ]]; then
    printf '%s' "${out}"
    return 0
  fi
  return ${rc}
}

pg_check_ready() {
  if [[ "${PG_EXEC_MODE}" == "container" && -n "${PG_CONTAINER}" ]]; then
    if exec_in "${PG_CONTAINER}" pg_isready -q >/dev/null 2>&1; then
      pass "PostgreSQL (${PG_CONTAINER}) accepting connections (pg_isready)"
      local conns max_conn
      conns="$(pg_run_sql 'SELECT count(*) FROM pg_stat_activity;' postgres postgres 2>/dev/null)"
      max_conn="$(pg_run_sql 'SHOW max_connections;' postgres postgres 2>/dev/null)"
      if [[ "${conns}" =~ ^[0-9]+$ && "${max_conn}" =~ ^[0-9]+$ ]]; then
        info "Active backends: ${conns} / ${max_conn} max_connections"
      elif [[ "${VERBOSE}" -eq 1 && -n "${conns}" ]]; then
        detail "Active backends: ${conns}"
      fi
      return 0
    fi
    fail "PostgreSQL (${PG_CONTAINER}) not ready (pg_isready failed)"
    return 1
  fi

  if [[ "${PG_EXEC_MODE}" == "local" ]]; then
    if have pg_isready && pg_isready -q -h localhost -p "${DB_PORT}" 2>/dev/null; then
      pass "Local PostgreSQL accepting connections (pg_isready on localhost:${DB_PORT})"
    elif pg_run_sql 'SELECT 1;' postgres postgres >/dev/null 2>&1; then
      pass "Local PostgreSQL accepting SQL connections on localhost:${DB_PORT}"
    else
      fail "Local PostgreSQL not ready on localhost:${DB_PORT}"
      return 1
    fi
    local conns max_conn
    conns="$(pg_run_sql 'SELECT count(*) FROM pg_stat_activity;' postgres postgres 2>/dev/null)"
    max_conn="$(pg_run_sql 'SHOW max_connections;' postgres postgres 2>/dev/null)"
    if [[ "${conns}" =~ ^[0-9]+$ && "${max_conn}" =~ ^[0-9]+$ ]]; then
      info "Active backends: ${conns} / ${max_conn} max_connections"
    elif [[ "${VERBOSE}" -eq 1 && -n "${conns}" ]]; then
      detail "Active backends: ${conns}"
    fi
    return 0
  fi

  if [[ "${PG_EXEC_MODE}" == "host" && -n "${DB_HOST}" ]]; then
    if ! have timeout; then
      warn "Cannot probe PostgreSQL readiness without 'timeout' — attempting SQL connect"
    elif ! timeout 5 bash -c "exec 3<>/dev/tcp/${DB_HOST}/${DB_PORT}" 2>/dev/null; then
      fail "External PostgreSQL ${DB_HOST}:${DB_PORT} not reachable (TCP)"
      return 1
    fi
    if [[ -n "${PG_PASSWORD}" ]] \
        && pg_run_sql 'SELECT 1;' "${PG_DATABASE}" "${PG_USERNAME}" >/dev/null 2>&1; then
      pass "External PostgreSQL ${DB_HOST}:${DB_PORT} accepting SQL for '${PG_USERNAME}@${PG_DATABASE}'"
      return 0
    fi
    if pg_run_sql 'SELECT 1;' postgres postgres >/dev/null 2>&1; then
      pass "External PostgreSQL ${DB_HOST}:${DB_PORT} accepting SQL connections"
      return 0
    fi
    if [[ -n "${PG_PASSWORD}" ]]; then
      fail "PostgreSQL ${DB_HOST}:${DB_PORT} reachable but SQL auth/connect failed for user '${PG_USERNAME}' database '${PG_DATABASE}'"
    else
      fail "PostgreSQL ${DB_HOST}:${DB_PORT} reachable but SQL connect failed — pass --pg-username/--pg-password or set inventory *_pg_* variables"
    fi
    return 1
  fi

  return 1
}

# Convert PostgreSQL memory settings (e.g. 128MB, 16384kB) to megabytes (integer).
pg_setting_to_mb() {
  local val="$1" n u
  val="$(echo "${val}" | tr -d '[:space:]')"
  if [[ "${val}" =~ ^([0-9]+)([kKmMgG]?[bB]?)$ ]]; then
    n="${BASH_REMATCH[1]}"
    u="${BASH_REMATCH[2],,}"
    case "${u}" in
      ""|b)   echo $(( (n + 1048575) / 1048576 )) ;;
      kb)     echo $(( (n * 1024 + 1048575) / 1048576 )) ;;
      mb)     echo "${n}" ;;
      gb)     echo $(( n * 1024 )) ;;
      *)      echo "" ;;
    esac
    return 0
  fi
  if [[ "${val}" =~ ^[0-9]+$ ]]; then
    # SHOW may return 8kB blocks for some settings on older displays; treat as kB.
    echo $(( (val * 8 + 1048575) / 1048576 ))
    return 0
  fi
  echo ""
}

pg_host_mem_mb() {
  if have free; then
    free -m | awk '/^Mem:/{print $2}'
    return 0
  fi
  if [[ -r /proc/meminfo ]]; then
    awk '/^MemTotal:/{printf "%d\n", $2/1024}' /proc/meminfo
    return 0
  fi
  echo ""
}

# Strict PostgreSQL tuning validation applies on dedicated DB hosts (and aio
# with a local PostgreSQL container) where host RAM matches the database server.
pg_should_validate_tuning() {
  case "${NODETYPE}" in
    database) return 0 ;;
    aio) [[ "${PG_EXEC_MODE}" == "container" && -n "${PG_CONTAINER}" ]] && return 0 ;;
  esac
  return 1
}

pg_float_near() {
  awk -v a="$1" -v b="$2" 'BEGIN{
    if ((a+0) == 0 && (b+0) == 0) exit 0
    d = (a+0) - (b+0); if (d < 0) d = -d
    if (d <= 0.05 * ((a+0) > (b+0) ? (a+0) : (b+0)) + 0.0001) exit 0
    exit 1
  }'
}

# Compare memory settings with a relative tolerance band (percent of expected).
# Prints: 0=match, 1=warn, 2=fail
pg_memory_tolerance_rc() {
  local actual="$1" expected="$2" warn_pct="${3:-5}" fail_pct="${4:-10}"
  local diff max_warn max_fail
  if [[ ! "${actual}" =~ ^[0-9]+$ || ! "${expected}" =~ ^[0-9]+$ || "${expected}" -eq 0 ]]; then
    echo 2
    return 0
  fi
  diff=$(( actual > expected ? actual - expected : expected - actual ))
  max_warn=$(( expected * warn_pct / 100 )); [[ "${max_warn}" -lt 1 ]] && max_warn=1
  max_fail=$(( expected * fail_pct / 100 )); [[ "${max_fail}" -lt 1 ]] && max_fail=1
  if [[ "${diff}" -le "${max_warn}" ]]; then echo 0
  elif [[ "${diff}" -le "${max_fail}" ]]; then echo 1
  else echo 2
  fi
}

pg_format_mb() {
  local mb="$1"
  [[ "${mb}" -ge 1024 ]] && printf '%dGB' $(( mb / 1024 )) || printf '%dMB' "${mb}"
}

# Validate a server setting against Red Hat / AAP PostgreSQL tuning guidance.
pg_validate_setting() {
  local name="$1" val="$2"
  local mem_mb max_conn work_mb maint_mb shared_mb expected rc

  if pg_should_validate_tuning; then
    case "${name}" in
      max_connections)
        if [[ "${val}" == "${PG_EXPECTED_MAX_CONNECTIONS}" ]]; then
          pass "max_connections=${val} (expected ${PG_EXPECTED_MAX_CONNECTIONS})"
        else
          fail "max_connections=${val} — expected ${PG_EXPECTED_MAX_CONNECTIONS}"
        fi
        return
        ;;
      effective_io_concurrency)
        if [[ "${val}" == "${PG_EXPECTED_EFFECTIVE_IO_CONCURRENCY}" ]]; then
          pass "effective_io_concurrency=${val} (expected ${PG_EXPECTED_EFFECTIVE_IO_CONCURRENCY})"
        else
          fail "effective_io_concurrency=${val} — expected ${PG_EXPECTED_EFFECTIVE_IO_CONCURRENCY}"
        fi
        return
        ;;
      random_page_cost)
        if pg_float_near "${val}" "${PG_EXPECTED_RANDOM_PAGE_COST}"; then
          pass "random_page_cost=${val} (expected ${PG_EXPECTED_RANDOM_PAGE_COST})"
        else
          fail "random_page_cost=${val} — expected ${PG_EXPECTED_RANDOM_PAGE_COST}"
        fi
        return
        ;;
      shared_buffers)
        mem_mb="$(pg_host_mem_mb)"
        shared_mb="$(pg_setting_to_mb "${val}")"
        expected=$(( mem_mb * PG_EXPECTED_SHARED_BUFFERS_RAM_PCT / 100 ))
        if [[ -z "${mem_mb}" || -z "${shared_mb}" || "${expected}" -eq 0 ]]; then
          warn "shared_buffers=${val} — cannot validate (${PG_EXPECTED_SHARED_BUFFERS_RAM_PCT}% of RAM)"
          return
        fi
        rc="$(pg_memory_tolerance_rc "${shared_mb}" "${expected}")"
        case "${rc}" in
          0) pass "shared_buffers=${val} (~${shared_mb}MB, expected ~$(pg_format_mb "${expected}") = ${PG_EXPECTED_SHARED_BUFFERS_RAM_PCT}% RAM)" ;;
          1) warn "shared_buffers=${val} (~${shared_mb}MB) slightly off expected ~$(pg_format_mb "${expected}") (${PG_EXPECTED_SHARED_BUFFERS_RAM_PCT}% of ${mem_mb}MB RAM)" ;;
          *) fail "shared_buffers=${val} (~${shared_mb}MB) — expected ~$(pg_format_mb "${expected}") (${PG_EXPECTED_SHARED_BUFFERS_RAM_PCT}% of ${mem_mb}MB RAM)" ;;
        esac
        return
        ;;
      work_mem)
        mem_mb="$(pg_host_mem_mb)"
        work_mb="$(pg_setting_to_mb "${val}")"
        expected=$(( mem_mb * PG_EXPECTED_WORK_MEM_RAM_PCT / 100 / PG_EXPECTED_MAX_CONNECTIONS ))
        [[ "${expected}" -lt 1 ]] && expected=1
        if [[ -z "${mem_mb}" || -z "${work_mb}" ]]; then
          warn "work_mem=${val} — cannot validate (${PG_EXPECTED_WORK_MEM_RAM_PCT}% RAM / max_connections)"
          return
        fi
        rc="$(pg_memory_tolerance_rc "${work_mb}" "${expected}")"
        case "${rc}" in
          0) pass "work_mem=${val} (~${work_mb}MB, expected ~$(pg_format_mb "${expected}") = ${PG_EXPECTED_WORK_MEM_RAM_PCT}% RAM / ${PG_EXPECTED_MAX_CONNECTIONS} connections)" ;;
          1) warn "work_mem=${val} (~${work_mb}MB) slightly off expected ~$(pg_format_mb "${expected}")" ;;
          *) fail "work_mem=${val} (~${work_mb}MB) — expected ~$(pg_format_mb "${expected}") (${PG_EXPECTED_WORK_MEM_RAM_PCT}% of ${mem_mb}MB RAM / ${PG_EXPECTED_MAX_CONNECTIONS} max_connections)" ;;
        esac
        return
        ;;
      maintenance_work_mem)
        mem_mb="$(pg_host_mem_mb)"
        maint_mb="$(pg_setting_to_mb "${val}")"
        expected=$(( mem_mb * PG_EXPECTED_MAINTENANCE_WORK_MEM_RAM_PCT / 100 ))
        [[ "${expected}" -lt 1 ]] && expected=1
        if [[ -z "${mem_mb}" || -z "${maint_mb}" ]]; then
          warn "maintenance_work_mem=${val} — cannot validate (${PG_EXPECTED_MAINTENANCE_WORK_MEM_RAM_PCT}% of RAM)"
          return
        fi
        rc="$(pg_memory_tolerance_rc "${maint_mb}" "${expected}")"
        case "${rc}" in
          0) pass "maintenance_work_mem=${val} (~${maint_mb}MB, expected ~$(pg_format_mb "${expected}") = ${PG_EXPECTED_MAINTENANCE_WORK_MEM_RAM_PCT}% RAM)" ;;
          1) warn "maintenance_work_mem=${val} (~${maint_mb}MB) slightly off expected ~$(pg_format_mb "${expected}")" ;;
          *) fail "maintenance_work_mem=${val} (~${maint_mb}MB) — expected ~$(pg_format_mb "${expected}") (${PG_EXPECTED_MAINTENANCE_WORK_MEM_RAM_PCT}% of ${mem_mb}MB RAM)" ;;
        esac
        return
        ;;
    esac
  fi

  case "${name}" in
    password_encryption)
      case "${val}" in
        scram-sha-256) pass "password_encryption is scram-sha-256 (required by AAP)" ;;
        md5)           warn "password_encryption is md5 — AAP requires SCRAM-SHA-256 for new deployments" ;;
        *)             warn "password_encryption is '${val}' — expected scram-sha-256" ;;
      esac
      ;;
    max_connections)
      if [[ "${val}" =~ ^[0-9]+$ && "${val}" -lt "${PG_EXPECTED_MAX_CONNECTIONS}" ]]; then
        warn "max_connections=${val} — dedicated AAP database hosts expect ${PG_EXPECTED_MAX_CONNECTIONS}"
      fi
      ;;
    shared_buffers|work_mem|maintenance_work_mem|random_page_cost|effective_io_concurrency)
      ;;
    config_file|data_directory)
      [[ -z "${val}" ]] && fail "PostgreSQL ${name} is empty"
      ;;
    maintenance_io_concurrency)
      [[ -z "${val}" ]] && warn "PostgreSQL ${name} is empty"
      ;;
  esac
}

pg_check_server_settings() {
  if pg_skip_provisioned_db_checks; then
    return 0
  fi

  local setting val
  local -a settings=(
    config_file
    data_directory
    max_connections
    password_encryption
    shared_buffers
    work_mem
    maintenance_work_mem
    random_page_cost
    effective_io_concurrency
    maintenance_io_concurrency
  )

  for setting in "${settings[@]}"; do
    val="$(pg_run_sql "SHOW ${setting};" postgres postgres 2>/dev/null)"
    if [[ -z "${val}" ]]; then
      fail "Could not read PostgreSQL setting: ${setting}"
      continue
    fi
    case "${setting}" in
      max_connections|effective_io_concurrency|random_page_cost|shared_buffers|work_mem|maintenance_work_mem)
        if pg_should_validate_tuning; then
          pg_validate_setting "${setting}" "${val}"
          continue
        fi
        ;;
    esac
    pass "PostgreSQL ${setting}=${val}"
    pg_validate_setting "${setting}" "${val}"
  done

  # ICU support is required for external databases (Red Hat PostgreSQL requirements).
  if [[ "${PG_EXEC_MODE}" == "host" || "${DB_EXTERNAL}" -eq 1 ]] || is_external_database_host; then
    local icu_count
    icu_count="$(pg_run_sql "SELECT count(*) FROM pg_collation WHERE collprovider = 'i' AND collname ILIKE '%icu' LIMIT 5;" postgres postgres 2>/dev/null)"
    if [[ "${icu_count}" =~ ^[0-9]+$ && "${icu_count}" -gt 0 ]]; then
      pass "PostgreSQL ICU collations available (${icu_count} sample(s))"
    elif [[ -n "${icu_count}" ]]; then
      fail "PostgreSQL ICU support not detected — required for AAP external databases"
    else
      warn "Could not verify PostgreSQL ICU support"
    fi
  fi
}

pg_check_component_database() {
  [[ -z "${PG_DATABASE}" || -z "${PG_USERNAME}" ]] && return 0

  local exists
  exists="$(pg_run_sql "SELECT 1 FROM pg_database WHERE datname='${PG_DATABASE//\'/\'\'}' LIMIT 1;" postgres postgres 2>/dev/null)"
  if [[ "${exists}" != "1" ]]; then
    fail "Database '${PG_DATABASE}' does not exist on the server (pre-create or verify inventory *_pg_database)"
    return 1
  fi
  pass "Database '${PG_DATABASE}' exists"

  if pg_run_sql 'SELECT 1;' "${PG_DATABASE}" "${PG_USERNAME}" >/dev/null 2>&1; then
    pass "User '${PG_USERNAME}' can connect to database '${PG_DATABASE}'"
  elif [[ -n "${PG_PASSWORD}" ]]; then
    fail "User '${PG_USERNAME}' cannot connect to database '${PG_DATABASE}' — check *_pg_username/*_pg_password inventory"
  else
    warn "Cannot verify '${PG_USERNAME}' access to '${PG_DATABASE}' without inventory *_pg_password or --pg-password"
  fi
}

pg_should_check_hstore() {
  case "${NODETYPE}" in
    automationhub|aio|database) return 0 ;;
    *) return 1 ;;
  esac
}

# Hub migrations require the hstore extension (Red Hat PostgreSQL requirements).
# Database name: hub_pg_database from inventory, else default 'pulp'.
pg_check_hstore_extension() {
  if pg_skip_provisioned_db_checks; then
    return 0
  fi

  local hub_db hub_user
  hub_db="$(pg_component_setting hub database)"
  hub_user="$(pg_component_setting hub username)"
  if [[ "${NODETYPE}" == "automationhub" ]]; then
    [[ -n "${PG_DATABASE}" ]] && hub_db="${PG_DATABASE}"
    [[ -n "${PG_USERNAME}" ]] && hub_user="${PG_USERNAME}"
  fi

  local installed avail_name avail_default avail_installed
  installed="$(pg_run_sql "SELECT extversion FROM pg_extension WHERE extname='hstore';" "${hub_db}" "${hub_user}" 2>/dev/null)"
  if [[ -n "${installed}" ]]; then
    pass "hstore extension installed in '${hub_db}' (version ${installed})"
    return 0
  fi

  # Fall back to superuser/postgres catalog if component user cannot read extensions.
  installed="$(pg_run_sql "SELECT extversion FROM pg_extension WHERE extname='hstore';" "${hub_db}" postgres 2>/dev/null)"
  if [[ -n "${installed}" ]]; then
    pass "hstore extension installed in '${hub_db}' (version ${installed})"
    return 0
  fi

  avail_name="$(pg_run_sql "SELECT name FROM pg_available_extensions WHERE name='hstore';" "${hub_db}" postgres 2>/dev/null)"
  if [[ "${avail_name}" != "hstore" ]]; then
    fail "hstore extension not available on PostgreSQL server — install postgresql-contrib (required for Automation Hub)"
    return 1
  fi

  avail_default="$(pg_run_sql "SELECT default_version FROM pg_available_extensions WHERE name='hstore';" "${hub_db}" postgres 2>/dev/null)"
  avail_installed="$(pg_run_sql "SELECT installed_version FROM pg_available_extensions WHERE name='hstore';" "${hub_db}" postgres 2>/dev/null)"
  if [[ -n "${avail_installed}" && "${avail_installed}" != "null" ]]; then
    pass "hstore available and installed in '${hub_db}' (version ${avail_installed})"
    return 0
  fi

  fail "hstore is available (default ${avail_default:-?}) but NOT installed in '${hub_db}' — run: CREATE EXTENSION hstore;"
}

# Installer defaults for component DB names/users. Inventory *_pg_database /
# *_pg_username override these (e.g. hub_pg_database for a non-default PAH DB).
pg_default_for_component() {
  local component="$1" field="$2" val=""
  case "${field}" in
    database)
      case "${component}" in
        gateway)    printf '%s' 'gateway' ;;
        controller) printf '%s' 'awx' ;;
        hub)        printf '%s' 'pulp' ;;
        eda)        printf '%s' 'eda' ;;
      esac
      ;;
    username)
      pg_default_for_component "${component}" database
      ;;
  esac
}

# Resolve component PG setting: inventory ${component}_pg_${field}, else default.
pg_component_setting() {
  local component="$1" field="$2" default_val="" val=""
  local varname="${component}_pg_${field}"
  val="${!varname:-}"
  if [[ -n "${val}" ]]; then
    printf '%s' "${val}"
    return 0
  fi
  default_val="$(pg_default_for_component "${component}" "${field}")"
  printf '%s' "${default_val}"
}

pg_check_version() {
  local ver major
  ver="$(pg_run_sql 'SHOW server_version;' postgres postgres 2>/dev/null)"
  [[ -z "${ver}" ]] && { warn "Could not read PostgreSQL server_version"; return; }
  major="${ver%%.*}"
  if [[ "${major}" =~ ^[0-9]+$ && "${major}" -ge 15 ]]; then
    pass "PostgreSQL version ${ver} (AAP 2.6 requires 15+)"
  else
    fail "PostgreSQL version '${ver}' — AAP 2.6 requires PostgreSQL 15 or newer"
  fi
}

pg_check_connection_limits() {
  local max_conn active pct reserved
  max_conn="$(pg_run_sql 'SHOW max_connections;' postgres postgres 2>/dev/null)"
  active="$(pg_run_sql "SELECT count(*) FROM pg_stat_activity WHERE pid <> pg_backend_pid();" postgres postgres 2>/dev/null)"
  reserved="$(pg_run_sql "SELECT setting::int FROM pg_settings WHERE name='superuser_reserved_connections';" postgres postgres 2>/dev/null)"

  if [[ ! "${max_conn}" =~ ^[0-9]+$ || ! "${active}" =~ ^[0-9]+$ ]]; then
    warn "Could not evaluate PostgreSQL connection usage"
    return
  fi

  [[ ! "${reserved}" =~ ^[0-9]+$ ]] && reserved=3
  pct=$(( active * 100 / max_conn ))
  if [[ "${active}" -ge $(( max_conn - reserved )) ]]; then
    fail "PostgreSQL connection slots nearly exhausted: ${active}/${max_conn} in use (reserved for superuser: ${reserved})"
  elif [[ "${pct}" -ge 90 ]]; then
    warn "PostgreSQL connection usage high: ${active}/${max_conn} (${pct}%)"
  elif [[ "${pct}" -ge 80 ]]; then
    warn "PostgreSQL connection usage elevated: ${active}/${max_conn} (${pct}%)"
  else
    pass "PostgreSQL connection usage healthy: ${active}/${max_conn} (${pct}%)"
  fi
}

pg_check_replication() {
  local role replicas max_lag lag_bytes
  role="$(pg_run_sql "SELECT CASE WHEN pg_is_in_recovery() THEN 'standby' ELSE 'primary' END;" postgres postgres 2>/dev/null)"
  [[ -z "${role}" ]] && { info "Replication status unavailable"; return; }

  if [[ "${role}" == "standby" ]]; then
    pass "PostgreSQL role: standby (recovery mode)"
    lag_bytes="$(pg_run_sql "SELECT COALESCE(pg_last_wal_replay_lsn() - pg_last_wal_receive_lsn(), 0);" postgres postgres 2>/dev/null)"
    if [[ "${lag_bytes}" =~ ^-?[0-9]+$ && "${lag_bytes}" -gt 1048576 ]]; then
      warn "Standby replication replay lag is ${lag_bytes} bytes — investigate streaming replication"
    elif [[ "${lag_bytes}" =~ ^-?[0-9]+$ ]]; then
      pass "Standby replication replay lag is low (${lag_bytes} bytes)"
    fi
    return
  fi

  pass "PostgreSQL role: primary"
  replicas="$(pg_run_sql 'SELECT count(*) FROM pg_stat_replication;' postgres postgres 2>/dev/null)"
  if [[ ! "${replicas}" =~ ^[0-9]+$ ]]; then
    info "Could not read pg_stat_replication"
    return
  fi
  if [[ "${replicas}" -eq 0 ]]; then
    info "No streaming replicas connected (single-node or async replication not configured)"
    return
  fi

  pass "PostgreSQL streaming replication: ${replicas} connected replica(s)"
  max_lag="$(pg_run_sql "SELECT COALESCE(max(pg_wal_lsn_diff(sent_lsn, replay_lsn)), 0) FROM pg_stat_replication;" postgres postgres 2>/dev/null)"
  if [[ "${max_lag}" =~ ^[0-9]+$ ]]; then
    if [[ "${max_lag}" -gt 104857600 ]]; then
      warn "Replica WAL replay lag up to ${max_lag} bytes — investigate replication health"
    else
      pass "Replica WAL replay lag within bounds (max ${max_lag} bytes)"
    fi
  fi
}

pg_check_data_directory_disk() {
  local datadir usep
  datadir="$(pg_run_sql 'SHOW data_directory;' postgres postgres 2>/dev/null)"
  [[ -z "${datadir}" ]] && { info "Could not read PostgreSQL data_directory for disk check"; return; }
  [[ ! -d "${datadir}" ]] && { warn "PostgreSQL data_directory '${datadir}' is not accessible from this host"; return; }

  usep="$(df -P "${datadir}" 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')"
  [[ -z "${usep}" ]] && return
  if   [[ "${usep}" -ge 90 ]]; then fail "PostgreSQL data directory ${datadir} is ${usep}% full"
  elif [[ "${usep}" -ge 80 ]]; then warn "PostgreSQL data directory ${datadir} is ${usep}% full"
  else pass "PostgreSQL data directory ${datadir} at ${usep}%"
  fi
}

pg_check_aap_database_owner() {
  local component="$1" db="$2" user="$3" owner=""

  owner="$(pg_run_sql "SELECT pg_catalog.pg_get_userbyid(d.datdba) FROM pg_catalog.pg_database d WHERE d.datname='${db//\'/\'\'}';" postgres postgres 2>/dev/null)"
  if [[ -z "${owner}" ]]; then
    warn "Could not read owner for database '${db}' (${component})"
    return 1
  fi
  if [[ "${owner}" == "${user}" ]]; then
    pass "Database '${db}' (${component}) owner is '${owner}'"
    return 0
  fi
  fail "Database '${db}' (${component}) owner is '${owner}' — expected '${user}' (${component}_pg_username)"
  return 1
}

# Database-level ALL PRIVILEGES = CONNECT + CREATE + TEMPORARY.
# Run only when postgres_admin_* / postgresql_admin_* are not both set.
pg_check_aap_database_privileges() {
  local component="$1" db="$2" user="$3"
  local row has_connect has_create has_temp missing=""

  row="$(pg_run_sql "SELECT has_database_privilege('${user//\'/\'\'}', '${db//\'/\'\'}', 'CONNECT')::text || ',' || has_database_privilege('${user//\'/\'\'}', '${db//\'/\'\'}', 'CREATE')::text || ',' || has_database_privilege('${user//\'/\'\'}', '${db//\'/\'\'}', 'TEMPORARY')::text;" postgres postgres 2>/dev/null)"
  if [[ -z "${row}" ]]; then
    warn "Could not verify privileges for '${user}' on database '${db}' (${component})"
    return 1
  fi

  IFS=',' read -r has_connect has_create has_temp <<< "${row}"
  [[ "${has_connect}" == "true" ]] || missing="${missing:+${missing}, }CONNECT"
  [[ "${has_create}" == "true" ]] || missing="${missing:+${missing}, }CREATE"
  [[ "${has_temp}" == "true" ]] || missing="${missing:+${missing}, }TEMPORARY"

  if [[ -z "${missing}" ]]; then
    pass "Database '${db}' (${component}) user '${user}' has ALL privileges (CONNECT, CREATE, TEMPORARY)"
    return 0
  fi
  fail "Database '${db}' (${component}) user '${user}' missing privilege(s): ${missing} — expected ALL on this database"
  return 1
}

pg_check_all_aap_databases() {
  local component db user pass exists
  for component in gateway controller hub eda; do
    db="$(pg_component_setting "${component}" database)"
    user="$(pg_component_setting "${component}" username)"
    pass="$(pg_component_setting "${component}" password)"

    exists="$(pg_run_sql "SELECT 1 FROM pg_database WHERE datname='${db//\'/\'\'}' LIMIT 1;" postgres postgres 2>/dev/null)"
    if [[ "${exists}" != "1" ]]; then
      fail "AAP database '${db}' (${component}) does not exist on PostgreSQL server"
      continue
    fi
    pass "AAP database '${db}' (${component}) exists"

    if [[ -n "${pass}" ]] && pg_run_sql_as "${user}" "${pass}" "${db}" 'SELECT 1;' >/dev/null 2>&1; then
      pass "AAP user '${user}' can connect to '${db}' (${component})"
    elif [[ -n "${pass}" ]]; then
      fail "AAP user '${user}' cannot connect to '${db}' (${component}) — check ${component}_pg_password"
    else
      warn "Cannot verify '${user}' access to '${db}' (${component}) without ${component}_pg_password in inventory"
    fi

    if ! pg_skip_provisioned_db_checks; then
      pg_check_aap_database_owner "${component}" "${db}" "${user}"
      pg_check_aap_database_privileges "${component}" "${db}" "${user}"
    fi
  done
}

check_database_placement() {
  local strays
  strays="$(find_containers 'gateway|controller|pulp|hub|eda|redis|receptor' || true)"
  if [[ -n "${strays}" ]]; then
    warn "Found non-database service containers on dedicated database host:"
    echo "${strays}" | while read -r s; do [[ -n "${s}" ]] && printf '           - %s\n' "${s}"; done
  else
    pass "No misplaced AAP application containers on database host"
  fi
}

check_database() {
  if [[ "${SKIP_POSTGRES}" -eq 1 ]]; then
    info "PostgreSQL checks skipped (--skip-postgres / AAP_HEALTHCHECK_SKIP_POSTGRES)"
    return 0
  fi

  section "Dedicated database host role checks"

  if is_external_database_host; then
    if ! have psql; then
      fail "psql not found — required for native/external database host checks"
      return
    fi
    info "External/native PostgreSQL host — using psql (no Podman)"
  else
    local pg; pg="$(find_container 'postgres')"
    if [[ -n "${pg}" ]]; then
      pass "PostgreSQL container present (${pg})"
      check_database_placement
    elif have psql; then
      info "No PostgreSQL container — checking native/local PostgreSQL service"
      if have podman && podman info >/dev/null 2>&1; then
        check_database_placement
      fi
    else
      fail "No PostgreSQL container or psql client found on database host"
      return
    fi
  fi

  if ! pg_init_context; then
    return
  fi
  if ! pg_check_ready; then
    return
  fi

  pg_check_version
  if pg_skip_provisioned_db_checks; then
    info "PostgreSQL admin credentials supplied — skipping server settings, hstore, database owner, and privilege checks"
  else
    pg_check_server_settings
    if pg_should_check_hstore; then
      pg_check_hstore_extension
    fi
  fi
  pg_check_connection_limits
  pg_check_replication
  pg_check_data_directory_disk
  pg_check_all_aap_databases
}

# Generic TCP reachability test (node -> external service, e.g. the 5432/6379
# source flows from Table 4). Uses bash /dev/tcp so no extra client is required.
check_tcp_reachable() {
  local label="$1" host="$2" port="$3"
  if ! have timeout; then
    info "${label} reachability test needs 'timeout' (coreutils) — verify ${host}:${port} manually"
    return
  fi
  if timeout 5 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
    pass "${label} ${host}:${port} reachable from this node (TCP)"
  else
    fail "${label} ${host}:${port} not reachable from this node — check network/firewall and the host"
  fi
}

check_receptor() {
  local c; c="$(find_container 'receptor')"
  if [[ -z "${c}" ]]; then
    fail "No receptor container found"
    return
  fi
  pass "Receptor container present (${c})"
  [[ -n "${RECEPTOR_TYPE}" ]] && info "Mesh node role (receptor_type): ${RECEPTOR_TYPE}"

  check_receptor_listener "${c}"
  check_receptorctl_status "${c}"
  check_receptor_mesh_connections
  check_receptor_mesh_logs "${c}"
}

# Receptor mesh port (Table 4: 27199/tcp on controller, execution, and hop nodes).
check_receptor_listener() {
  local c="${1:-}"
  if have ss && port_listening "${RECEPTOR_PORT}"; then
    pass "Receptor listening on ${RECEPTOR_PORT}/tcp"
    return
  fi
  if [[ -n "${c}" ]] && exec_in "${c}" sh -c "command -v ss >/dev/null && ss -tln 2>/dev/null | awk 'NR>1{print \$4}' | grep -qE '[:.]${RECEPTOR_PORT}\$'" >/dev/null 2>&1; then
    warn "Receptor ${RECEPTOR_PORT}/tcp listening inside ${c} but not on the host — verify firewall/port publish for mesh peers"
    return
  fi
  fail "Receptor not listening on ${RECEPTOR_PORT}/tcp (required for automation mesh)"
}

receptor_find_socket() {
  local c="$1" sock
  for sock in /var/run/receptor/receptor.sock /run/receptor/receptor.sock /var/run/awx-receptor/receptor.sock; do
    if exec_in "${c}" test -S "${sock}" 2>/dev/null; then
      printf '%s' "${sock}"
      return 0
    fi
  done
  return 1
}

check_receptorctl_status() {
  local c="$1" sock="" out="" json="" rc=0 conn_count="" route_count=""
  if ! exec_in "${c}" sh -c 'command -v receptorctl >/dev/null 2>&1'; then
    warn "receptorctl not found in ${c} — skipping mesh status"
    return
  fi
  sock="$(receptor_find_socket "${c}" || true)"
  if [[ -n "${sock}" ]]; then
    out="$(exec_in "${c}" receptorctl --socket "${sock}" status 2>&1)" || rc=$?
    json="$(exec_in "${c}" receptorctl --socket "${sock}" status --json 2>/dev/null || true)"
  else
    out="$(exec_in "${c}" receptorctl status 2>&1)" || rc=$?
    json="$(exec_in "${c}" receptorctl status --json 2>/dev/null || true)"
  fi
  if [[ "${rc}" -ne 0 ]]; then
    fail "receptorctl status failed in ${c}: ${out%%$'\n'*}"
    return
  fi
  pass "receptorctl status succeeded (${c})"
  [[ "${VERBOSE}" -eq 1 && -n "${out}" ]] && printf '%s\n' "${out}" | sed 's/^/         /'

  if [[ -n "${json}" ]] && have python3; then
    read -r conn_count route_count <<< "$(printf '%s' "${json}" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print(""); sys.exit(0)
conns = d.get("Connections") or d.get("connections") or []
routes = d.get("RoutingTable") or d.get("routing_table") or d.get("Routes") or []
if isinstance(conns, dict):
    conns = list(conns.values())
if isinstance(routes, dict):
    routes = list(routes.values())
print(len(conns) if isinstance(conns, list) else 0, len(routes) if isinstance(routes, list) else 0)
' 2>/dev/null)"
    if [[ "${conn_count}" =~ ^[0-9]+$ ]]; then
      if [[ "${conn_count}" -gt 0 ]]; then
        pass "Receptor mesh: ${conn_count} active connection(s) in receptorctl status"
      else
        warn "Receptor mesh: receptorctl reports 0 connections — node may be isolated from peers"
      fi
    fi
    if [[ "${VERBOSE}" -eq 1 && "${route_count}" =~ ^[0-9]+$ && "${route_count}" -gt 0 ]]; then
      detail "Receptor routing table has ${route_count} route(s)"
    fi
  fi
}

# ESTABLISHED TCP sessions on the receptor port indicate active mesh peering.
check_receptor_mesh_connections() {
  if ! have ss; then
    info "ss not available — skipping receptor mesh TCP session check"
    return
  fi
  local established
  established="$(ss -H -tn state established "( sport = :${RECEPTOR_PORT} or dport = :${RECEPTOR_PORT} )" 2>/dev/null | wc -l | tr -d ' ')"
  [[ -z "${established}" ]] && established=0
  if [[ "${established}" -gt 0 ]]; then
    pass "Receptor mesh: ${established} established TCP session(s) on port ${RECEPTOR_PORT}"
    [[ "${VERBOSE}" -eq 1 ]] && ss -tn state established "( sport = :${RECEPTOR_PORT} or dport = :${RECEPTOR_PORT} )" 2>/dev/null \
      | while read -r line; do [[ -n "${line}" ]] && detail "${line}"; done
  else
    warn "No established TCP sessions on receptor port ${RECEPTOR_PORT} — mesh peers may not be connected yet"
  fi
}

check_receptor_mesh_logs() {
  local c="$1"
  local errs
  errs="$(podman logs --tail "${LOG_LINES}" "${c}" 2>&1 \
          | grep -ciE 'connection refused|backoff|failed to connect|tls handshake|no route to host|i/o timeout' || true)"
  if [[ "${errs}" -gt 0 ]]; then
    warn "Receptor log shows ${errs} mesh connection-problem line(s) — check peering/TLS/firewall on ${RECEPTOR_PORT}/tcp"
  else
    pass "No receptor mesh connection-error signatures in recent logs"
  fi
}

# Mesh roles that run Ansible jobs must report capacity > 0 in the controller API.
mesh_role_expects_capacity() {
  case "${1}" in
    hybrid|execution) return 0 ;;
    control|hop)      return 1 ;;
    *)                return 0 ;;
  esac
}

# Validate inventory receptor_type matches how this node is being checked.
validate_mesh_node_role() {
  case "${NODETYPE}" in
    automationcontroller)
      case "${RECEPTOR_TYPE}" in
        hybrid|control) pass "Controller mesh role '${RECEPTOR_TYPE}' matches nodetype automationcontroller" ;;
        hop|execution)  fail "inventory receptor_type='${RECEPTOR_TYPE}' is invalid on an automationcontroller node (expected control or hybrid)" ;;
      esac
      ;;
    execution_nodes)
      [[ "${RECEPTOR_TYPE}" == "execution" ]] \
        && pass "Execution mesh role matches nodetype execution_nodes" \
        || fail "inventory receptor_type='${RECEPTOR_TYPE}' is invalid on an execution node (expected execution)"
      ;;
    hop_nodes)
      [[ "${RECEPTOR_TYPE}" == "hop" ]] \
        && pass "Hop mesh role matches nodetype hop_nodes" \
        || fail "inventory receptor_type='${RECEPTOR_TYPE}' is invalid on a hop node (expected hop)"
      ;;
  esac
}

check_mesh_placement() {
  local strays label="$1"
  strays="$(find_containers 'gateway|controller-web|controller-task|pulp|hub|eda' || true)"
  if [[ -n "${strays}" ]]; then
    warn "Found control-plane containers that do not belong on a ${label} node:"
    echo "${strays}" | while read -r s; do [[ -n "${s}" ]] && printf '           - %s\n' "${s}"; done
  else
    pass "No misplaced control-plane containers on this ${label} node"
  fi
}

# Treat any HTTP status as "service is up"; only no-response is a failure.
# When a token was supplied, a 401/403 means the token itself is the problem.
probe_api() {
  local label="$1" url="$2"
  local code; code="$(http_code "${url}")"
  if [[ -z "${code}" || "${code}" == "000" ]]; then
    fail "${label} unreachable (${url})"
  elif [[ "${code}" =~ ^(200|301|302)$ ]]; then
    pass "${label} responding (HTTP ${code})"
  elif [[ "${code}" =~ ^(401|403)$ ]]; then
    if [[ -n "${TOKEN}" ]]; then
      warn "${label} returned HTTP ${code} despite token — token may be invalid, expired, or lack scope (${url})"
    else
      pass "${label} responding (HTTP ${code}; auth required — pass --token to authenticate)"
    fi
  else
    warn "${label} returned HTTP ${code} (${url})"
  fi
}

# Strip scheme/path/port from API_HOST to get a bare hostname for TLS/SNI.
node_fqdn() {
  hostname -f 2>/dev/null || hostname
}

# Role-local HTTPS base URL. When --api-host was not supplied (still the
# default https://localhost), use this node's FQDN on the component's HTTPS
# port. Each AAP role listens on its own port (443/8443/8444/8445), so probing
# https://localhost without a port only works on the gateway.
effective_api_host() {
  local port="${1:-443}"
  if [[ "${API_HOST}" != "https://localhost" ]]; then
    printf '%s' "${API_HOST}"
    return
  fi
  local h; h="$(node_fqdn)"
  if [[ "${port}" == "443" ]]; then
    printf 'https://%s' "${h}"
  else
    printf 'https://%s:%s' "${h}" "${port}"
  fi
}

api_host_only() {
  if [[ "${API_HOST}" == "https://localhost" ]]; then
    node_fqdn
    return
  fi
  local h="${API_HOST#*://}"; h="${h%%/*}"; h="${h%%:*}"
  printf '%s' "${h}"
}

# Certificate expiry on an HTTPS listener. WARN within `days`, FAIL if expired.
# We curl with -k everywhere, so without this an expiring cert is invisible.
check_cert_expiry() {
  local host="$1" port="$2" label="$3" days="${4:-30}"
  if ! have openssl; then
    info "openssl not available — skipping ${label} certificate check"
    return
  fi
  local raw
  if have timeout; then
    raw="$(echo | timeout 10 openssl s_client -connect "${host}:${port}" -servername "${host}" 2>/dev/null)"
  else
    raw="$(echo | openssl s_client -connect "${host}:${port}" -servername "${host}" 2>/dev/null)"
  fi
  local cert; cert="$(printf '%s' "${raw}" | openssl x509 2>/dev/null)"
  if [[ -z "${cert}" ]]; then
    info "${label}: no certificate retrieved from ${host}:${port} (TLS not exposed there?)"
    return
  fi
  local enddate; enddate="$(printf '%s' "${cert}" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
  if ! printf '%s' "${cert}" | openssl x509 -checkend 0 >/dev/null 2>&1; then
    fail "${label} certificate has EXPIRED (notAfter: ${enddate})"
  elif ! printf '%s' "${cert}" | openssl x509 -checkend "$((days*86400))" >/dev/null 2>&1; then
    warn "${label} certificate expires within ${days} days (notAfter: ${enddate})"
  else
    pass "${label} certificate valid (notAfter: ${enddate})"
  fi
}

# Database migrations applied? After an upgrade, containers come up but the app
# is broken if migrations did not run. Tries candidate manage commands; skips
# (INFO) rather than failing if none is present in the container.
check_migrations() {
  local c="$1" label="$2"; shift 2
  [[ -z "${c}" ]] && return
  local cand cmd=""
  for cand in "$@"; do
    if exec_in "${c}" sh -c "command -v ${cand}" >/dev/null 2>&1; then cmd="${cand}"; break; fi
  done
  if [[ -z "${cmd}" ]]; then
    info "${label}: no management command in ${c} (tried: $*) — migration check skipped"
    return
  fi
  local out; out="$(exec_in "${c}" sh -c "${cmd} showmigrations 2>/dev/null")"
  if [[ -z "${out}" ]]; then
    info "${label}: '${cmd} showmigrations' produced no output — skipped"
    return
  fi
  local unapplied; unapplied="$(printf '%s\n' "${out}" | grep -c '\[ \]' || true)"
  if [[ "${unapplied}" -gt 0 ]]; then
    fail "${label}: ${unapplied} unapplied database migration(s) — run the installer to migrate"
  else
    pass "${label}: all database migrations applied"
  fi
}

# Controller instance + capacity health, which is also the control-plane's view
# of the receptor mesh (every controller/hop/execution node and its capacity).
# Hybrid and execution nodes must have capacity > 0; control and hop nodes may be zero.
check_controller_instances() {
  local url; url="$(effective_api_host "${CONTROLLER_NGINX_HTTPS_PORT}")/api/controller/v2/instances/"
  local code; code="$(http_code "${url}")"
  if [[ "${code}" =~ ^(401|403)$ && -z "${TOKEN}" ]]; then
    info "Instance/mesh detail needs auth — pass --token to validate mesh role and capacity"
    return
  fi
  if ! have python3; then
    info "python3 not available — skipping instance/mesh parsing"
    return
  fi
  local json; json="$(curl -sk -m 10 "${AUTH_ARGS[@]}" "${url}" 2>/dev/null)"
  [[ -z "${json}" ]] && { info "Controller instances: no data returned"; return; }

  local me; me="$(hostname -f 2>/dev/null || hostname 2>/dev/null)"
  local parsed
  parsed="$(printf '%s' "${json}" | python3 -c '
import sys, json
me = sys.argv[1] if len(sys.argv) > 1 else ""
try:
    d = json.load(sys.stdin)
except Exception:
    print("ERR"); sys.exit(0)
res = d.get("results", d if isinstance(d, list) else [])
if not res:
    print("NONE"); sys.exit(0)
for i in res:
    node = i.get("hostname") or i.get("node") or "?"
    print("\t".join([
        str(node),
        str(i.get("node_type", "")),
        str(i.get("enabled")),
        str(i.get("capacity")),
        "1" if me and node == me else "0",
    ]))
' "${me}" 2>/dev/null)"
  case "${parsed}" in
    ERR|"") info "Controller instances: response not parseable"; return ;;
    NONE)   warn "Controller reports no instances"; return ;;
  esac

  local node ntype enabled cap local_n found_local=0 expects_cap=0
  while IFS=$'\t' read -r node ntype enabled cap local_n; do
    [[ -z "${node}" ]] && continue
    local msg="instance ${node} (${ntype}) enabled=${enabled} capacity=${cap}"
    if mesh_role_expects_capacity "${ntype}"; then expects_cap=1; else expects_cap=0; fi
    if [[ "${local_n}" == "1" ]]; then
      found_local=1
      if [[ -n "${RECEPTOR_TYPE}" && "${ntype}" != "${RECEPTOR_TYPE}" ]]; then
        fail "Local ${msg} — controller node_type '${ntype}' does not match inventory receptor_type '${RECEPTOR_TYPE}'"
      elif [[ "${enabled}" != "True" ]]; then
        fail "Local ${msg} — node is DISABLED"
      elif [[ "${expects_cap}" -eq 1 && ( "${cap}" == "0" || "${cap}" == "None" ) ]]; then
        fail "Local ${msg} — ZERO capacity (cannot run jobs)"
      elif [[ "${expects_cap}" -eq 0 ]]; then
        pass "Local ${msg} — ${ntype} node (zero capacity expected)"
      else
        pass "Local ${msg}"
      fi
    else
      if [[ "${enabled}" != "True" ]]; then
        warn "Peer ${msg} — disabled"
      elif [[ "${expects_cap}" -eq 1 && ( "${cap}" == "0" || "${cap}" == "None" ) ]]; then
        warn "Peer ${msg} — no capacity"
      else
        detail "Peer ${msg}"
      fi
    fi
  done <<< "${parsed}"
  [[ "${found_local}" -eq 0 ]] && info "This node's hostname (${me}) was not found in the controller instance list"
}

# ----------------------------- port listeners ------------------------------
# Validates the local listening ports per Table 4 (Network ports and protocols).
# Only the DESTINATION side (a listener) is verifiable locally; outbound/source
# flows (e.g. this node -> external DB) need a reachability test with a target.
# Port 443 anchoring (":443$") deliberately does not match ":8443".
port_listening() {
  local p="$1"
  ss -tln 2>/dev/null | awk 'NR>1{print $4}' | grep -qE "[:.]${p}\$"
}

# check_listen SEVERITY PORT...   (https=fail, http=warn — HTTP is often a
# redirect and may be disabled, HTTPS is required).
check_listen() {
  local sev="$1"; shift
  local p
  for p in "$@"; do
    if port_listening "${p}"; then
      pass "Listening on ${p}/tcp"
    elif [[ "${sev}" == "fail" ]]; then
      fail "Not listening on ${p}/tcp (expected for nodetype '${NODETYPE}')"
    else
      warn "Not listening on ${p}/tcp (expected for nodetype '${NODETYPE}'; may be disabled in config)"
    fi
  done
}

# Pre-install: required AAP ports must be free, not already bound.
check_port_free() {
  local sev="$1"; shift
  local p
  for p in "$@"; do
    if port_listening "${p}"; then
      if [[ "${sev}" == "fail" ]]; then
        fail "Port ${p}/tcp already in use (must be free before install)"
      else
        warn "Port ${p}/tcp already in use (may conflict with install)"
      fi
    else
      pass "Port ${p}/tcp is free"
    fi
  done
}

check_ports_preinstall() {
  if is_external_database_host; then
    subsection "PostgreSQL listener (external/native database):"
  else
    subsection "Required ports (must be free):"
  fi

  case "${NODETYPE}" in
    automationgateway)        check_port_free fail "${GATEWAY_EXTERNAL_HTTPS_PORT}" "${GATEWAY_NGINX_HTTPS_PORT}" ;;
    automationcontroller)     check_port_free fail "${CONTROLLER_NGINX_HTTPS_PORT}" "${RECEPTOR_PORT}"
                              check_port_free warn "${CONTROLLER_NGINX_HTTP_PORT}" ;;
    automationhub)            check_port_free fail "${HUB_NGINX_HTTPS_PORT}"
                              check_port_free warn "${HUB_NGINX_HTTP_PORT}" ;;
    automationeda|automationedacontroller)
                              check_port_free fail "${EDA_NGINX_HTTPS_PORT}"
                              check_port_free warn "${EDA_NGINX_HTTP_PORT}" ;;
    execution_nodes|hop_nodes)
      check_port_free fail "${RECEPTOR_PORT}" ;;
    database)
      if [[ "${SKIP_POSTGRES}" -eq 1 ]]; then
        info "PostgreSQL listener checks skipped (--skip-postgres)"
      elif is_external_database_host; then
        # External/native PostgreSQL must already be listening before AAP install.
        check_database_listener_port
      else
        check_port_free fail "${DB_PORT}"
      fi
      ;;
    redis)
      check_port_free fail "${REDIS_PORT}"
      [[ "${REDIS_MODE}" == "cluster" ]] && check_port_free fail 16379
      ;;
    aio)        check_port_free fail "${GATEWAY_EXTERNAL_HTTPS_PORT}" "${CONTROLLER_NGINX_HTTPS_PORT}" "${HUB_NGINX_HTTPS_PORT}" "${EDA_NGINX_HTTPS_PORT}" "${GATEWAY_NGINX_HTTPS_PORT}" "${RECEPTOR_PORT}"
                check_port_free warn "${CONTROLLER_NGINX_HTTP_PORT}" "${HUB_NGINX_HTTP_PORT}" "${EDA_NGINX_HTTP_PORT}" ;;
  esac
}

# Shared infra (Postgres/Redis): assert only when the container is local. Never
# hard-FAIL — an external/managed DB, a pod-internal bind, or non-clustered
# Redis are all legitimate and would otherwise produce false failures.
check_infra_port() {
  local cpat="$1" port="$2" label="$3"
  local c; c="$(find_container "${cpat}")"
  if [[ -z "${c}" ]]; then
    info "${label} (${port}/tcp): no local ${cpat} container — external/remote, not checked here"
    return
  fi
  if port_listening "${port}"; then
    pass "${label} listening on ${port}/tcp (${c})"
  else
    warn "${label} container present (${c}) but ${port}/tcp not host-listening (may bind pod-internally)"
  fi
}

# Dedicated database hosts: host listener when published; warn (not fail) when
# PostgreSQL runs in a rootless container that binds pod-internally only.
# External/native hosts require a host listener or pg_isready on localhost.
check_database_listener_port() {
  if port_listening "${DB_PORT}"; then
    pass "Listening on ${DB_PORT}/tcp (PostgreSQL)"
    return
  fi
  if ! is_external_database_host; then
    local pg; pg="$(find_container 'postgres')"
    if [[ -n "${pg}" ]]; then
      warn "PostgreSQL container present (${pg}) but ${DB_PORT}/tcp not host-listening (may bind pod-internally)"
      return
    fi
  fi
  if have pg_isready && pg_isready -q -h localhost -p "${DB_PORT}" 2>/dev/null; then
    pass "PostgreSQL accepting connections on localhost:${DB_PORT} (pg_isready)"
    return
  fi
  fail "Not listening on ${DB_PORT}/tcp (PostgreSQL required for nodetype 'database')"
}

check_ports_existing() {
  subsection "Local listeners:"

  # Component NGINX ports (inventory *_nginx_http_port / *_nginx_https_port),
  # gateway external HTTPS (443), and Receptor mesh (27199/tcp by default).
  case "${NODETYPE}" in
    automationgateway)        check_listen fail "${GATEWAY_EXTERNAL_HTTPS_PORT}" "${GATEWAY_NGINX_HTTPS_PORT}" ;;
    automationcontroller)     check_listen fail "${CONTROLLER_NGINX_HTTPS_PORT}" "${RECEPTOR_PORT}"
                              check_listen warn "${CONTROLLER_NGINX_HTTP_PORT}" ;;
    automationhub)            check_listen fail "${HUB_NGINX_HTTPS_PORT}"
                              check_listen warn "${HUB_NGINX_HTTP_PORT}" ;;
    automationeda|automationedacontroller)
                              check_listen fail "${EDA_NGINX_HTTPS_PORT}"
                              check_listen warn "${EDA_NGINX_HTTP_PORT}" ;;
    execution_nodes|hop_nodes)
      if port_listening "${RECEPTOR_PORT}"; then
        pass "Listening on ${RECEPTOR_PORT}/tcp (Receptor mesh)"
      else
        fail "Not listening on ${RECEPTOR_PORT}/tcp (Receptor mesh required for nodetype '${NODETYPE}')"
      fi
      ;;
    database)
      if [[ "${SKIP_POSTGRES}" -eq 1 ]]; then
        info "PostgreSQL listener checks skipped (--skip-postgres)"
      else
        check_database_listener_port
      fi
      ;;
    redis)
      if port_listening "${REDIS_PORT}"; then
        pass "Listening on ${REDIS_PORT}/tcp (Redis)"
      else
        fail "Not listening on ${REDIS_PORT}/tcp (Redis required for nodetype 'redis')"
      fi
      if [[ "${REDIS_MODE}" == "cluster" ]]; then
        if port_listening 16379; then pass "Redis cluster bus listening on 16379/tcp"
        else fail "REDIS_MODE=cluster but cluster bus 16379/tcp not listening"
        fi
      fi
      ;;
    aio)        check_listen fail "${GATEWAY_EXTERNAL_HTTPS_PORT}" "${CONTROLLER_NGINX_HTTPS_PORT}" "${HUB_NGINX_HTTPS_PORT}" "${EDA_NGINX_HTTPS_PORT}" "${GATEWAY_NGINX_HTTPS_PORT}" "${RECEPTOR_PORT}"
                check_listen warn "${CONTROLLER_NGINX_HTTP_PORT}" "${HUB_NGINX_HTTP_PORT}" "${EDA_NGINX_HTTP_PORT}" ;;
  esac

  # PostgreSQL (5432) — dedicated database host must listen; app nodes check only
  # when a local postgres container is present.
  if [[ "${SKIP_POSTGRES}" -eq 0 ]]; then
    case "${NODETYPE}" in
      database|redis)
        ;;
      automationgateway|automationcontroller|automationhub|automationeda|automationedacontroller|aio)
        check_infra_port postgres "${DB_PORT}" "PostgreSQL" ;;
    esac
  else
    info "PostgreSQL infra port checks skipped (--skip-postgres)"
  fi

  # Redis — gateway and EDA are the documented Redis clients; external Redis is
  # validated via TCP/PING rather than a local listener.
  case "${NODETYPE}" in
    automationgateway|automationeda|automationedacontroller|aio)
      if [[ "${REDIS_EXTERNAL}" -eq 1 ]]; then
        if [[ -n "${REDIS_HOST}" ]]; then
          info "Redis (${REDIS_PORT}/tcp): external at ${REDIS_HOST} — host listener not required here"
        else
          info "Redis (${REDIS_PORT}/tcp): external/managed, no REDIS_HOST resolved"
        fi
      else
        check_infra_port redis "${REDIS_PORT}" "Redis"
        local rc; rc="$(find_container redis)"
        if [[ -n "${rc}" ]]; then
          if [[ "${REDIS_MODE}" == "cluster" ]]; then
            if port_listening 16379; then pass "Redis cluster bus listening on 16379/tcp (clustered)"
            else fail "REDIS_MODE=cluster but cluster bus 16379/tcp not listening"
            fi
          elif port_listening 16379; then
            info "Redis cluster bus 16379/tcp not listening — single-node (non-clustered) Redis"
          fi
        fi
      fi
      ;;
  esac
}

check_ports() {
  section "Network (Table 4)"

  if ! have ss; then
    warn "ss (iproute2) not available — cannot validate listening ports"
    return
  fi

  if [[ "${PREINSTALL}" -eq 1 ]]; then
    check_ports_preinstall
  else
    check_ports_existing
  fi
}

# ----------------------------- node: gateway -------------------------------
check_gateway() {
  section "Gateway role checks"

  local gw; gw="$(find_container 'gateway' | grep -viE 'proxy|envoy' | head -n1)"
  [[ -z "${gw}" ]] && gw="$(find_container 'gateway')"
  if [[ -n "${gw}" ]]; then pass "Gateway container present (${gw})"
  else fail "No gateway container found"
  fi

  # Envoy proxy fronts the gateway; confirm its container is running.
  local envoy; envoy="$(find_containers 'gateway|envoy|proxy' | grep -iE 'proxy|envoy' | head -n1)"
  if [[ -n "${envoy}" ]]; then
    pass "Gateway proxy/Envoy container present (${envoy})"
  else
    warn "No Envoy/proxy container matched"
  fi

  probe_api "Gateway API" "$(effective_api_host "${GATEWAY_EXTERNAL_HTTPS_PORT}")/api/gateway/v1/"
  probe_api "Platform login page" "$(effective_api_host "${GATEWAY_EXTERNAL_HTTPS_PORT}")/"

  # TLS cert behind the gateway entry point (we curl -k, so otherwise blind).
  check_cert_expiry "$(api_host_only)" "${GATEWAY_EXTERNAL_HTTPS_PORT}" "Gateway (${GATEWAY_EXTERNAL_HTTPS_PORT})"

  # Gateway must actually proxy to the backends — probe each through it.
  probe_api "Gateway -> Controller route" "$(effective_api_host "${GATEWAY_EXTERNAL_HTTPS_PORT}")/api/controller/v2/ping/"
  probe_api "Gateway -> Hub route"        "$(effective_api_host "${GATEWAY_EXTERNAL_HTTPS_PORT}")/api/galaxy/pulp/api/v3/status/"
  probe_api "Gateway -> EDA route"        "$(effective_api_host "${GATEWAY_EXTERNAL_HTTPS_PORT}")/api/eda/v1/"

  # Fernet / secret-key mismatch surfaces as InvalidToken in gateway logs
  # during initialize_preferences(); call it out specifically.
  if [[ -n "${gw}" ]]; then
    local ft
    ft="$(podman logs --tail "${LOG_LINES}" "${gw}" 2>&1 | grep -ciE 'invalidtoken|fernet|decrypt' || true)"
    if [[ "${ft}" -gt 0 ]]; then
      fail "Gateway log shows ${ft} Fernet/InvalidToken line(s) — likely secret-key mismatch across nodes. Verify *_secret_key vars and podman secrets match."
    else
      pass "No Fernet/InvalidToken signatures in gateway log"
    fi
  fi

  check_migrations "${gw}" "Gateway" aap-gateway-manage gateway-manage
  check_redis
  check_postgres
}

# --------------------------- node: controller ------------------------------
check_controller() {
  section "Controller role checks"

  local web task
  web="$(find_containers 'controller' | grep -iE 'web' | head -n1)"
  task="$(find_containers 'controller' | grep -iE 'task' | head -n1)"
  [[ -n "${web}"  ]] && pass "Controller web container present (${web})"   || warn "No controller web container matched (naming may differ)"
  [[ -n "${task}" ]] && pass "Controller task container present (${task})" || warn "No controller task container matched (naming may differ)"
  if [[ -z "${web}" && -z "${task}" ]]; then
    local anyc; anyc="$(find_container 'controller|awx')"
    [[ -n "${anyc}" ]] && info "Found controller-ish container: ${anyc}" || fail "No controller containers found"
  fi

  # /ping/ is unauthenticated and reports HA instances + capacity.
  local ctrl_api; ctrl_api="$(effective_api_host "${CONTROLLER_NGINX_HTTPS_PORT}")"
  probe_api "Controller API ping" "${ctrl_api}/api/controller/v2/ping/"
  local ping_json
  ping_json="$(curl -sk -m 10 "${AUTH_ARGS[@]}" "${ctrl_api}/api/controller/v2/ping/" 2>/dev/null)"
  if [[ -n "${ping_json}" ]]; then
    if echo "${ping_json}" | grep -qi '"ha"'; then
      detail "Ping payload received"
      [[ "${VERBOSE}" -eq 1 ]] && echo "${ping_json}" | sed 's/^/         /'
    fi
  fi

  # Dispatcher / task processing sanity from task container logs.
  if [[ -n "${task}" ]]; then
    if podman logs --tail "${LOG_LINES}" "${task}" 2>&1 | grep -qiE 'dispatcher|scheduler|running'; then
      pass "Controller task container shows dispatcher/scheduler activity"
    else
      warn "No recent dispatcher/scheduler activity in task logs (may just be idle)"
    fi
  fi

  # Metrics endpoint requires auth (expect 401/403 when unauthenticated).
  probe_api "Controller metrics endpoint" "${ctrl_api}/api/controller/v2/metrics/"

  # TLS cert on the controller's own NGINX listener.
  check_cert_expiry "$(node_fqdn)" "${CONTROLLER_NGINX_HTTPS_PORT}" "Controller (${CONTROLLER_NGINX_HTTPS_PORT})"

  # Instance + mesh role/capacity health (also the control-plane's mesh view).
  validate_mesh_node_role
  check_controller_instances

  # Migrations applied (broken silently after an upgrade if not).
  check_migrations "${task:-${web}}" "Controller" awx-manage

  check_redis
  check_postgres
  check_receptor
}

# ------------------------------ node: hub ----------------------------------
# Shared NFS storage is required for multi-instance Hub with a file backend.
# Only run when inventory has 2+ automationhub hosts, hub_shared_data_path is
# set, and hub_storage_backend is file (default when unset — override explicitly
# e.g. to s3/azure to skip these NFS checks).
hub_nfs_checks_applicable() {
  local hub_count shared_path backend
  hub_count="${AAP_HUB_HOST_COUNT:-0}"
  shared_path="${hub_shared_data_path:-}"
  backend="$(printf '%s' "${hub_storage_backend:-file}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ "${hub_count}" =~ ^[0-9]+$ ]] || hub_count=0
  [[ "${hub_count}" -ge 2 && -n "${shared_path}" && "${backend}" == "file" ]]
}

# Resolve an active NFS mount for hub_shared_data_path (host:dir).
# Prints: TARGET|SOURCE|FSTYPE|OPTIONS  (one line) or empty if not mounted.
hub_nfs_find_mount() {
  local shared_path="${1:-}"
  local path_norm candidate line target source fstype options

  [[ -n "${shared_path}" ]] || return 1
  path_norm="${shared_path%/}"

  if have findmnt; then
    for candidate in "${shared_path}" "${path_norm}" "${path_norm}/"; do
      line="$(findmnt -n -S "${candidate}" -o TARGET,SOURCE,FSTYPE,OPTIONS -P 2>/dev/null | head -n1)"
      [[ -n "${line}" ]] || continue
      target="$(printf '%s\n' "${line}" | sed -n 's/.*TARGET="\([^"]*\)".*/\1/p')"
      source="$(printf '%s\n' "${line}" | sed -n 's/.*SOURCE="\([^"]*\)".*/\1/p')"
      fstype="$(printf '%s\n' "${line}" | sed -n 's/.*FSTYPE="\([^"]*\)".*/\1/p')"
      options="$(printf '%s\n' "${line}" | sed -n 's/.*OPTIONS="\([^"]*\)".*/\1/p')"
      case "${fstype}" in nfs|nfs4)
        printf '%s|%s|%s|%s\n' "${target}" "${source}" "${fstype}" "${options}"
        return 0
        ;;
      esac
    done
  fi

  # Fallback: /proc/mounts (fields: device mountpoint fstype options ...)
  while read -r source target fstype options _; do
    case "${fstype}" in nfs|nfs4) ;; *) continue ;; esac
    if [[ "${source}" == "${shared_path}" || "${source}" == "${path_norm}" || "${source}" == "${path_norm}/" ]]; then
      printf '%s|%s|%s|%s\n' "${target}" "${source}" "${fstype}" "${options}"
      return 0
    fi
  done < /proc/mounts 2>/dev/null

  return 1
}

# Extract NFS protocol version from findmnt/mount options or fstype.
hub_nfs_version_from_mount() {
  local fstype="${1:-}" options="${2:-}"
  local vers

  if [[ "${options}" =~ (^|,)(nfs)?vers=([0-9]+(\.[0-9]+)?) ]]; then
    printf '%s' "${BASH_REMATCH[3]}"
    return 0
  fi
  case "${fstype}" in
    nfs4) printf '4'; return 0 ;;
    nfs)  printf '3'; return 0 ;;  # legacy nfs fstype usually implies v3 when vers unset
  esac
  printf ''
  return 1
}

check_hub_nfs() {
  hub_nfs_checks_applicable || return 0

  subsection "Hub shared NFS storage"

  local shared_path expected_opts
  local mount_line target source fstype options nfs_ver
  local missing_opt="" opt fstab_line fstab_opts unit_file unit_opts persisted=0

  shared_path="${hub_shared_data_path}"
  expected_opts="${hub_shared_data_mount_opts:-${EXPECTED_HUB_SHARED_DATA_MOUNT_OPTS}}"
  info "Multi-Hub inventory (${AAP_HUB_HOST_COUNT} hosts) with hub_shared_data_path=${shared_path}"
  info "Expected mount options: ${expected_opts}"

  if [[ ! "${shared_path}" =~ ^[^:]+:.+$ ]]; then
    fail "hub_shared_data_path must be host:dir (got '${shared_path}')"
    return 0
  fi

  if ! have mount.nfs && ! have mount.nfs4 && ! have findmnt; then
    warn "nfs-utils / findmnt not found — install nfs-utils to validate Hub NFS mounts"
  fi

  mount_line="$(hub_nfs_find_mount "${shared_path}" || true)"
  if [[ -z "${mount_line}" ]]; then
    if [[ "${PREINSTALL}" -eq 1 ]]; then
      warn "NFS share ${shared_path} is not mounted yet — required for multi-Hub; installer mounts it using hub_shared_data_path"
    else
      fail "NFS share ${shared_path} is not mounted — required for multi-instance Automation Hub"
    fi
    # Still check fstab persistence below when possible
  else
    IFS='|' read -r target source fstype options <<< "${mount_line}"
    pass "Hub NFS share mounted at ${target} (source ${source}, type ${fstype})"

    if [[ -d "${target}" ]] && ls "${target}" >/dev/null 2>&1; then
      pass "Hub NFS mount ${target} is accessible"
    else
      fail "Hub NFS mount ${target} is not accessible (stale mount or permission denied?)"
    fi

    if [[ -r "${target}" && -x "${target}" ]]; then
      if [[ -w "${target}" ]]; then
        local probe
        probe="${target}/.aap26-healthcheck-nfs-$$"
        if touch "${probe}" 2>/dev/null; then
          rm -f "${probe}" 2>/dev/null || true
          pass "Hub NFS mount ${target} is writable (RWX)"
        else
          fail "Hub NFS mount ${target} is not writable — Hub needs RWX on shared storage"
        fi
      else
        fail "Hub NFS mount ${target} is not writable — Hub needs RWX on shared storage"
      fi
    else
      fail "Hub NFS mount ${target} lacks read/execute — Hub needs RWX on shared storage"
    fi

    # Require site-critical option tokens on the active mount
    missing_opt=""
    for opt in rw sync hard noatime; do
      case ",${options}," in
        *",${opt},"*) ;;
        *) missing_opt="${missing_opt:+${missing_opt},}${opt}" ;;
      esac
    done
    if [[ "${options}" != *vers=4.1* && "${options}" != *nfsvers=4.1* ]]; then
      missing_opt="${missing_opt:+${missing_opt},}vers=4.1"
    fi
    if [[ "${options}" != *container_file_t* ]]; then
      missing_opt="${missing_opt:+${missing_opt},}context=...container_file_t..."
    fi
    if [[ -n "${missing_opt}" ]]; then
      fail "Hub NFS active mount missing option(s): ${missing_opt} (active: ${options})"
    else
      pass "Hub NFS active mount options include required site tokens (rw,sync,hard,noatime,vers=4.1,container_file_t)"
      detail "Active mount options: ${options}"
    fi

    nfs_ver="$(hub_nfs_version_from_mount "${fstype}" "${options}")"
    if [[ -z "${nfs_ver}" ]]; then
      warn "Could not determine NFS protocol version for ${target} (fstype=${fstype}, options=${options})"
    elif [[ "${nfs_ver}" == "4.1" || "${nfs_ver}" == 4.1* ]]; then
      pass "Hub NFS protocol version ${nfs_ver}"
    elif [[ "${nfs_ver}" == 4* ]]; then
      warn "Hub NFS protocol version ${nfs_ver} — site expects vers=4.1"
    elif [[ "${nfs_ver}" == 3* || "${nfs_ver}" == "2" ]]; then
      fail "Hub NFS protocol version ${nfs_ver} — site requires vers=4.1"
    else
      info "Hub NFS protocol version ${nfs_ver}"
    fi
  fi

  # Persistence: /etc/fstab and/or systemd .mount units
  subsection "Hub NFS mount persistence"
  if [[ -r /etc/fstab ]]; then
    fstab_line="$(awk -v src="${shared_path}" '
      $1 ~ /^#/ || NF < 4 { next }
      $1 == src { print; exit }
    ' /etc/fstab 2>/dev/null || true)"
    # Also try without trailing slash differences
    if [[ -z "${fstab_line}" ]]; then
      fstab_line="$(grep -E "^[[:space:]]*${shared_path%/}(/)?[[:space:]]" /etc/fstab 2>/dev/null | grep -v '^[[:space:]]*#' | head -n1 || true)"
    fi
    if [[ -n "${fstab_line}" ]]; then
      persisted=1
      fstab_opts="$(awk '{print $4}' <<< "${fstab_line}")"
      pass "Hub NFS source found in /etc/fstab"
      detail "fstab: ${fstab_line}"
      missing_opt=""
      for opt in rw sync hard noatime; do
        case ",${fstab_opts}," in
          *",${opt},"*) ;;
          *) missing_opt="${missing_opt:+${missing_opt},}${opt}" ;;
        esac
      done
      if [[ "${fstab_opts}" != *vers=4.1* && "${fstab_opts}" != *nfsvers=4.1* ]]; then
        missing_opt="${missing_opt:+${missing_opt},}vers=4.1"
      fi
      if [[ "${fstab_opts}" != *container_file_t* ]]; then
        missing_opt="${missing_opt:+${missing_opt},}context=...container_file_t..."
      fi
      if [[ -n "${missing_opt}" ]]; then
        fail "Hub NFS /etc/fstab options missing: ${missing_opt} (fstab opts: ${fstab_opts})"
      else
        pass "Hub NFS /etc/fstab options include required site tokens"
      fi
    else
      warn "Hub NFS source ${shared_path} not found in /etc/fstab"
    fi
  else
    warn "/etc/fstab not readable — cannot verify Hub NFS persistence"
  fi

  # systemd .mount units (system or user)
  for unit_file in /etc/systemd/system/*.mount "${HOME}/.config/systemd/user/"*.mount; do
    [[ -f "${unit_file}" ]] || continue
    if grep -Eq "^What=${shared_path%/}/?$" "${unit_file}" 2>/dev/null \
      || grep -Fq "What=${shared_path}" "${unit_file}" 2>/dev/null; then
      persisted=1
      unit_opts="$(awk -F= '/^Options=/{print $2; exit}' "${unit_file}" 2>/dev/null || true)"
      pass "Hub NFS systemd mount unit present (${unit_file})"
      detail "Options=${unit_opts}"
      missing_opt=""
      for opt in rw sync hard noatime; do
        case ",${unit_opts}," in
          *",${opt},"*) ;;
          *) missing_opt="${missing_opt:+${missing_opt},}${opt}" ;;
        esac
      done
      if [[ "${unit_opts}" != *vers=4.1* && "${unit_opts}" != *nfsvers=4.1* ]]; then
        missing_opt="${missing_opt:+${missing_opt},}vers=4.1"
      fi
      if [[ "${unit_opts}" != *container_file_t* ]]; then
        missing_opt="${missing_opt:+${missing_opt},}context=...container_file_t..."
      fi
      if [[ -n "${missing_opt}" ]]; then
        fail "Hub NFS systemd mount options missing: ${missing_opt}"
      else
        pass "Hub NFS systemd mount options include required site tokens"
      fi
    fi
  done

  if [[ "${persisted}" -eq 0 && -n "${mount_line:-}" ]]; then
    fail "Hub NFS is mounted but not persisted in /etc/fstab or a systemd .mount unit"
  elif [[ "${persisted}" -eq 0 ]]; then
    warn "No Hub NFS persistence entry found in /etc/fstab or systemd .mount units"
  fi
}

check_hub() {
  section "Automation Hub role checks"

  local pulp_api pulp_content pulp_worker
  pulp_api="$(find_containers 'hub|pulp' | grep -iE 'api' | head -n1)"
  pulp_content="$(find_containers 'hub|pulp' | grep -iE 'content' | head -n1)"
  pulp_worker="$(find_containers 'hub|pulp' | grep -iE 'worker' | head -n1)"
  [[ -n "${pulp_api}"     ]] && pass "Hub/Pulp API container present (${pulp_api})"         || warn "No Pulp API container matched"
  [[ -n "${pulp_content}" ]] && pass "Hub/Pulp content container present (${pulp_content})" || warn "No Pulp content container matched"
  [[ -n "${pulp_worker}"  ]] && pass "Hub/Pulp worker container present (${pulp_worker})"   || warn "No Pulp worker container matched"
  if [[ -z "${pulp_api}${pulp_content}${pulp_worker}" ]]; then
    local anyh; anyh="$(find_container 'hub|pulp|galaxy')"
    [[ -n "${anyh}" ]] && info "Found hub-ish container: ${anyh}" || fail "No Automation Hub containers found"
  fi

  # The Pulp status endpoint is unauthenticated and reports DB/redis/worker health.
  local hub_api; hub_api="$(effective_api_host "${HUB_NGINX_HTTPS_PORT}")"
  probe_api "Hub status API" "${hub_api}/api/galaxy/pulp/api/v3/status/"
  local status_json
  status_json="$(curl -sk -m 10 "${AUTH_ARGS[@]}" "${hub_api}/api/galaxy/pulp/api/v3/status/" 2>/dev/null)"
  if [[ -n "${status_json}" ]] && have python3; then
    # Pull database connected + online worker count without assuming jq exists.
    local dbconn workers
    dbconn="$(echo "${status_json}" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(d.get("database_connection",{}).get("connected"))
except Exception: print("")' 2>/dev/null)"
    workers="$(echo "${status_json}" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(len(d.get("online_workers",[])))
except Exception: print("")' 2>/dev/null)"
    [[ "${dbconn}" == "True" ]] && pass "Pulp reports database connected" || { [[ -n "${dbconn}" ]] && fail "Pulp reports database NOT connected"; }
    if [[ -n "${workers}" ]]; then
      if [[ "${workers}" -gt 0 ]]; then pass "Pulp reports ${workers} online worker(s)"
      else fail "Pulp reports 0 online workers (content tasks will hang)"
      fi
    fi
  fi

  # Content/artifact storage space.
  local graphroot; graphroot="$(podman info --format '{{.Store.GraphRoot}}' 2>/dev/null)"
  detail "Confirm artifact storage volume has headroom (often a dedicated mount)."

  check_hub_nfs

  check_cert_expiry "$(node_fqdn)" "${HUB_NGINX_HTTPS_PORT}" "Hub (${HUB_NGINX_HTTPS_PORT})"
  check_migrations "${pulp_api:-${pulp_worker}}" "Hub" pulpcore-manager
  check_redis
  check_postgres   # hub DB is typically named 'pulp'
}

# --------------------------- node: execution -------------------------------
check_execution() {
  section "Execution node role checks"

  validate_mesh_node_role
  check_receptor

  # Execution environment images present.
  local ee_count
  ee_count="$(podman images --format '{{.Repository}}' 2>/dev/null | grep -ciE 'ee-|execution-environment|automation-ee' || true)"
  if [[ "${ee_count}" -gt 0 ]]; then
    pass "${ee_count} execution environment image(s) present"
    [[ "${VERBOSE}" -eq 1 ]] && podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
      | grep -iE 'ee-|execution-environment|automation-ee' | while read -r i; do detail "  ${i}"; done
  else
    warn "No execution environment images detected — jobs may pull on first run, or images aren't pre-seeded"
  fi

  check_mesh_placement "execution"

  info "Execution nodes join the receptor mesh on ${RECEPTOR_PORT}/tcp — confirm this node appears enabled with capacity>0 in the controller instance list (pass --token for API validation from a controller)."
}

# ----------------------------- node: hop -----------------------------------
check_hop() {
  section "Hop node role checks"

  validate_mesh_node_role
  check_receptor
  check_mesh_placement "hop"

  info "Hop nodes relay mesh traffic between control and execution planes — confirm routes exist via receptorctl and that downstream execution nodes are reachable on ${RECEPTOR_PORT}/tcp."
}

# ------------------------------ node: eda ----------------------------------
check_eda() {
  section "EDA (Event-Driven Ansible) role checks"

  local api worker
  api="$(find_containers 'eda' | grep -iE 'api|server|web' | head -n1)"
  worker="$(find_containers 'eda' | grep -iE 'worker|activation|scheduler|daphne' | head -n1)"
  [[ -n "${api}"    ]] && pass "EDA API/server container present (${api})"   || warn "No EDA API/server container matched"
  [[ -n "${worker}" ]] && pass "EDA worker/scheduler container present (${worker})" || warn "No EDA worker container matched"
  if [[ -z "${api}${worker}" ]]; then
    local anye; anye="$(find_container 'eda')"
    [[ -n "${anye}" ]] && info "Found EDA-ish container: ${anye}" || fail "No EDA containers found"
  fi

  local eda_api; eda_api="$(effective_api_host "${EDA_NGINX_HTTPS_PORT}")"
  probe_api "EDA API" "${eda_api}/api/eda/v1/"

  check_cert_expiry "$(node_fqdn)" "${EDA_NGINX_HTTPS_PORT}" "EDA (${EDA_NGINX_HTTPS_PORT})"
  check_migrations "${api:-${worker}}" "EDA" aap-eda-manage eda-manage
  check_redis
  check_postgres
}

# ------------------------------- summary -----------------------------------
summary() {
  section "Summary"
  printf '%sPASS: %d%s   %sWARN: %d%s   %sFAIL: %d%s\n' \
    "${C_GRN}" "${PASS_COUNT}" "${C_RST}" \
    "${C_YEL}" "${WARN_COUNT}" "${C_RST}" \
    "${C_RED}" "${FAIL_COUNT}" "${C_RST}"
  if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    if [[ "${PREINSTALL}" -eq 1 ]]; then
      printf '\n%sNode type %s: pre-install checks found failures.%s\n' "${C_RED}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    else
      printf '\n%sNode type %s: health check found failures.%s\n' "${C_RED}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    fi
  elif [[ "${WARN_COUNT}" -gt 0 ]]; then
    if [[ "${PREINSTALL}" -eq 1 ]]; then
      printf '\n%sNode type %s: ready to install with warnings.%s\n' "${C_YEL}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    else
      printf '\n%sNode type %s: healthy with warnings.%s\n' "${C_YEL}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    fi
  else
    if [[ "${PREINSTALL}" -eq 1 ]]; then
      printf '\n%sNode type %s: all pre-install checks passed.%s\n' "${C_GRN}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    else
      printf '\n%sNode type %s: all checks passed.%s\n' "${C_GRN}${C_BOLD}" "${NODETYPE}" "${C_RST}"
    fi
  fi
}

# ------------------------------- main --------------------------------------
# Keep DB_EXTERNAL in sync with --external-db for both preinstall and existing
# installation paths (ICU checks and secret skips use DB_EXTERNAL).
if [[ "${EXTERNAL_DB}" -eq 1 ]]; then
  DB_EXTERNAL=1
fi

if [[ "${NO_HEADER}" -eq 0 ]]; then
  if [[ "${PREINSTALL}" -eq 1 ]]; then
    printf '%sAAP 2.6 Containerized Pre-install Checks%s\n' "${C_BOLD}" "${C_RST}"
  else
    printf '%sAAP 2.6 Containerized Health Check%s\n' "${C_BOLD}" "${C_RST}"
  fi
  printf 'Node type: %s   Host: %s   %s\n' "${NODETYPE}" "$(hostname -f 2>/dev/null || hostname)" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
fi

if [[ "${PREINSTALL}" -eq 1 ]]; then
  check_ports
  check_prerequisites
  preflight
  common_checks
  if [[ "${NODETYPE}" == "database" ]]; then
    check_database
  elif [[ "${NODETYPE}" == "automationhub" || "${NODETYPE}" == "aio" ]]; then
    check_hub_nfs
  fi
else
  # Resolve whether the database is external: explicit flag, OR no local
  # PostgreSQL container present (auto-detected). Affects secret + DB validation.
  # --nodetype database with --external-db is a native PostgreSQL host (psql).
  if [[ "${NODETYPE}" == "database" ]]; then
    if [[ "${EXTERNAL_DB}" -eq 1 ]]; then
      DB_EXTERNAL=1
    else
      DB_EXTERNAL=0
    fi
  elif [[ "${EXTERNAL_DB}" -eq 1 || -z "$(find_container 'postgres')" ]]; then
    DB_EXTERNAL=1
  else
    DB_EXTERNAL=0
  fi

  # Resolve whether Redis is external: explicit flag, OR no local Redis container.
  # Dedicated redis hosts and standalone Redis on the gateway host use local Redis.
  if [[ "${NODETYPE}" == "redis" ]]; then
    REDIS_EXTERNAL=0
  elif redis_host_is_local && [[ -n "$(find_container 'redis')" ]]; then
    REDIS_EXTERNAL=0
  elif [[ "${EXTERNAL_REDIS}" -eq 1 || -z "$(find_container 'redis')" ]]; then
    REDIS_EXTERNAL=1
  else
    REDIS_EXTERNAL=0
  fi

  # Local listener / port availability checks follow outbound connectivity in the
  # combined Network section when run from the playbook.
  check_ports

  check_prerequisites
  preflight

  common_checks

  case "${NODETYPE}" in
    automationgateway)        check_gateway ;;
    automationcontroller)     check_controller ;;
    automationhub)            check_hub ;;
    automationeda|automationedacontroller) check_eda ;;
    execution_nodes)          check_execution ;;
    hop_nodes)                check_hop ;;
    database)                 check_database ;;
    redis)                    check_redis_node ;;
    aio)        check_gateway; check_controller; check_eda; check_hub; check_execution ;;
  esac
fi

if [[ "${NO_SUMMARY}" -eq 0 ]]; then
  summary
fi
emit_host_profile_json
[[ "${FAIL_COUNT}" -gt 0 ]] && exit 1 || exit 0
