#!/bin/sh
# Use real Ansible hosts and role includes, but no live ACME or root-owned registry.
set -eu
role=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir -p "$fixture/roles/apache"
for directory in tasks defaults vars templates handlers meta; do
    cp -R "$role/$directory" "$fixture/roles/apache/"
done

# Replace only the external TLS/registry boundaries in the isolated role copy.
# The production dispatcher, configuration tasks, and vhost template are used.
cat > "$fixture/roles/apache/tasks/https.yml" <<'YAML'
---
- name: Render test HTTPS configuration without requesting certificates
  template:
    src: vhosts_ssl.conf.j2
    dest: "{{ apache_site_available_location }}/{{ website.id }}_ssl.conf"
    mode: '0644'
YAML
cat > "$fixture/roles/apache/tasks/record.yml" <<'YAML'
---
- name: Record test website execution
  set_fact:
    _test_deployed_ids: "{{ _test_deployed_ids | default([]) + [website.id] }}"
YAML

# Run from the isolated playbook directory so static relative imports cannot
# accidentally resolve files from the real checkout.
cp "$role/tests/multihost.yml" "$fixture/playbook.yml"
cd "$fixture"

# Disable ANSI coloring so assertions about actual include grouping are stable.
if ! ANSIBLE_ROLES_PATH="$fixture/roles" ANSIBLE_NOCOLOR=1 \
    ansible-playbook -i fr,ca, -c local --forks 2 "$fixture/playbook.yml" \
    -e "test_root=$fixture" > "$fixture/run.log" 2>&1; then
    cat "$fixture/run.log"
    exit 1
fi
cat "$fixture/run.log"

# A successful run alone is insufficient: verify that shared sites were really
# grouped into a single include for both hosts, not processed host by host.
python3 - "$fixture/run.log" <<'PY'
import re
import sys
from pathlib import Path

log = Path(sys.argv[1]).read_text()
for task_file, expected in [('prepare-site.yml', 5), ('site.yml', 4), ('configuration-path.yml', 6)]:
    groups = re.findall(r'included: .*?/' + re.escape(task_file) + r' for ([^\n]+)', log)
    shared = sum(set(group.split(' => ', 1)[0].split(', ')) == {'ca', 'fr'} for group in groups)
    assert shared == expected, (task_file, groups, shared, expected)
print('Verified shared preparation and deployment includes on both hosts.')
PY

# Normal site disable/absence must still remove current HTTPS configuration.
# The isolated fixture must not reload the real Apache installation.
cat > "$fixture/roles/apache/handlers/main.yml" <<'YAML'
---
- name: Record Apache restart notification
  debug:
    msg: Apache restart would be requested.
  listen: restart apache
YAML
cp "$role/tests/lifecycle.yml" "$fixture/lifecycle.yml"
ANSIBLE_ROLES_PATH="$fixture/roles" ANSIBLE_NOCOLOR=1 \
    ansible-playbook -i localhost, -c local "$fixture/lifecycle.yml" \
    -e "test_root=$fixture"

# Exercise dedicated UserDir configuration and module activation with mocked
# Apache commands; the real module and template tasks run in isolation.
cp "$role/tests/userdir.yml" "$fixture/userdir.yml"
ANSIBLE_ROLES_PATH="$fixture/roles" ANSIBLE_NOCOLOR=1 \
    ansible-playbook -i localhost, -c local "$fixture/userdir.yml" \
    -e "test_root=$fixture"
