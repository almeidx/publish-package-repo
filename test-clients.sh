#!/usr/bin/env bash
# Builds the action's image, has test.sh publish to a local S3 server in it, then installs version
# 1.0.3 of the `tool` package from the result with the real clients: apt on Debian, dnf on AlmaLinux.
# Needs docker or podman.
set -euo pipefail
cd "$(dirname "$0")"

docker="$(command -v docker || command -v podman)"
bucket="$(mktemp -d)"
# Under docker the files in it belong to root.
trap 'rm -rf "$bucket" 2> /dev/null || true' EXIT
chmod 755 "$bucket"

"$docker" build --quiet --tag publish-package-repo . > /dev/null
"$docker" run --rm --user 0 -v "$PWD/test.sh:/test.sh:ro,z" -v "$bucket:/bucket:z" \
  --entrypoint /test.sh publish-package-repo /bucket

client() {
  echo "== $1"
  "$docker" run --rm -v "$bucket:/repo:ro,z" "$1" sh -euc "$2"
}

apt='
  install -d /etc/apt/keyrings
  cp /repo/key.asc /etc/apt/keyrings/testrepo.asc
  echo "deb [signed-by=/etc/apt/keyrings/testrepo.asc] file:/repo/apt stable main" > /etc/apt/sources.list.d/testrepo.list
  rm -f /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources
  apt-get update
  apt-get install -y tool
  [ "$(tool)" = 1.0.3 ]
'
client debian:stable-slim "$apt"
client debian:11-slim "$apt"

dnf='
  printf "%s\n" "[testrepo]" "name=testrepo" "baseurl=file:///repo/rpm/\$basearch" gpgcheck=1 repo_gpgcheck=1 \
    "gpgkey=file:///repo/key.asc" > /etc/yum.repos.d/testrepo.repo
  dnf -y --disablerepo="*" --enablerepo=testrepo install tool
  [ "$(tool)" = 1.0.3 ]
'
client almalinux:9 "$dnf"
client almalinux:10 "$dnf"

echo "All clients installed the package"
