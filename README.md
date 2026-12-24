# Apache Ansible role

Deploys and configures Apache HTTPS websites, reverse proxies, Git checkouts and optional application configuration on Debian-family servers. The role keeps application deployment, DNS and Let's Encrypt in one role; it does not replicate files or databases. Use your MariaDB and Syncthing infrastructure for data replication.

## Requirements

- Debian-family host with systemd and Apache 2.4.47 or later when using automatic WebSocket upgrades.
- Root privileges and gathered Ansible facts. Install collections `community.general`, `community.mysql` (or its current redirect to `ansible.mysql`), and `community.docker` for Docker Compose websites.
- Public DNS and an accessible external HTTP port 80 for Let's Encrypt HTTP-01, even when using configured nonstandard internal listener ports; forward external port 80 to the internal HTTP listener if necessary.
- For DNS management, authoritative BIND servers in `DnsHost`, `dig` and `nsupdate` installed on those servers, and the existing authorized key file (default `/etc/bind/rndc.key`). No change to the DNS server role is required.
- Set `domain`, `email` and `letsencrypt_email` in inventory. Set `hostname` if its value differs from `inventory_hostname`.

## Example inventory

```yaml
domain: example.com
email: webmaster@example.com
letsencrypt_email: webmaster@example.com
DnsHost: [ca, fr]
apache_extra_packages: [php, phpmyadmin, phpsysinfo]
apache_purge_unmanaged_sites: false
apache_vhosts:
  - servername: www
    mainWebServer: ca
    servers: [ca, fr]
    type: git
    project_repository: https://example.com/project.git
    repository_version: master
    subDirectory: /public
    packages: [php-cli]
    configuration:
      - path: settings.ini
        lines:
          - regexp: '^timezone='
            value: 'timezone=UTC'
    indexes: false
    extra_parameters: |
      LimitRequestBody 104857600

  - servername: ci
    servers: [ca]
    type: proxy
    proxy:
      - path: /
        url: http://127.0.0.1:8001/
        websocket: true
    proxy_preserve_host: true
    access:
      allowed_ips: [10.8.0.0/24, 10.9.0.0/24]
      users:
        - login: admin
          password: "{{ vault_apache_password }}"

  - servername: files
    mainWebServer: fr
    servers: [ca, fr]
    type: directory
    directory: /srv/files
    access:
      public_files: true
      allowed_ips: [10.8.0.0/24]
      users:
        - login: owner
          password: "{{ vault_files_password }}"
      # Optional: use a protected /browse/ path instead of challenging
      # directory requests at their original URL.
      # browse_path: /browse/
```

## Site placement and names

Without `servers`, all hosts executing the role receive the site. The values in `servers` and `mainWebServer` refer to `hostname` (or `inventory_hostname` if no hostname variable is defined). A single server implicitly becomes the primary, and the site uses only its global hostname. Multiple servers use both the global alias and per-host names, with the global CNAME pointing at the primary. If no primary is declared for a replicated site, only per-host CNAMEs and certificates are managed. A host excluded by the explicit list has its website disabled, not automatically destroyed. `noReplication: true` remains temporarily accepted with `mainWebServer` for migration; do not combine it with `servers`.

| Configuration | Names |
|---|---|
| Replicated `monitor`, `subZone: .admin`, CA primary | CA: `monitor-ca.admin.example.com` and `monitor.admin.example.com`; FR: `monitor-fr.admin.example.com` and the global alias |
| Single-server `ci` | `ci.example.com` |
| `main: true` | Domain apex and host-specific name; DNS for these infrastructure names is managed outside this role |

The DNS zone may be provided per site with `zone`; `site.domain` overrides the global domain if necessary. DNS reconciliation queries each configured authoritative host directly and uses the existing key file via `nsupdate` stdin. Changes to a primary CNAME use a delete and add in one transaction, only when the target or TTL differs. Avoid updating a secondary DNS server that does not permit dynamic updates. Set `dns_manage: false` (or preserve the legacy `webroot` flag) for externally managed records. DNS propagation may take time before issuing a certificate.

## HTTPS and renewal

One HTTP virtual host redirects configured hostnames to HTTPS (including a nonstandard HTTPS port), with a shared ACME challenge exception. Unknown HTTP hostnames get 404. Managed sites are HTTPS only. The role disables Debian's default HTTP site and removes the old per-site HTTP configuration for declared sites; it does not modify unrelated manually configured sites. Change `apache_listen_ip`, `apache_listen_port` and `apache_listen_port_ssl` to configure listeners. Use brackets for IPv6 literal addresses.

