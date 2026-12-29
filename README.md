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

Without `servers`, all hosts executing the role receive the site. The values in `servers` and `mainWebServer` refer to `hostname` (or `inventory_hostname` if no hostname variable is defined). A single server implicitly becomes the primary, and the site uses only its global hostname. Multiple servers use both the global alias and per-host names, with the global CNAME pointing at the primary. If no primary is declared for a replicated site, only per-host CNAMEs and certificates are managed. A host excluded by the explicit list has its website disabled, not automatically destroyed. The old `noReplication` option is no longer accepted; explicitly use `servers: [primary]` for a single-host site.

Sites are prepared and deployed in a common, case-sensitive alphabetical order of site identifiers (servername plus subZone) across the current play batch. Each host resolves its own declaration and normalized plan; hosts without that site or excluded by placement skip deployment. Use Ansible's default `linear` strategy and multiple forks to process the same site concurrently across hosts. With `serial`, synchronization is per batch; the `free` strategy cannot guarantee a common order. Do not rely on the relative order of site declarations for cross-site dependencies. Nested operations such as DNS updates retain their existing placement and safety controls.

| Configuration | Names |
|---|---|
| Replicated `monitor`, `subZone: .admin`, CA primary | CA: `monitor-ca.admin.example.com` and `monitor.admin.example.com`; FR: `monitor-fr.admin.example.com` and the global alias |
| Single-server `ci` | `ci.example.com` |
| `main: true` | Domain apex and host-specific name; DNS for these infrastructure names is managed outside this role |

The DNS zone may be provided per site with `zone`; `site.domain` overrides the global domain if necessary. DNS reconciliation queries each configured authoritative host directly and uses the existing key file via `nsupdate` stdin. Changes to a primary CNAME use a delete and add in one transaction, only when the target or TTL differs. Avoid updating a secondary DNS server that does not permit dynamic updates. Set `dns_manage: false` (or preserve the legacy `webroot` flag) for externally managed records. DNS propagation may take time before issuing a certificate.

## HTTPS and renewal

One HTTP virtual host redirects configured hostnames to HTTPS (including a nonstandard HTTPS port), with a shared ACME challenge exception. Unknown HTTP hostnames get 404. Managed sites are HTTPS only. The role disables Debian's packaged default HTTP site on new or existing installations. It does not migrate previous role-generated sites or modify unrelated manually configured sites. Change `apache_listen_ip`, `apache_listen_port` and `apache_listen_port_ssl` to configure listeners. Use brackets for IPv6 literal addresses.

Certbot creates certificates using `certonly --webroot` and a single domain-list calculation. It requests certificates only when missing, expired or when requested SANs differ. The secondary still accepts the global alias in Apache, but HTTP-01 cannot provide a valid certificate for that alias unless the public challenge reaches that server. DNS failover alone does not provide seamless HTTPS; DNS-01 is recommended for independently obtaining global-domain certificates on both machines. DNS-01 has not been implemented in this role.

Existing certificate lineages must already use a compatible renewal method. One-time migration from Apache or standalone authentication is handled outside this role (see the migration section). The former `apache_certbot_migrate_existing` variable is no longer used.

The packaged `certbot.timer` is enabled by default, and its successful-renewal deploy hook validates and gracefully reloads Apache. Set `apache_certbot_renewal: false` to disable the timer or use `apache_certbot_renewal_schedule` with a systemd OnCalendar expression. Ordinary Ansible changes use `apache_restart_state` (default `restarted`). Apache configuration is checked before service changes; an invalid newly rendered site restores the previous managed file and symbolic links where possible.

## Reverse proxy

Use a `proxy` list on any site. A route consists of `path` (default `/`), `url` and optional `websocket: true`. Specific paths are rendered before the root route. Existing `name`, `protocol`, `ip`, `port` mappings remain accepted. Legacy names such as `chipieCam` are normalized to `/chipieCam` (existing leading and trailing slashes are preserved); generated legacy backend URLs use the same trailing-slash convention. An explicit `path` takes precedence over `name` and must start with `/`. Explicit URLs are not rewritten. Existing `type: proxy` or `type: dockerGit` with top-level `ip` and `port` still creates a root route if none is defined; `httpsNotSupported: true` selects HTTP instead of the legacy HTTPS default. Explicit URLs are preferred.

```yaml
proxy:
  - path: /api/v1/ws
    url: ws://127.0.0.1:2342/api/v1/ws
  - path: /
    url: http://127.0.0.1:2342/
    websocket: true
```

