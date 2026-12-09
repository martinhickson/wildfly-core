#!/usr/bin/env bash
# Manual release dispatch. Install first, then publish io.github.martinhickson
# to ext-release-local with the Artifactory group credentials.
set -euo pipefail

if [ -z "${JFA_USER:-}" ] || [ -z "${JFA_PASS:-}" ]; then
  echo "JFA_USER and JFA_PASS are required. They are the Artifactory group variables."
  exit 1
fi
if [ -z "${RELEASE_VERSION:-}" ]; then
  echo "RELEASE_VERSION is required. Set it when you run the pipeline."
  exit 1
fi

echo "Release version ${RELEASE_VERSION}"
settings=$(mktemp)
chmod 600 "${settings}"
trap 'rm -f "${settings}"' EXIT
bash .gitlab/write-settings.sh "${settings}"

# The release tag already contains this version. Do not rewrite it.
version=$(awk '
  /<parent>/ { parent = 1 }
  /<\/parent>/ { parent = 0 }
  parent == 0 && /<version>/ {
    line = $0
    sub(/.*<version>/, "", line)
    sub(/<\/version>.*/, "", line)
    gsub(/[ \t]/, "", line)
    print line
    exit
  }
' pom.xml)
if [ "$version" != "${RELEASE_VERSION}" ]; then
  echo "Version mismatch. The tag has ${version}, and RELEASE_VERSION is ${RELEASE_VERSION}"
  exit 1
fi

echo "Install the release before rewriting the groupId"
install_log=$(mktemp)
mvn -U -B -e -s "${settings}" -Dquickly install -DskipTests=true | tee "${install_log}"

project_artifact_id() {
  awk '
    /<parent>/ { parent = 1 }
    /<\/parent>/ { parent = 0 }
    parent == 0 && /<artifactId>/ {
      line = $0
      sub(/.*<artifactId>/, "", line)
      sub(/<\/artifactId>.*/, "", line)
      gsub(/[ \t]/, "", line)
      print line
      exit
    }
  ' "$1"
}

declare -A id_to_pom
while IFS= read -r pom_path; do
  module_id=$(project_artifact_id "${pom_path}")
  [ -n "${module_id}" ] || continue
  id_to_pom["${module_id}"]="${pom_path#./}"
done < <(find . -name pom.xml -not -path './.git/*' -not -path '*/target/*')

pom_paths=()
artifact_ids=()
declare -A seen_id
while read -r module_id; do
  [ -n "${id_to_pom[${module_id}]:-}" ] || continue
  [ -n "${seen_id[${module_id}]:-}" ] && continue
  seen_id["${module_id}"]=1
  pom_paths+=("${id_to_pom[${module_id}]}")
  artifact_ids+=("${module_id}")
done < <(grep -oE ' @ [A-Za-z0-9._-]+ ---' "${install_log}" | sed -E 's/^ @ //; s/ ---$//')
rm -f "${install_log}"
if [ "${#artifact_ids[@]}" -eq 0 ]; then
  echo "The install log did not list the reactor modules"
  exit 1
fi
echo "Reactor modules: ${#artifact_ids[@]}"

release_group_id=io.github.martinhickson
bash .github/scripts/rewrite-group-id.sh org.wildfly.core "${release_group_id}"
find . -type f \( -name '*.xml' -o -name '*.yaml' -o -name '*.yml' -o -name '*.properties' \) \
  -not -path './.git/*' -not -path './.github/*' -print0 |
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
find . -type d \( \
    -path '*/target/module-templates' -o \
    -path '*/galleon-feature-pack/target/resources' -o \
    -path '*/target/resources/packages/org.wildfly.core.wildfly-cli.shaded' -o \
    -path '*/target/resources/packages/org.wildfly.core.wildfly-elytron-tool-wrapper.shaded' \
  \) -print0 | xargs -0 -r rm -rf

repo="central::default::https://repoaws.bravurasolutions.net/artifactory/ext-release-local"
echo "deploy repository id=central url=https://repoaws.bravurasolutions.net/artifactory/ext-release-local"
grep -m1 '<groupId>' pom.xml

exclude='!testsuite/unstable-api-annotation/feature-pack/feature-pack,!testsuite/unstable-api-annotation/tests'
resume=()
while true; do
  log=$(mktemp)
  echo "---- deploy ${resume[*]:-reactor} to ${repo} ----"
  set +e
  mvn -B -e -s "${settings}" -Dmaven.repo.local=./.m2 \
    deploy -DskipTests=true -DnoCompile -Dgalleon.skip=true -Dwildfly.provision.skip=true \
    -pl "${exclude}" \
    "${resume[@]}" \
    -DaltDeploymentRepository="${repo}" \
    -DretryFailedDeploymentCount=10 | tee "${log}"
  status=${PIPESTATUS[0]}
  set -e
  if [ "${status}" -eq 0 ]; then
    rm -f "${log}"
    break
  fi
  if ! grep -q 'HTTP Status: 409' "${log}"; then
    rm -f "${log}"
    exit "${status}"
  fi
  failed=$(sed -n 's/.* on project \([^ :]*\):.*/\1/p' "${log}" | head -1)
  rm -f "${log}"
  if [ -z "${failed}" ]; then
    echo "Deploy failed with 409 and the module name was not in the log"
    exit "${status}"
  fi
  echo "Already published: ${failed}"
  next=""
  found=0
  for i in "${!artifact_ids[@]}"; do
    if [ "${found}" -eq 1 ]; then
      case "${pom_paths[$i]}" in
        testsuite/unstable-api-annotation/feature-pack/feature-pack/pom.xml|testsuite/unstable-api-annotation/tests/pom.xml)
          continue
          ;;
      esac
      next="${artifact_ids[$i]}"
      break
    fi
    if [ "${artifact_ids[$i]}" = "${failed}" ]; then
      found=1
    fi
  done
  if [ -z "${next}" ]; then
    echo "No further modules after ${failed}"
    break
  fi
  if [ "${resume[*]:-}" = "-rf :${next}" ]; then
    echo "Deploy did not advance past ${failed}"
    exit 1
  fi
  resume=(-rf ":${next}")
done