Certbot creates certificates using `certonly --webroot` and a single domain-list calculation. It requests certificates only when missing, expired or when requested SANs differ. The secondary still accepts the global alias in Apache, but HTTP-01 cannot provide a valid certificate for that alias unless the public challenge reaches that server. DNS failover alone does not provide seamless HTTPS; DNS-01 is recommended for independently obtaining global-domain certificates on both machines. DNS-01 has not been implemented in this role.

Existing Certbot lineages that use the Apache or standalone authenticator are reported. With Certbot 2.3 or later, set `apache_certbot_migrate_existing: true` to migrate them using Certbot's staging-backed `reconfigure` command. Otherwise migrate manually, particularly standalone lineages whose port 80 may now be in use. Do not force-renew all certificates during migration. Check with `certbot renew --dry-run`.

The packaged `certbot.timer` is enabled by default, and its successful-renewal deploy hook validates and gracefully reloads Apache. Set `apache_certbot_renewal: false` to disable the timer or use `apache_certbot_renewal_schedule` with a systemd OnCalendar expression. Ordinary Ansible changes use `apache_restart_state` (default `restarted`). Apache configuration is checked before service changes; an invalid newly rendered site restores the previous managed file and symbolic links where possible.

## Reverse proxy

Use a `proxy` list on any site. A route consists of `path` (default `/`), `url` and optional `websocket: true`. Specific paths are rendered before the root route. Existing `name`, `protocol`, `ip`, `port` mappings remain accepted. Existing `type: proxy` or `type: dockerGit` with top-level `ip` and `port` still creates a root route if none is defined; `httpsNotSupported: true` selects HTTP instead of the legacy HTTPS default. Explicit URLs are preferred.

```yaml
proxy:
  - path: /api/v1/ws
    url: ws://127.0.0.1:2342/api/v1/ws
  - path: /
    url: http://127.0.0.1:2342/
    websocket: true
```

This explicit WebSocket path is an example for PhotoPrism compatibility, not an application-specific rule. Validate your actual backend path and protocol. HTTPS/WSS backends verify the remote certificate by default; set `proxy_ca_file` for your trusted private CA or explicitly set `proxy_verify_tls: false` for a backend you cannot validate. This disables peer authentication only on the proxy connection, not the public HTTPS connection. `proxy_preserve_host: true` forwards the incoming Host header.

## Generic application configuration

Deployment types remain `git`, `dockerGit`, `directory`, `link`, `proxy` and `external` (default). Git uses `git_force: true` by default and applies configuration after updating. For non-Git applications use an external configuration file when supported. For Git applications, use a generated or copied file outside tracked files when possible. You can use relative paths within the installation directory or absolute paths. Run Docker Compose after configuration.

Each entry in `configuration` has a `path` and exactly one of these methods, plus optional `owner`, `group`, `mode`, `sensitive` (defaults true), and `create` for line/block editing. The role suppresses diffs and never creates configuration backups containing credentials. Order is preserved. The caller is responsible for escaping values for the application format (e.g. PHP string literals); replacement values are literal text and regexes identify what to replace.

```yaml
configuration:
  # Copy an upstream default to an untracked file, then configure it.
  - path: config.php
    source: config.example.php
    remote_src: true
    mode: '0640'
    group: www-data
  - path: config.php
    replace:
      - regexp: '%%LOGIN%%'
        value: "{{ database_user }}"
      - regexp: '%%PASS%%'
        value: "{{ database_password }}"
    sensitive: true
  - path: settings.ini
    lines:
      - regexp: '^timezone='
        value: 'timezone=America/Toronto'
  - path: settings.ini
    blocks:
      - marker: '# {mark} MANAGED'
        value: |
          enabled=true
  - path: /etc/monitor/settings.json
    content: "{{ monitor_settings | to_nice_json }}"
    mode: '0640'
  - path: config.local.php
    template: monitor/config.php.j2
    variables:
      interfaces: "{{ interface_list }}"
      timezone: "{{ timezone }}"
    group: www-data
    mode: '0640'
```

Templates are resolved relative to the playbook's `templates/` directory and receive `config` (e.g. `config.interfaces`) and normal inventory variables. Local copy sources are relative to `files/`; `remote_src: true` resolves relative sources against the installation directory. Parent directories must exist. For placeholder changes, use a fresh source file each run (the first example) or Git force update with tracked placeholders. For passwords containing application-specific special characters, use an escaping-aware template rather than a raw substitution.

Database creation with the existing `db`, `dbLogin`, `dbPass`, `loginHost`, `sql`, and `mysql_root_password` values remains supported; `mysql_root_password` must be secret. It runs on the primary (or each selected host when no primary is defined). For external MariaDB provisioning omit `db` and configure the application separately. Additional server and site packages are explicit.

## Access and indexes

