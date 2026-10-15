# AAP 2.6 Containerized Health Check

`aap26-healthcheck.sh` runs a role-aware health check against a single
**containerized Ansible Automation Platform 2.6** node. You tell it what the
node is (`--nodetype`), and it runs a common set of system/Podman checks plus
the checks specific to that role, then prints a PASS / WARN / FAIL summary and
exits non-zero if anything failed.

It is read-only: it inspects containers, listeners, secrets, logs, and SELinux
state. It never restarts services, edits config, or writes files.

## Requirements

The playbooks and healthcheck script depend on the packages below. Nothing
beyond `ansible.builtin` is used — there are no third-party Ansible
collections.

### Ansible collections


| Collection        | Version                      | Notes                                                                                                        |
| ----------------- | ---------------------------- | ------------------------------------------------------------------------------------------------------------ |
| `ansible.builtin` | (included with ansible-core) | All playbook tasks use built-in modules only (`script`, `set_fact`, `wait_for`, `file`, `template`, `fail`). |
| —                 | —                            | **No external collections** (`community.`*, `ansible.posix`, etc.) are required.                             |


Install **ansible-core 2.14+** on the control node (uses the `ansible.builtin.script`
module, `from_yaml` filter, and the `now()` template function).

### Python packages


| Where         | Package          | Required | Notes                                                                                                                                                                           |
| ------------- | ---------------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Control node  | `ansible-core`   | Yes      | Playbook driver; 2.14 or newer.                                                                                                                                                 |
| Control node  | `PyYAML`         | Yes      | Pulled in by ansible-core; used by the `from_yaml` filter when parsing generated YAML snippets.                                                                                 |
| Control node  | `cryptography`   | Yes      | Pulled in by ansible-core; decrypts the vault-encrypted `aap_api_token`.                                                                                                        |
| Managed nodes | Python 3         | Yes      | Required because both playbooks set `gather_facts: true`.                                                                                                                       |
| Managed nodes | *(none via pip)* | —        | The healthcheck script calls the system `python3` interpreter when present; it uses the standard library only (`json`). No pip packages are installed on nodes by this project. |


No additional Python packages beyond a normal ansible-core install are needed on
the control node.

### System packages



#### Control node

- A standard Ansible control-node setup (SSH client, etc.) is sufficient. The
playbooks copy `scripts/aap26-healthcheck.sh` to each node and run it
remotely; no extra RPMs or apt packages are required on the controller itself.



#### Managed nodes (AAP deployment hosts)

Run checks **as the container install user**, not root. Containerized AAP 2.6
runs as rootless Podman under a dedicated user with systemd *user* units. Use a
real login session so `XDG_RUNTIME_DIR` is set (e.g. `su - <user>`,
`machinectl shell`, or an SSH login as that user) — `sudo su` does not set it
up correctly and `systemctl --user` / rootless Podman will misbehave.

**Required** — the script validates these before any checks run and exits with
code `1` if any are missing:


| Command / capability | RHEL package (typical)                | Notes                                                                |
| -------------------- | ------------------------------------- | -------------------------------------------------------------------- |
| `bash` 4.4+          | `bash`                                | RHEL 9/10 ship 5.x.                                                  |
| `ss`                 | `iproute` (or `iproute2` on non-RHEL) | Port-listener validation.                                            |
| `curl`               | `curl`                                | API and HTTP probes.                                                 |
| `podman` 4.5+        | `podman`                              | Container inspection; secret validation uses `podman secret exists`. |


**Optional** — checks degrade gracefully (INFO/WARN) when a tool is missing or a permission is insufficient; they do not abort the run. Note that the rest of the checks on this node will return 'unknown' in the report when the tool is missing.


