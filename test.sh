#!/usr/bin/env bash
# Publishes two versions of a package to a local S3 server, then checks what pacman and the dnf
# metadata see. Runs inside the action's image:
#   docker build -t publish-package-repo . &&
#     docker run --rm -v "$PWD/test.sh:/test.sh:ro" --entrypoint /test.sh publish-package-repo
set -euo pipefail

tmp="$(mktemp -d)"
cd "$tmp"

mkdir -p s3/pkgs
rclone serve s3 --auth-key test,test-secret --addr 127.0.0.1:9000 "$tmp/s3" &
trap 'kill $!' EXIT
until (exec 3<> /dev/tcp/127.0.0.1/9000) 2> /dev/null; do sleep 0.2; done

export REPO_NAME=testrepo BUCKET=pkgs REGION=auto PROVIDER=Rclone
export ENDPOINT=http://127.0.0.1:9000 ACCESS_KEY_ID=test SECRET_ACCESS_KEY=test-secret

# repo-add reads only the metadata of a package.
make_pkg() {
  printf '%s\n' 'pkgname = demo' 'pkgbase = demo' "pkgver = $1-1" 'pkgdesc = Demo' 'url = https://example.com' \
    'builddate = 0' 'packager = test' 'size = 0' 'arch = x86_64' > .PKGINFO
  bsdtar --zstd -cf "out/demo-$1-1-x86_64.pkg.tar.zst" .PKGINFO
}

make_rpm() {
  printf '%s\n' 'Name: demo' "Version: $1" 'Release: 1.fc45' 'Summary: Demo' 'License: MIT' \
    '%description' 'Demo' '%files' > demo.spec
  rpmbuild --quiet -bb --define "_topdir $tmp/rpmbuild" --define "_rpmdir $tmp/out" \
    --define '_rpmfilename %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' demo.spec
}

mkdir out
for version in 1.0.0 1.0.1; do
  rm -f out/*
  make_pkg "$version"
  make_rpm "$version"
  PACKAGES='out/*.pkg.tar.zst out/*.rpm' /publish.sh
done

# The server keeps the bucket in this directory.
ln -s s3/pkgs check
find check/ -type f | sort

# pacman: the repository offers the second version, and its package passes the checksum in the index.
printf '%s\n' '[options]' 'Architecture = x86_64' '[testrepo]' 'SigLevel = Optional TrustAll' \
  "Server = file://$tmp/check/arch/\$arch" > pacman.conf
mkdir db cache
pacman=(pacman --config pacman.conf --dbpath db --cachedir cache --noconfirm)
"${pacman[@]}" -Sy
[ "$("${pacman[@]}" -Si demo | sed -n 's/^Version *: //p')" = 1.0.1-1 ]
"${pacman[@]}" -Sw demo
[ "$(echo check/arch/x86_64/*.pkg.tar.zst)" = check/arch/x86_64/demo-1.0.1-1-x86_64.pkg.tar.zst ]

# dnf: the metadata lists only the second version, and the first package is gone.
primary="$(bsdcat check/fedora/45/x86_64/repodata/*-primary.xml.*)"
grep -q 'ver="1.0.1"' <<< "$primary"
! grep -q 'ver="1.0.0"' <<< "$primary"
[ "$(echo check/fedora/45/x86_64/*.rpm)" = check/fedora/45/x86_64/demo-1.0.1-1.fc45.x86_64.rpm ]

echo "All checks passed"
