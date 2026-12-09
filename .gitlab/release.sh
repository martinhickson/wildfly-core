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

mvn -B -e -s "${settings}" versions:set -DnewVersion="${RELEASE_VERSION}" -DgenerateBackupPoms=false
version=$(mvn -B -ntp -s "${settings}" help:evaluate -Dexpression=project.version -q -DforceStdout)
if [ "$version" != "${RELEASE_VERSION}" ]; then
  echo "Version mismatch. Expected ${RELEASE_VERSION}, got ${version}"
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

project_name() {
  awk '
    /<parent>/ { parent = 1 }
    /<\/parent>/ { parent = 0 }
    parent == 0 && /<name>/ {
      line = $0
      sub(/.*<name>/, "", line)
      sub(/<\/name>.*/, "", line)
      print line
      exit
    }
  ' "$1"
}

declare -A name_to_id
declare -A name_to_pom
while IFS= read -r pom_path; do
  module_name=$(project_name "${pom_path}")
  [ -n "${module_name}" ] || continue
  module_id=$(project_artifact_id "${pom_path}")
  if [ -n "${name_to_id[${module_name}]:-}" ] && [ "${name_to_id[${module_name}]}" != "${module_id}" ]; then
    echo "Two modules share the name ${module_name}"
    exit 1
  fi
  name_to_id["${module_name}"]="${module_id}"
  name_to_pom["${module_name}"]="${pom_path#./}"
done < <(find . -name pom.xml -not -path './.git/*' -not -path '*/target/*')

pom_paths=()
artifact_ids=()
while IFS= read -r line; do
  case "${line}" in
    *"Building "*" ${RELEASE_VERSION}"*"["*"/"*"]"*) ;;
    *) continue ;;
  esac
  rest=${line#*Building }
  module_name=${rest%% ${RELEASE_VERSION}*}
  module_id=${name_to_id[${module_name}]:-}
  if [ -z "${module_id}" ]; then
    echo "No artifactId for reactor module: ${module_name}"
    exit 1
  fi
  pom_paths+=("${name_to_pom[${module_name}]}")
  artifact_ids+=("${module_id}")
done < "${install_log}"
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