| Command / capability                                 | RHEL package (typical)                | Used for                                                                                                              |
| ---------------------------------------------------- | ------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| `getenforce`, `sestatus`                             | `libselinux-utils`, `policycoreutils` | SELinux mode and policy detail.                                                                                       |
| `container-selinux`                                  | `container-selinux`                   | Rootless Podman labeling (via `rpm -q`).                                                                              |
| `rpm`                                                | `rpm`                                 | RPM-based prerequisite validation on RHEL hosts.                                                                      |
| `python3`                                            | `python3`                             | JSON parsing (gateway routing, controller instances/mesh, Hub Pulp status).                                           |
| `timeout`                                            | `coreutils`                           | External DB/Redis TCP reachability probes.                                                                            |
| `openssl`                                            | `openssl`                             | TLS certificate expiry checks.                                                                                        |
| `free`                                               | `procps-ng`                           | Memory and swap reporting.                                                                                            |
| `systemctl`, `loginctl`, `timedatectl`, `journalctl` | `systemd`                             | User units, linger, NTP, journal access.                                                                              |
| `chronyc`                                            | `chrony`                              | Extra NTP detail when `timedatectl` is unavailable.                                                                   |
| `getent`                                             | `glibc-common` / `bind-utils`         | Hostname / forward-DNS consistency.                                                                                   |
| `ausearch`                                           | `audit`                               | SELinux AVC denial scan (needs audit log read access).                                                                |
| `redis-cli`                                          | `redis`                               | Redis connectivity beyond TCP when an external Redis host is configured.                                              |
| `psql`                                               | `postgresql`                          | External PostgreSQL SQL checks from app nodes, and **required** on external/native database hosts (add_host targets). |


On non-RHEL hosts without `rpm`, the script verifies the required **commands**
(`ss`, `curl`, and either `podman` or `psql` for external database hosts)
directly instead of checking RPM names.

## Installation

```bash
chmod +x aap26-healthcheck.sh
```

If your filesystem is mounted `noexec`, run it with `bash aap26-healthcheck.sh ...`.

## Usage

```
./aap26-healthcheck.sh --nodetype <GROUP|aio> [options]
```



### Options


| Option                     | Description                                                                                                                                                                                                                          |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `--nodetype TYPE`          | **Required.** AAP 2.6 installer inventory group name for this host, or `aio` for all-in-one (see below).                                                                                                                             |
| `--api-host HOST`          | Base host for API probes. Default `https://localhost`.                                                                                                                                                                               |
| `--token TOKEN`            | Bearer token for authenticated API calls. Visible in `ps`/history — prefer the options below.                                                                                                                                        |
| `--token-file FILE`        | Read the bearer token from the first line of `FILE`.                                                                                                                                                                                 |
| `--external-db`            | Database is external/managed (not an AAP Podman postgres). On app nodes: skips `postgresql_admin_password` secret requirement (also auto-detected). On `--nodetype database`: native PostgreSQL via `psql` — Podman is not required. |
| `--db-host HOST[:PORT]`    | External database host (implies `--external-db`). Enables a TCP reachability test to the DB; port defaults to 5432.                                                                                                                  |
| `--skip-postgres`          | Skip PostgreSQL checks (SQL, listener, hstore, component DBs). Also `AAP_HEALTHCHECK_SKIP_POSTGRES=1` or playbook `aap_healthcheck_check_postgres=false`.                                                                              |
| `--check-iops`             | Opt-in `fio` random-I/O probe under `$HOME` (~30s). **FAIL** if below minimum (default 3000). Off by default. Also `AAP_HEALTHCHECK_CHECK_IOPS=1` or playbook `aap_healthcheck_check_iops=true`. Skips external DB / hop nodes; missing `fio` → WARN. |
| `--external-redis`         | Redis is external/managed, not a local container. Auto-detected when no local redis container is found.                                                                                                                              |
| `--redis-host HOST[:PORT]` | External Redis host (implies `--external-redis`). Enables a TCP reachability test to Redis; port defaults to 6379.                                                                                                                   |
| `--log-lines N`            | Lines of container log to scan for errors. Default `200`.                                                                                                                                                                            |
| `--verbose`, `-v`          | Show extra detail (full container list, log excerpts, denial samples).                                                                                                                                                               |
| `--no-color`               | Disable colored output (useful for cron/CI logs).                                                                                                                                                                                    |
| `--preinstall`             | Pre-install mode: ports must be free; Podman storage must be empty (containers, pods, images, volumes, non-default networks, build cache, machines — same scope as `podman system reset -f`); no secrets; no active AAP user units.  |
| `--help`, `-h`             | Show usage.                                                                                                                                                                                                                          |