This explicit WebSocket path is an example for PhotoPrism compatibility, not an application-specific rule. Validate your actual backend path and protocol. HTTPS/WSS backends verify the remote certificate by default. The policy applies to all TLS backends of one virtual host, including explicit routes and the generated root route. HTTP/WS-only sites do not receive SSL proxy directives. `proxy_preserve_host: true` forwards the incoming Host header; it is not a substitute for verifying the backend hostname.

| Site option | Default | Purpose |
|---|---|---|
| `proxy_verify_tls` | `true` | Validate certificate chain and expiry. Set false only for explicitly trusted/unverifiable backends. |
| `proxy_verify_depth` | `5` | Maximum certificate chain verification depth. Apache's own default of 1 can reject valid chains with intermediates. |
| `proxy_check_peer_name` | `true` | Verify certificate identity against the backend URL hostname. Can be disabled independently of chain verification. |
| `proxy_ca_file` | `/etc/ssl/certs/ca-certificates.crt` | Trusted CA bundle on the managed host. |

For a local HTTPS backend with a CA-signed certificate issued for a hostname instead of 127.0.0.1 (for example, Woodpecker):

```yaml
proxy:
  - path: /
    url: https://127.0.0.1:8001/
    websocket: true
proxy_verify_tls: true
proxy_check_peer_name: false
# proxy_verify_depth: 5  # default
```

Prefer the certificate's actual DNS name resolving to the local backend, so hostname verification can stay enabled. Disabling it still checks the chain and expiry but no longer authenticates the backend identity. The role explicitly aligns both Apache peer-name directives so an inherited legacy CN setting cannot silently conflict.

For a deliberately trusted loopback service with a self-signed certificate (for example, Syncthing):

```yaml
proxy:
  - path: /
    url: https://127.0.0.1:8384/
proxy_verify_tls: false
```

This disables chain, name and expiry checks on the backend connection only, not public HTTPS. Prefer a trusted local CA configured with `proxy_ca_file` where possible, or plain HTTP on a strictly loopback-only listener if the backend supports it. Do not disable verification for a remote/untrusted backend.

The role warns when custom global or site parameters contain SSL proxy directives. Remove redundant directives from `apache_global_vhost_settings` and `extra_parameters` to avoid overriding the generated policy; the latter is rendered after it. Apache 2.4.30+ also allows SSL proxy settings in backend URL-matching `<Proxy>` sections, which may override virtual-host settings. Per-route TLS options are deliberately not generated: overlapping backend URL patterns and shared proxy workers can make them ambiguous. Use separate virtual hosts for different trust policies; advanced custom configurations remain possible via `extra_parameters`, at the operator's responsibility.

## User directories (UserDir)

UserDir is managed once per server, independently of `apache_vhosts`. The role owns `mods-available/userdir.conf` and enables or disables the module according to `apache_userdir.enabled`. The server-wide defaults are:

```yaml
apache_userdir:
  enabled: false
  directory: public_html
  options: "MultiViews Indexes SymLinksIfOwnerMatch IncludesNoExec"
  allow_override: "FileInfo AuthConfig Limit Indexes"
  directory_index: "index.php index.html"
  disabled_users: [root]
```

Every key is optional; supply only overrides, for example in group_vars or host_vars. The module is disabled by default, but its standard configuration is still rendered. To enable it, set `apache_userdir: {enabled: true}`. Do not list `userdir` in `apache_mods_enabled` or `apache_mods_disabled`, or declare it inside an individual site. The role always excludes root, even when `disabled_users` is replaced. The defaults preserve Debian's conventional method restrictions (`Require method GET POST OPTIONS`), symlink ownership checks and .htaccess policy. The generated Directory section grants no broader methods or filesystem permissions. Existing custom content in the packaged module configuration will be replaced; move supported settings to this mapping before running the role.

For directory browsing with symlinks of different ownership, for example:

```yaml
apache_userdir:
  enabled: true
  options: "Indexes FollowSymLinks"
  allow_override: "None"
  directory_index: disabled
```

Use `FollowSymLinks` only if deliberately allowing links to any readable target; `SymLinksIfOwnerMatch` is safer. `directory_index: disabled` requests automatic listing (with `Indexes`) rather than index-file lookup. The default instead serves index.php or index.html when present. `allow_override: "None"` prevents .htaccess from changing listing settings, but also disables any access rules defined in those files: review them before changing this setting. The role supports a relative subdirectory of the user's home (e.g. `web/public`); the generated filesystem authorization covers standard homes under `/home/*`. It neither creates directories nor changes permissions, and does not change PHP handlers. If changing the directory name, review existing PHP or other handler configuration tied to public_html.

