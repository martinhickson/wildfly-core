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
mvn -U -B -e -s "${settings}" -Dquickly install -DskipTests=true

bash .github/scripts/rewrite-group-id.sh org.wildfly.core io.github.martinhickson

repo="central::default::https://repoaws.bravurasolutions.net/artifactory/ext-release-local"
echo "deploy repository id=central url=https://repoaws.bravurasolutions.net/artifactory/ext-release-local"
grep -m1 '<groupId>' pom.xml

echo "---- deploy to ${repo} ----"
mvn -B -e -s "${settings}" -Dmaven.repo.local=./.m2 \
  deploy -DskipTests=true -DnoCompile -Dgalleon.skip=true -Dwildfly.provision.skip=true \
  -DaltDeploymentRepository="${repo}" \
  -DretryFailedDeploymentCount=10