### Node types

Use the **AAP 2.6 installer inventory group name** for the role running on the
node, or `aio` when every component is colocated on a single host.


| Value                                       | Node                                                        |
| ------------------------------------------- | ----------------------------------------------------------- |
| `automationgateway`                         | Platform Gateway (+ Envoy proxy)                            |
| `automationcontroller`                      | Automation Controller                                       |
| `automationhub`                             | Automation Hub (Pulp)                                       |
| `automationeda` / `automationedacontroller` | Event-Driven Ansible                                        |
| `execution_nodes`                           | Execution node (Receptor)                                   |
| `aio`                                       | All-in-one / single-node deployment (runs every role check) |




### Examples

```bash
# Single-node / all-in-one box
./aap26-healthcheck.sh --nodetype aio --verbose

# A dedicated gateway node
./aap26-healthcheck.sh --nodetype automationgateway

# Controller node, authenticated probes via a token file
./aap26-healthcheck.sh --nodetype automationcontroller --token-file ~/.aap/token

# Token via environment variable, custom API host
AAP_TOKEN="$(cat ~/.aap/token)" \
  ./aap26-healthcheck.sh --nodetype automationcontroller --api-host https://aap26m.sudo.net
```



## Ansible playbook

`aap26-healthcheck.yml` runs the healthcheck across every host in your
**AAP installation inventory**, then writes a consolidated report under
`reports/` on the control node.