Global UserDir applies to ordinary static virtual hosts; the normal document root's `options` and `indexes` remain separate unless its filesystem path overlaps a user directory. On protected static sites, the role applies the existing site authorization to both regular URLs and UserDir URLs. Only the UserDir URL section uses `AuthMerging And`, combining the site policy with the applicable directory requirements; this avoids weakening filesystem authorization or changing ordinary URL authorization. Existing proxy routes are not excluded or rewritten. A catch-all proxy intercepts UserDir URLs, and proxy-containing sites retain their existing Location authorization. The `public_files` policy is specific to a site's document root/browse alias and does not restrict unrelated UserDir files; use a regular protected static site if UserDir must require authentication. Any custom Directory, Files or Location rules can still override defaults; review them separately.

For troubleshooting on the target server:

```sh
apache2ctl -M | grep -E 'userdir|autoindex|dir_module'
apache2ctl -S
grep -RiEn 'UserDir|DirectoryIndex|Options|Require|AuthMerging|ProxyPass|SetHandler' /etc/apache2/mods-enabled /etc/apache2/conf-enabled /etc/apache2/sites-enabled
namei -l /home/USERNAME/public_html
sudo -u www-data test -x /home/USERNAME/public_html
sudo -u www-data test -r /home/USERNAME/public_html
```

Test the correct HTTPS virtual host and the URL `/~USERNAME/` (including the trailing slash). Apache needs traverse permission on every ancestor and read permission on the files and directory to list them, including any symlink target. Check ACLs as well as Unix modes. A successful `apache2ctl configtest` only confirms syntax; inspect the site's error log for authorization, symlink and index lookup failures. Matching Directory/Files/Location or .htaccess directives outside the role can still affect access; do not work around them with a broad public grant or recursive permission changes.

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

## Deploy prebuilt applications

Artifact production and hosting are external to this role. For example, Woodpecker CI can build a Go or C binary and publish it to an existing HTTPS endpoint. The Apache role downloads it directly on every selected server. There is no build tool installation, artifact server, publication task or separate artifact deployment type.

Extend the existing ordered `configuration` list:

```yaml
configuration:
  - path: bin/collector
    url: https://artifacts.example.com/openvpn-monitor/linux-amd64/collector
    checksum: sha256:https://artifacts.example.com/openvpn-monitor/linux-amd64/collector.sha256
    mode: '0755'
  - path: static
    archive:
      url: https://artifacts.example.com/openvpn-monitor/assets.tar.gz
      checksum: "sha256:{{ monitor_assets_sha256 }}"
  - path: tools
    archive:
      source: tools.tar.gz
      remote_src: true
```

The URL fields require a SHA-256 digest or an HTTP(S) URL serving a checksum file understood by Ansible `get_url`. Prefer HTTPS, immutable versioned URLs and independently supplied digests for stronger integrity. A mutable URL with a mutable checksum URL follows the latest published version when the role runs, without recompiling. The target host needs network access. Parent directories for single-file downloads must already exist. Archives from the controller use `archive.source` (relative to the playbook's `files/`), or `archive.remote_src: true` (relative to the site's installation directory). URL archives are privately cached beneath the registry and the cache is removed on site deletion. Use only trusted archives: their contents, paths, permissions and executable files are controlled by the publisher. Extraction uses Ansible unarchive, merges into the destination without deleting stale files, and creates the destination directory if needed. Use a dedicated directory for archives, rather than mixing them with application data. Archive `mode` sets the destination directory mode; owner/group also apply to extracted content. tar or unzip must be available as appropriate. No language-specific tooling is installed.

## Generic application commands

Commands run in inventory order within their specified stage. They use an explicit argument list (not a shell), and are independent of application language.

```yaml
commands:
  - name: Prepare runtime directory
    stage: after_deploy
    argv: [mkdir, -p, bin]
    creates: bin
  - name: Initialize collector database
    stage: after_configuration
    argv: [./bin/collector, --setup]
    creates: /var/lib/openvpn-monitor/setup-complete
  - name: Optional containerized command
    stage: after_configuration
    run: on_deploy
    docker:
      image: gcc:14
      user: '1000:1000'
    argv: [make]
    environment:
      BUILD_MODE: release
```

Use only the arguments supported by the application; the setup example assumes the command creates its completion marker. No command is run unless explicitly declared. Stages are:

