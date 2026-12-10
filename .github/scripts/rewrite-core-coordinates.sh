#!/usr/bin/env bash
# Rewrite org.wildfly.core coordinates to the published groupId. Does not commit.
# Usage: rewrite-core-coordinates.sh <groupId>
set -euo pipefail

release_group_id="${1:?groupId required}"
script_dir=$(cd "$(dirname "$0")" && pwd)

bash "${script_dir}/rewrite-group-id.sh" org.wildfly.core "${release_group_id}"
if [ "${release_group_id}" = "org.wildfly.core" ]; then
  exit 0
fi

find . -type f \( -name '*.xml' -o -name '*.yaml' -o -name '*.yml' -o -name '*.properties' \) \
  -not -path './.git/*' -not -path './.github/*' -not -path '*/target/*' -print0 |
  while IFS= read -r -d '' file; do
    if grep -q 'org\.wildfly\.core:' "$file"; then
      sed -i "s|org\\.wildfly\\.core:|${release_group_id}:|g" "$file"
    fi
    if grep -q 'org\.wildfly\.core\.wildfly-.*\.shaded' "$file"; then
      sed -i \
        -e "s|org\\.wildfly\\.core\\.wildfly-cli\\.shaded|${release_group_id}.wildfly-cli.shaded|g" \
        -e "s|org\\.wildfly\\.core\\.wildfly-elytron-tool-wrapper\\.shaded|${release_group_id}.wildfly-elytron-tool-wrapper.shaded|g" \
        "$file"
    fi
  done