In addition to the [Requirements](#requirements) above, running the playbooks
also needs:

- Your AAP 2.6 installer `inventory` file.
- SSH (or other configured transport) access to each node **as the container
install user** — the same user used by the AAP installer.
- The **Ansible Vault password** used to encrypt `aap_api_token` in the
healthcheck playbook (see below).



### Inventory expectations

Both playbooks soft-validate these site inventory rules on `localhost` and write
`aap26-inventory-validation-report.txt` into the run’s report directory. Inventory
mismatches are recorded in that report and **do not** abort or fail the playbook
by themselves (node healthcheck / pre-install FAILs still can).


| Check                        | Required value                                                                                                                                            |
| ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `[database]` group           | Empty (use `pg_host` / `*_pg_host` for external PostgreSQL)                                                                                               |
| `[redis]` group              | **≥ 6** hosts when `redis_mode` is `cluster` (**installer default** if unset); empty when `redis_mode=standalone` |
| `client_request_timeout`     | `>= 300`                                                                                                                                                  |
| `gateway_main_url`           | Set to a non-empty URL                                                                                                                                    |
| PostgreSQL `*_pg_password`   | Always expected for each deployed component. Soft check **WARN**s if not visible in inventory (may be supplied via `-e @vault.yml`). |
| PostgreSQL identity/host     | **INFO** if `*_pg_username`, `*_pg_database`, or `*_pg_host` unset — prefer explicit values even when they match defaults (`gateway` / `awx` / `pulp` / `eda`). |
| PostgreSQL admin credentials | Optional. **PASS** if both set; **WARN** if only one of username/password; **INFO** if unset (pre-created DB path). |
| `hub_shared_data_path`       | Required when `[automationhub]` has 2+ hosts **and** `hub_storage_backend` is `file` (default if unset); must be `host:dir`                               |
| `hub_shared_data_mount_opts` | Same gate: PASS if exactly `rw,sync,hard,noatime,vers=4.1,context="system_u:object_r:container_file_t:s0"`; INFO if unset; FAIL if set to any other value |




### On-node timeout and Hub NFS checks

The healthcheck script also verifies applied configuration:

- `client_request_timeout` **(all node types)** — after install, scans
`$HOME/aap` Nginx/Envoy-style configs (`*/nginx/*`, `*/envoy/*`, `*.conf`) for
`proxy_read_timeout` / `uwsgi_read_timeout` / `request_timeout` derived from
inventory `client_request_timeout` (site default **300** when unset). Controller
project SCM and job data (`*/projects/*`, `*/eda/data/*`, `*/controller/data/*`,
`*/hub/data/*`, `*/job_execution/*`, …) are excluded so Ansible/EDA vars named
`request_timeout` are not mistaken for Envoy. AAP cascades these **downward**
(inner timeouts are normally **lower** than `client_request_timeout`). **PASS**
when all found values are `<=` the inventory setting; **FAIL** only if any
exceed it; **WARN** if none are found, or if values still look like the
installer default (30s) while inventory expects a higher value.
- **Hub NFS (Hub only)** — when multi-Hub, `hub_shared_data_path` is set, and
`hub_storage_backend` is `file` (default if unset; set another backend to skip),
checks the active NFS mount options and persistence in `/etc/fstab` and/or
systemd `.mount` units for the site options
(`rw,sync,hard,noatime,vers=4.1`, SELinux `container_file_t`).



### External / managed PostgreSQL

External PostgreSQL is recognised **only when** `[database]` **is empty**. If
`[database]` has hosts, the DB is treated as AAP-managed (even when `*_pg_*`
variables are also set — that is normal for installer inventories).

When `[database]` is empty, set the endpoint via inventory variables — resolved
in this order:

1. `gateway_pg_host`, then `controller_pg_host`, `hub_pg_host`, `eda_pg_host`
2. Global `pg_host`

Port resolution uses `postgresql_port`, then `gateway_pg_port`,
`controller_pg_port`, `hub_pg_port`, `eda_pg_port`, `pg_port`, or
`install_pg_port`, defaulting to 5432. The same port is used for app-node TCP
checks (`--db-host HOST:PORT`) and for native `psql` checks on external
database hosts (SSH/`add_host` plays pass `--db-host 127.0.0.1:<resolved-port>`).

Only in that empty-`[database]` case do the playbooks pass `--db-host HOST:PORT`
to the healthcheck script (which implies external-DB mode), register the host
with `add_host`, and add a TCP connectivity check from each application node.
The `*_pg_*` credentials and related inventory variables are still exported to
the script environment automatically.

When `[database]` is empty but PostgreSQL hostnames are set in inventory
(`pg_host`, `gateway_pg_host`, `controller_pg_host`, `hub_pg_host`,
`eda_pg_host`), the playbooks register those hosts with
`ansible.builtin.add_host` and run database checks over **SSH** on the
PostgreSQL server itself with `--external-db` (native PostgreSQL via
`psql` — Podman is not required or expected):

- `aap26-healthcheck.yml` — `--nodetype database --external-db` (post-install
checks: server settings, all component databases, connection limits,
replication, disk, **hstore** in the PAH database (`hub_pg_database`,
default `pulp`), and — when `postgres_admin_*` / `postgresql_admin_*` are
not set — database owner and ALL privileges per component DB)
- `aap26-preinstall.yml` — `--preinstall --nodetype database --external-db`
(host readiness, PostgreSQL listening, and the same database validation
checks before install)

On application nodes, `--preinstall` also requires a clean Podman storage state
for the install user: no containers, pods, images, volumes, non-default
networks, build cache, or machines (everything `podman system reset -f`
removes), plus no leftover podman secrets. Failures suggest running
`podman system reset -f` (and `podman secret rm -a` if secrets remain).

Requirements for add_host database checks:

- The `pg_host` / `*_pg_host` value must be an **SSH-reachable server** (not a
managed cloud endpoint such as RDS with no shell access).
- SSH uses `ansible_user` and `ansible_ssh_private_key_file` from `[all:vars]`
(override with `aap_healthcheck_database_ssh_*` in `vars/main.yml` if needed).
- The target host needs `psql` on PATH (install the `postgresql` client
package). Podman is **not** required for these hosts.
- Provide `postgresql_admin_*` or `postgres_admin_*` credentials in inventory for
server-level checks. Hub hstore is checked in `hub_pg_database` when set,
otherwise the PAH default database name `pulp` (also overridable via
`hub_pg_username` / `hub_pg_password`).



### API token (Ansible Vault)

The gateway bearer token is defined as `aap_api_token` in the playbook `vars`
section, encrypted with **Ansible Vault**. Ansible decrypts it at runtime and
passes it to each node as `$AAP_TOKEN` for authenticated API probes.

You do **not** need to pass the token on the command line. Provide the vault
password when you run the playbook, for example:

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_aio_deployment=true \
  --ask-vault-pass
```

Or point at a vault password file:

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_aio_deployment=true \
  --vault-password-file ~/.aap/vault-pass
```

To replace the token, edit the encrypted value in the playbook:

```bash
ansible-vault edit aap26-healthcheck.yml
```

Or generate a new inline vault string and paste it over `aap_api_token`:

```bash
ansible-vault encrypt_string 'your-gateway-token' --name 'aap_api_token'
```

You can still override the token for a one-off run with `-e aap_api_token=...`
without changing the playbook.

### Required extra-vars


| Variable             | Description                                                               |
| -------------------- | ------------------------------------------------------------------------- |
| `aap_aio_deployment` | `true` for an all-in-one deployment; `false` for enterprise / multi-node. |




### Optional extra-vars


| Variable                     | Description                                                    |
| ---------------------------- | -------------------------------------------------------------- |
| `aap_healthcheck_extra_args` | Extra arguments forwarded to the script, e.g. `["--verbose"]`. |
| `aap_healthcheck_check_postgres` | Set `false` to skip PostgreSQL checks (SQL/listener/hstore, soft inventory PG credential checks, DB `add_host` SSH play, and PG TCP probes). Same as `--skip-postgres`. Default `true`. |
| `aap_healthcheck_check_iops` | Set `true` to run a per-host `fio` IOPS probe (~30s; **off by default**). **FAIL** if below `aap_healthcheck_min_disk_iops` (default `3000`). Requires `fio` on the target (missing → WARN). Skips external DB / hop. Same as `--check-iops`. |
| `aap_healthcheck_min_disk_iops` | Minimum acceptable IOPS when the probe is enabled. Default `3000`. |
| `aap_api_token`              | Override the vault-encrypted token from the playbook.          |




### Examples

All-in-one deployment:

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_aio_deployment=true \
  --ask-vault-pass
```

Enterprise / multi-node deployment:

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_aio_deployment=false \
  --ask-vault-pass
```

With verbose script output:

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_aio_deployment=true \
  -e 'aap_healthcheck_extra_args=["--verbose"]' \
  --ask-vault-pass
```

With optional disk IOPS probe (requires `fio` on targets; ~30s per host):

```bash
ansible-playbook -i inventory aap26-healthcheck.yml \
  -e aap_healthcheck_check_iops=true \
  --ask-vault-pass
```



### How it works

- **Enterprise** (`aap_aio_deployment=false`): each host is checked with
`--nodetype` set to its primary inventory group.
- **AIO** (`aap_aio_deployment=true`): each host is checked with
`--nodetype aio`.
- The vault-encrypted `aap_api_token` is exported as `$AAP_TOKEN` on each node
during the script run.
- Per-node failures are collected (`failed_when: false` on the script task) so
every node is checked before the playbook exits. Full per-host output goes to
the report files rather than a large Ansible fatal dump in the console.
- A timestamped report is written to
`reports/aap26-healthcheck-report-<timestamp>.txt`. The playbook fails at the
end if any node reported failures — review the report file for details.



## Authentication

Many of the API endpoints require authentication. A gateway-issued bearer token is required and can be inputted in 3 ways:

1. `--token TOKEN`
2. `--token-file FILE`
3. `$AAP_TOKEN` environment variable

The token is never printed; preflight only reports its source. Passing it on the command line is not recommended as it will be visible in the process list and shell history.

**How results are interpreted:** any HTTP response (including `401`/`403`) proves
a service is listening, so a reachable-but-unauthenticated endpoint is a PASS
when no token is supplied. When a token *is* supplied, a `401`/`403` becomes a
WARN, since a rejected token points at an invalid, expired, or under-scoped
credential rather than a dead service. Only a refused/timed-out connection is a
FAIL.

## What it checks



### Common checks (every node type)

- **Preflight** — Podman present and reachable, rootless flag, running user,
`XDG_RUNTIME_DIR`, and the API auth mode.
- **Hostname (FQDN)** — validates a fully qualified domain name (FAIL on a short
name, IP address, or `localhost`* when neither static nor `hostname -f` is an
FQDN). When `hostnamectl --static` is short but `hostname -f` resolves to a
valid FQDN (common on cloud images), the resolvable FQDN is used for pass/fail.
Forward resolution is checked best-effort via `getent`.
- **Install user home** — expects the install user's home directory under
`/opt/AAP` (for example `/opt/AAP` or `/opt/AAP/<user>`). Skipped on external
native database hosts.
- **Time synchronization** — clock skew silently breaks TLS validation, OAuth
tokens, and the receptor mesh, so a node that isn't NTP-synced is flagged
(via `timedatectl`/`chronyc`).
- **User namespace mappings** — verifies the install user has `/etc/subuid` and
`/etc/subgid` ranges; without them rootless containers and EEs can't start.
- **System resources** — available memory, load average, and disk usage on `/`,
`/var`, `$HOME`, and the Podman graphroot. Optional `fio` IOPS probe vs 3000
when `aap_healthcheck_check_iops=true` / `--check-iops`.
- **SELinux** — runtime mode (Enforcing = PASS, Permissive = WARN,
Disabled = FAIL); persistent `/etc/selinux/config` vs runtime (reboot safety);
loaded policy is `targeted`; `container-selinux` installed; a running
container is actually confined as `container_t`; and a best-effort scan of
today's AVC denials.
- **Systemd user units** — flags failed `systemctl --user` units.
- **Containers** — running/total counts, stopped containers, unhealthy
containers, and restart-loop detection.
- **Podman secrets** — node-aware required-secret validation (see below).
- **Log error scan** — scans the last `--log-lines` of each AAP container for
error signatures (`error`, `critical`, `traceback`, `InvalidToken`, etc.).
- **Network listeners** — validates the ports this node should be listening on
(see below).



### Role-specific checks

In addition to the per-role container/API checks, each node validates its TLS
certificate expiry (WARN within 30 days, FAIL if expired — important because the
API probes use `-k`) and that its database migrations are fully applied (a
silent post-upgrade breakage). Specifically:

- **gateway** — gateway and Envoy/proxy containers; gateway API and login page
reachability; an explicit scan for Fernet `InvalidToken` (the secret-key
mismatch failure mode); **routing checks that probe the controller, hub, and
EDA backends *through* the gateway** (confirming it actually proxies); Redis;
PostgreSQL.
- **controller** — web/task containers; `/api/controller/v2/ping/`; dispatcher
activity; the metrics endpoint; **instance and capacity health** (with a token:
confirms this node is enabled with capacity > 0, and reports every mesh node's
health — the control-plane's view of the receptor mesh); Redis; PostgreSQL;
Receptor container.
- **hub** — Pulp api/content/worker containers; the unauthenticated Pulp status
endpoint (parsed for DB-connected + online worker count); Redis; PostgreSQL.
When inventory has more than one host in `automationhub` **and**
`hub_shared_data_path` is set, also verifies the NFS share is mounted (active
options + `/etc/fstab`/systemd `.mount` persistence) for site
`hub_shared_data_mount_opts` (`vers=4.1`, `container_file_t`, etc.).
- **eda** — EDA api/worker containers; the EDA API; Redis; PostgreSQL.
- **execution** — Receptor container; a receptor-log scan for mesh dialing/TLS
failures; execution environment images present; and a warning if control-plane
containers are running where they shouldn't be.

The instance/capacity check needs a token (`--token`) to read
`/api/controller/v2/instances/`; without one it reports an INFO rather than
failing. Migration checks try the component's management command
(`awx-manage`, `pulpcore-manager`, `aap-gateway-manage`, `aap-eda-manage`) and
skip with an INFO if it isn't found rather than failing.

Container discovery is pattern-based off `podman ps`, so it adapts to naming
differences. If a component's container name doesn't match, you'll see a
"no X container matched" warning rather than a silent miss.

## Podman secret validation

Each expected secret is checked with `podman secret exists NAME`; only exit code
0 counts as present, anything else is a FAIL. Secrets are grouped by component
and validated according to node type.


| Group      | Secrets                                                                                                                                                 |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| database   | `postgresql_admin_password`                                                                                                                             |
| gateway    | `gateway_secret_key`, `gateway_db_password`, `gateway_admin_password`, `gateway_redis_url`                                                              |
| controller | `controller_channels`, `controller_resource_server`, `controller_postgres`, `controller_secret_key`                                                     |
| eda        | `eda_resource_server`, `eda_secret_key`, `eda_admin_password`, `eda_db_password`                                                                        |
| hub        | `hub_secret_key`, `hub_collection_signing_passphrase`, `hub_settings`, `hub_database_fields`, `hub_resource_server`, `hub_container_signing_passphrase` |



| Node type                                   | Validated groups                                  |
| ------------------------------------------- | ------------------------------------------------- |
| `automationgateway`                         | database + gateway                                |
| `automationcontroller`                      | database + controller                             |
| `automationhub`                             | database + hub                                    |
| `automationeda` / `automationedacontroller` | database + eda                                    |
| `execution_nodes`                           | none (Receptor uses TLS certs, not these secrets) |
| `aio`                                       | every group                                       |


**External / managed database:** when PostgreSQL runs outside AAP, the script
detects it automatically (no local postgres container) — or you can be explicit
with `--external-db`. In that mode it does **not** require the
`postgresql_admin_password` secret (which only exists for an AAP-managed local
DB), so the per-node connection secrets (`controller_postgres`,
`gateway_db_password`, `eda_db_password`, `hub_database_fields`) are still
validated, but the admin secret is skipped instead of producing a false FAIL.
Add `--db-host HOST[:PORT]` to also run a TCP reachability test from the node to
the external database (the 5432 source flow from the ports table):

```bash
./aap26-healthcheck.sh --nodetype automationcontroller --db-host db.example.com
./aap26-healthcheck.sh --nodetype aio --db-host 10.0.0.20:5432
```

**External / managed Redis:** handled the same way. It's auto-detected when no
local redis container is present (or set `--external-redis`), in which case the
absence is reported as expected (INFO) rather than a warning. Add
`--redis-host HOST[:PORT]` for a TCP reachability test from the node to the
external Redis. There is no Redis equivalent of `postgresql_admin_password` to
skip — `gateway_redis_url` is the connection config and is validated in both
local and external modes.

```bash
./aap26-healthcheck.sh --nodetype automationgateway --redis-host redis.example.com
./aap26-healthcheck.sh --nodetype aio --db-host db.example.com --redis-host 10.0.0.30:6379
```



## Network listener validation

Derived from the AAP 2.6 "Network ports and protocols" table. Only the
**destination** side (a local listener) is verifiable from the node itself;
outbound/source flows (e.g. node → external DB) need a reachability test with a
target host. Listeners are checked with `ss`.


| Node type                                   | Required (FAIL if missing)  | Optional (WARN if missing) |
| ------------------------------------------- | --------------------------- | -------------------------- |
| `automationgateway`                         | 443, 8446                   | —                          |
| `automationcontroller`                      | 8443                        | 8080                       |
| `automationhub`                             | 8444                        | 8081                       |
| `automationeda` / `automationedacontroller` | 8445                        | 8082                       |
| `execution_nodes`                           | —                           | —                          |
| `aio`                                       | 443, 8443, 8444, 8445, 8446 | 8080, 8081, 8082           |


The component ports are the configurable `*_nginx_http_port` /
`*_nginx_https_port` inventory values; adjust the numbers in `check_ports` if
you've overridden them. HTTPS ports are treated as required; the paired HTTP
ports are optional (they are typically redirects and may be disabled).

Shared infrastructure ports are checked only when the relevant container is
local, so split / external-DB topologies don't produce false failures:

- **PostgreSQL 5432** — automationcontroller, automationgateway, automationhub, automationeda, aio
- **Redis 6379** — automationgateway, automationeda, aio
- **Redis cluster bus 16379** — informational; only present on a clustered
(multi-node HA) Redis



## Output and exit codes

Every check prints one of:

- `PASS` — healthy
- `WARN` — worth investigating, but not necessarily broken
- `FAIL` — a problem that is blocking AAP from fully functioning
- `INFO` — context, or a check that was skipped (e.g. no permission)

The run ends with a summary line counting each, plus an overall verdict.


| Exit code | Meaning                                                           |
| --------- | ----------------------------------------------------------------- |
| `0`       | No FAIL checks (may include warnings).                            |
| `1`       | One or more FAIL checks.                                          |
| `2`       | Bad invocation (unknown/missing argument, unreadable token file). |


This makes it safe to drop into cron, a systemd timer, or a monitoring wrapper:

```bash
./aap26-healthcheck.sh --nodetype aio --no-color >> /var/log/aap-health.log 2>&1 || \
  echo "AAP health check FAILED on $(hostname)" | mail -s "AAP health" ops@example.com
```



## Troubleshooting the checks themselves

- **"**`systemctl --user` **may misbehave" / no failed-unit data** — you're not in a
proper login session. Re-enter as the install user with `su - <user>` or
`machinectl shell <user>@`.
- **SELinux denial scan skipped** — the rootless install user usually can't read
`/var/log/audit/audit.log`. Run that node's check under an account with audit
or `systemd-journal` group access if you want the scan to run.
- **Infra port shows WARN despite a healthy DB/Redis** — the container may bind
pod-internally rather than publishing to the host. The dedicated PostgreSQL
(`pg_isready`) and Redis presence checks are the authoritative health signals.
- **"no X container matched"** — container naming differs from the patterns;
tighten the regex in `find_container` / `find_containers`.



## Customizing

The script is plain bash with small, single-purpose functions. Common tweaks:

- **Different NGINX ports** → edit the port lists in `check_ports`.
- **External database node** → use `--external-db` (or `--db-host HOST[:PORT]`);
the `postgresql_admin_password` requirement is dropped automatically.
- **External Redis** → use `--external-redis` (or `--redis-host HOST[:PORT]`).
- **Different container names** → adjust the `find_container` patterns in the
relevant role function.
- **EDA colocated on the controller** → add `SECRETS_EDA` to the `controller`
branch of `validate_secrets`.