| Stage | Timing |
| --- | --- |
| `before_deploy` | Before Git/link/directory deployment; default working directory is the installation directory's parent. |
| `after_deploy` | After Git/link/directory deployment, before database and configuration. |
| `after_configuration` (default) | After database and all configuration entries, including downloads and archives. |
| `after_services` | After Docker Compose and managed systemd units. |
| `after_apache` | After this site's HTTPS configuration and pending Apache handlers are applied. |

`run: always` is the default. `on_deploy` runs only if Git/link/directory changed in this execution; `on_configuration` runs if a configuration operation changed; `on_change` combines those two. Before deployment only `always` is valid; after deployment but before configuration, `on_configuration` is not valid. These flags refer to the current run, not a persistent build fingerprint, so a failed conditional command may require an explicit retry using `always`. For setup commands prefer an idempotent command or a real `creates`/`removes` guard (host paths, relative to installation directory if not absolute). Native commands support `chdir` (relative or absolute), `user` (Ansible become), and `environment`. Commands default to `sensitive: true`; avoid embedding credentials in process arguments, and keep secret config files outside the document root.

Docker is optional and must already be installed and usable on the remote host. The role invokes `docker run --rm` with the site directory mounted read-write at `/workspace`, using that directory as the working directory. Set `docker.image` and optionally `docker.user` (container UID/GID); the image's normal entrypoint applies. Environment is passed by variable name. Docker commands cannot run before deployment or specify native `user`/`chdir`. Images are not implicitly refreshed; use immutable tags/digests, or manage pulling separately. The role does not mount the Docker socket or grant privileged mode. Docker images and command declarations are trusted administrator inputs.

## Application systemd services and timers

The following example pairs Git-managed PHP with a CI-built collector. A unit source is a file already on the managed host, relative to the site installation directory or absolute. Alternatively use inline `content`. Units are installed under `/etc/systemd/system` with root ownership and mode 0644; put credentials in a separate protected file, not in units.

```yaml
apache_vhosts:
  - servername: vpn-monitor
    servers: [ca]
    type: git
    project_repository: https://github.com/dangherve/openvpnMonitor.git
    repository_version: master
    subDirectory: /public
    commands:
      - stage: after_deploy
        argv: [mkdir, -p, bin]
        creates: bin
    configuration:
      - path: bin/collector
        url: "https://artifacts.example.com/openvpn-monitor/{{ ansible_architecture }}/collector"
        checksum: "sha256:{{ monitor_collector_sha256 }}"
        mode: '0755'
      - path: collector.yml
        content: "{{ collector_settings | to_nice_yaml }}"
        mode: '0600'
    services:
      - name: openvpn-monitor-collector.service
        content: |
          [Unit]
          Description=OpenVPN monitor collector
          After=network-online.target
          [Service]
          ExecStart=/var/www/vpn-monitor/bin/collector --config /var/www/vpn-monitor/collector.yml
          Restart=on-failure
          [Install]
          WantedBy=multi-user.target
        watch: [bin/collector, collector.yml]
        stop_on_disable: true
```

This is an illustrative inventory: adjust paths, private configuration placement and executable arguments to the actual application and do not expose the Git checkout or secrets through Apache. The same `services` list accepts `.timer` units. Set `enabled: false` for a unit that should not start at boot; `state: stopped` explicitly stops it, while `state: unmanaged` installs a definition without starting/stopping it (useful for a timer-triggered oneshot service, with `enabled: false`). Defaults are `enabled: true`, `state: started`, `restart_on_change: true`, `stop_on_disable: false` and an empty `watch` list.

Each service's fingerprint includes its unit and the content checksums of explicitly watched regular files, not the whole Git repository. A PHP-only change will not restart a Go collector unless a watched file changes. Missing files are detected when they appear or disappear; directories are not supported. The last successfully applied fingerprint is stored in a private unit ownership record, so a later run can identify a previously unapplied update. A changed unit triggers daemon reload; only started units with a relevant changed fingerprint are restarted. Unit names must be unique per host, and pre-existing unmanaged units are never adopted automatically. Use an application-specific service name. Check mode skips systemd lifecycle changes.

Removing a unit from an active site's service list stops/disables and deletes the role-owned unit. Disabled sites (including servers no longer selected) retain definitions; only units with `stop_on_disable: true` stop and disable. An absent site, or a removed site with purge enabled, also stops/disables and deletes its owned unit files and ownership records. The role does not remove external services, external config, or arbitrary files declared in commands. Install units before their corresponding timers in the inventory.

## Access and indexes