Default directory options retain the previous HTTPS behavior: `Indexes FollowSymLinks MultiViews` and no overrides. Set global `apache_options` and `apache_allow_override`, or per-site `options`, `indexes`, and `allow_override`. Disabling Indexes alone does not make files private.

Use `access.allowed_ips` for trusted VPN/LAN addresses and `access.users` for Basic authentication. If both are defined, either satisfies the requirement by default; set `mode: all` to require both. Legacy `auth: [{login: ..., pass: ...}]` is still supported. When behind a trusted reverse proxy configure the real client address correctly before using IP rules.

For static public file-sharing directories, `access.public_files: true` requires at least one authentication method. Direct file URLs are public; same-path directory browsing requires credentials or a trusted IP. With `browse_path: /browse/`, the public path has indexing disabled and the protected alias enables indexing. Only put intended public files in this document root; guessing file URLs is possible. Keep secrets, repositories, private files and executable application scripts out of it. Public file-sharing ignores general directory options to prevent index and content-negotiation bypasses. Test both access modes on your Apache version before exposing a production directory.

`extra_parameters` adds trusted inventory directives to the virtual host. Enable `apache_analyze_extra_parameters: true` to report repeated directive names per host without displaying their values.

## Lifecycle and deletion

Default `state: present` deploys and enables the site. `state: disabled` removes enabled virtual host links but keeps application files, database and configuration. `state: absent` removes configuration, registered owned data, registered logs and matching DNS records. Certificates, database users, shared databases, Docker volumes and arbitrary external configuration files are preserved; a removed certificate lineage may need manual `certbot delete --cert-name NAME` after checking it is unused.

**Automatic destructive cleanup is opt-in.** Set `apache_purge_unmanaged_sites: true` only when the full authoritative website list is provided on each host. The role keeps nonsecret resource records under `apache_registry_directory`. An absent website with no record only removes known Apache configuration, not unidentifiable data. First run with purge disabled to build the registry for existing sites. Existing data is not assumed to belong to this role; if appropriate, explicitly adopt it with `cleanup_data: true` or `cleanup_database: true` on a present site. A path may be removed only below a configured `apache_cleanup_roots` entry (default `apache_dest_dir`); add a specific root for owned installations elsewhere. A symbolic link is removed without touching its target. Shared or unsafe paths and databases referenced by another local record or inventory site are preserved. Ensure a database is not shared with external applications before adopting it; dropping a database on a replicated MariaDB server can propagate the deletion. Do not enable purge with partial inventory or an empty website list unless removal of all recorded sites is intentional.

## Migration from the older role

1. Run initially with `apache_purge_unmanaged_sites: false`, and retain a copy of your existing site inventory.
2. Remove `secure_only`: HTTPS is mandatory. Replace `noReplication` with `servers: [primary]` where possible.
3. Replace application-specific `specific: vnstat` and database `files` placeholder lists with `configuration`. The role deliberately fails before deploying if these two obsolete keys remain. Define `interface_list` and `timezone` in application inventory if needed.
4. If a proxy previously used implicit self-signed HTTPS, either configure a CA or explicitly set `proxy_verify_tls: false`. Migrate the PhotoPrism-specific WebSocket mapping to an explicit route if the generic upgrade is insufficient.
5. Move formerly implicit PHP utilities and optional packages into `apache_extra_packages` or per-site `packages`. MariaDB and PyMySQL are installed for locally provisioned databases only.
6. Consolidated paths: `apache_config_dir` replaces `apache_server_root`; `apache_dest_dir` replaces the old separate `apache_document_root` default. Override individual `document_root` where appropriate.
7. Obsolete inactive settings removed: `apache_enablerepo`, `apache_create_vhosts`, `apache_vhosts_filename`, `apache_vhosts_template`, `apache_vhosts_ssl`, `apache_sites`, `apache_vhosts_path`, `apache_ssl_protocol`, `apache_ssl_cipher_suite`, `apache_remove_default_vhost` and the old destructive `apache_reset` task. `apache_global_vhost_settings`, `apache_options`, `apache_allow_override` and listeners are now used. SSL protocol/cipher overrides, if required, can be added with the appropriate Apache directives.
8. Check certificate renewal, DNS, and application access after the first deployment. Enable automatic purge only once registered ownership is correct.

## Tests

The playbooks in `tests/` use localhost and isolated temporary fixtures, not live infrastructure. To run them from a checkout named `apache`:

```bash
export ANSIBLE_ROLES_PATH="$(dirname "$PWD")"
for test in render configuration registry dns; do
    ansible-playbook -i localhost, -c local "tests/$test.yml" || exit 1
done
```

These cover placement, virtual host rendering, local application configuration, registry deletion safeguards and DNS transaction generation. A deployment on a test Apache/BIND host is still required for end-to-end TLS, access control, site lifecycle, Certbot, Docker and database validation.