Default directory options retain the previous HTTPS behavior: `Indexes FollowSymLinks MultiViews` and no overrides. Set global `apache_options` and `apache_allow_override`, or per-site `options`, `indexes`, and `allow_override`. Disabling Indexes alone does not make files private.

Use `access.allowed_ips` for trusted VPN/LAN addresses and `access.users` for Basic authentication. If both are defined, either satisfies the requirement by default; set `mode: all` to require both. Legacy `auth: [{login: ..., pass: ...}]` is still supported. When behind a trusted reverse proxy configure the real client address correctly before using IP rules.

For static public file-sharing directories, `access.public_files: true` requires at least one authentication method. Direct file URLs are public; same-path directory browsing requires credentials or a trusted IP. With `browse_path: /browse/`, the public path has indexing disabled and the protected alias enables indexing. Only put intended public files in this document root; guessing file URLs is possible. Keep secrets, repositories, private files and executable application scripts out of it. Public file-sharing ignores general directory options to prevent index and content-negotiation bypasses. Test both access modes on your Apache version before exposing a production directory.

`extra_parameters` adds trusted inventory directives to the virtual host. Enable `apache_analyze_extra_parameters: true` to report repeated directive names per host without displaying their values.

## Lifecycle and deletion

Default `state: present` deploys and enables the site. `state: disabled` removes enabled virtual host links but keeps application files, database and configuration. `state: absent` removes configuration, registered owned data, registered logs and matching DNS records. Certificates, database users, shared databases, Docker volumes and arbitrary external configuration files are preserved; a removed certificate lineage may need manual `certbot delete --cert-name NAME` after checking it is unused.

**Automatic destructive cleanup is opt-in.** Set `apache_purge_unmanaged_sites: true` only when the full authoritative website list is provided on each host. The role keeps nonsecret resource records under `apache_registry_directory`. An absent website with no record only removes known Apache configuration, not unidentifiable data. First run with purge disabled to build the registry for existing sites. Existing data is not assumed to belong to this role; if appropriate, explicitly adopt it with `cleanup_data: true` or `cleanup_database: true` on a present site. A path may be removed only below a configured `apache_cleanup_roots` entry (default `apache_dest_dir`); add a specific root for owned installations elsewhere. A symbolic link is removed without touching its target. Shared or unsafe paths and databases referenced by another local record or inventory site are preserved. Ensure a database is not shared with external applications before adopting it; dropping a database on a replicated MariaDB server can propagate the deletion. Do not enable purge with partial inventory or an empty website list unless removal of all recorded sites is intentional.

## Migration from the older role

Normal deployment and removal no longer inspect or delete old per-site HTTP files, the old `000.conf` symlink or Certbot-generated `-le-ssl.conf` files, and no longer inspect or migrate old Certbot authenticators. Use the separately supplied local `apache_legacy` role for one-time cleanup, not as a permanent dependency. It is intentionally not included in this Git repository.

On servers that have not yet migrated, back up Apache configuration, disable/remove only the known old HTTP site definitions with `apache_legacy`, then run this role to install the shared redirect and current HTTPS sites. Run the legacy cleanup again after deployment if any Certbot-generated HTTPS files were retained pending a working replacement. Migrate explicitly selected existing renewal lineages only after the ACME webroot is reachable. Check `apache2ctl configtest` and `certbot renew --dry-run` before removing the temporary migration role from the playbook. Existing certificates, application data and databases are not deleted by the migration.

1. Run initially with `apache_purge_unmanaged_sites: false`, and retain a copy of your existing site inventory.
2. Remove `secure_only`: HTTPS is mandatory. Replace `noReplication` with `servers: [primary]`; the old key now fails preflight rather than silently deploying on every host.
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
for test in render configuration registry dns application; do
    ansible-playbook -i localhost, -c local "tests/$test.yml" || exit 1
done
sh tests/multihost.sh
```

These cover placement, virtual host rendering (including backend TLS policies and UserDir authorization and indexes), local application configuration, registry deletion safeguards, DNS transaction generation, archive extraction/idempotence, command conditions, mocked Docker argv, verified HTTP downloads, systemd restart decisions, and unit ownership cleanup planning. The multi-host test runs the actual prepare/deployment dispatchers and application configuration against two isolated local inventory hosts with different order and membership; it substitutes TLS/registry boundaries and checks the rendered vhost and actual Ansible include grouping. The same test script also verifies current HTTPS site disable and removal without legacy migration, and exercises the global UserDir template and idempotent module enable/disable using simulated Apache commands. A deployment on a test Apache/BIND host is still required for end-to-end TLS, access control, site lifecycle, Certbot, Docker, systemd and database validation.
