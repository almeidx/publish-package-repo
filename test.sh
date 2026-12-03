#!/usr/bin/env bash
# Publishes versions of some packages to a local S3 server, signed with a throwaway key, then checks
# that pacman, rpm and gpg accept the result, and that a run waits for the lock. Runs inside the
# action's image, see test-clients.sh. With a directory as argument, leaves the bucket there.
set -euo pipefail

tmp="$(mktemp -d)"
cd "$tmp"

mkdir -p s3/pkgs
RCLONE_CONFIG=/notfound rclone serve s3 --auth-key test,test-secret --addr 127.0.0.1:9000 "$tmp/s3" &
server=$!
trap 'kill $server' EXIT
until (exec 3<> /dev/tcp/127.0.0.1/9000) 2> /dev/null; do sleep 0.2; done

export REPO_NAME=testrepo BUCKET=pkgs REGION=auto PROVIDER=Rclone
export ENDPOINT=http://127.0.0.1:9000 ACCESS_KEY_ID=test SECRET_ACCESS_KEY=test-secret

mkdir -m 700 keygen
gpg=(gpg --homedir keygen --batch --quiet)
"${gpg[@]}" --passphrase '' --quick-generate-key 'test <test@example.com>' ed25519 sign never
GPG_PRIVATE_KEY="$("${gpg[@]}" --armor --export-secret-keys)"
export GPG_PRIVATE_KEY
fingerprint="$("${gpg[@]}" --list-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }')"

# The image has no diffutils.
cmp() {
  [ "$(sha256sum < "$1")" = "$(sha256sum < "$2")" ]
}

# repo-add reads only the metadata of a package.
make_pkg() {
  printf '%s\n' 'pkgname = demo' 'pkgbase = demo' "pkgver = $1-1" 'pkgdesc = Demo' 'url = https://example.com' \
    'builddate = 0' 'packager = test' 'size = 0' 'arch = x86_64' > .PKGINFO
  bsdtar --zstd -cf "out/demo-$1-1-x86_64.pkg.tar.zst" .PKGINFO
}

# make_rpm <name> <version> <release>: /usr/bin/<name> prints the version. In the format and with
# the compression every rpm reads.
make_rpm() {
  printf '%s\n' "Name: $1" "Version: $2" "Release: $3" 'Summary: Demo' 'License: MIT' \
    '%description' 'Demo' \
    '%install' 'mkdir -p %{buildroot}/usr/bin' \
    "printf '#!/bin/sh\necho %{version}\n' > %{buildroot}/usr/bin/%{name}" 'chmod 755 %{buildroot}/usr/bin/%{name}' \
    '%files' '/usr/bin/%{name}' > demo.spec
  rpmbuild --quiet -bb --define "_topdir $tmp/rpmbuild" --define "_rpmdir $tmp/out" \
    --define '_rpmfilename %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' \
    --define '_rpmformat 4' --define '_binary_payload w6.gzdio' demo.spec
}

# make_deb <version> <architecture>: /usr/bin/tool prints the version.
make_deb() {
  rm -rf deb
  mkdir -p deb/DEBIAN deb/usr/bin
  printf '%s\n' 'Package: tool' "Version: $1" "Architecture: $2" 'Maintainer: test <test@example.com>' \
    'Description: Demo' > deb/DEBIAN/control
  printf '#!/bin/sh\necho %s\n' "$1" > deb/usr/bin/tool
  chmod 755 deb/usr/bin/tool
  dpkg-deb --build --root-owner-group -Zgzip deb "out/tool_$1_$2.deb" > /dev/null
}

publish() {
  rm -rf out
  mkdir out
  make_pkg "$1"
  make_rpm demo "$1" 1.fc45
  make_rpm tool "$1" 1
  make_deb "$1" amd64
  make_deb "$1" arm64
  PACKAGES='out/*.pkg.tar.zst out/*.rpm out/*.deb' /publish.sh
}

publish 1.0.0
publish 1.0.1

# The server keeps the bucket in this directory.
ln -s s3/pkgs check
find check/ -type f | sort
pkg=demo-1.0.1-1-x86_64.pkg.tar.zst
rpm=demo-1.0.1-1.fc45.x86_64.rpm
tool_rpm=tool-1.0.1-1.x86_64.rpm

# pacman, requiring signatures on the index and the package: the repository offers the second
# version, and the first package is gone.
printf '%s\n' '[options]' 'Architecture = x86_64' '[testrepo]' 'SigLevel = Required' \
  "Server = file://$tmp/check/arch/\$arch" > pacman.conf
mkdir db cache
pacman_key=(pacman-key --config pacman.conf --gpgdir "$tmp/keyring")
"${pacman_key[@]}" --init
"${pacman_key[@]}" --add check/key.asc
"${pacman_key[@]}" --lsign-key "$fingerprint"
pacman=(pacman --config pacman.conf --dbpath db --cachedir cache --gpgdir "$tmp/keyring" --noconfirm)
"${pacman[@]}" -Sy
[ "$("${pacman[@]}" -Si demo | sed -n 's/^Version *: //p')" = 1.0.1-1 ]
"${pacman[@]}" -Sw demo
[ "$(echo check/arch/x86_64/*.pkg.tar.zst)" = "check/arch/x86_64/$pkg" ]

# dnf: the metadata is signed and lists only the second version, whose package is signed; the first
# package is gone. An RPM for a Fedora release and one for any distribution go to their own repository.
rpmkeys --dbpath "$tmp/rpmdb" --import check/key.asc
for published in "fedora/45/x86_64/$rpm" "rpm/x86_64/$tool_rpm"; do
  dir="check/${published%/*}"
  "${gpg[@]}" --verify "$dir/repodata/repomd.xml.asc" "$dir/repodata/repomd.xml"
  primary="$(bsdcat "$dir"/repodata/*-primary.xml.*)"
  grep -q 'ver="1.0.1"' <<< "$primary"
  ! grep -q 'ver="1.0.0"' <<< "$primary"
  [ "$(echo "$dir"/*.rpm)" = "check/$published" ]
  rpmkeys --dbpath "$tmp/rpmdb" --checksig "check/$published" | tee /dev/stderr | grep -q 'signatures OK'
  # The file the caller goes on to release is the signed one.
  cmp "out/${published##*/}" "check/$published"
done
cmp "out/$pkg.sig" "check/arch/x86_64/$pkg.sig"

# apt: the signed Release names the index of each architecture, which lists only the second version.
# test-clients.sh has apt check the hashes.
"${gpg[@]}" --verify check/apt/dists/stable/InRelease
"${gpg[@]}" --verify check/apt/dists/stable/Release.gpg check/apt/dists/stable/Release
[ "$(echo check/apt/pool/*)" = 'check/apt/pool/tool_1.0.1_amd64.deb check/apt/pool/tool_1.0.1_arm64.deb' ]
for arch in amd64 arm64; do
  packages="check/apt/dists/stable/main/binary-$arch/Packages"
  grep -q " $(sha256sum < "$packages" | cut -d ' ' -f 1) .* main/binary-$arch/Packages$" check/apt/dists/stable/Release
  [ "$(grep -c '^Package: ' "$packages")" = 1 ]
  grep -qx "Filename: pool/tool_1.0.1_$arch.deb" "$packages"
done

# Publishing a version again keeps the published files, and hands them back.
kept=("fedora/45/x86_64/$rpm" "rpm/x86_64/$tool_rpm" "arch/x86_64/$pkg" "arch/x86_64/$pkg.sig" apt/pool/tool_1.0.1_amd64.deb)
mkdir kept
for file in "${kept[@]}"; do cp "check/$file" kept/; done
sleep 1
publish 1.0.1
for file in "${kept[@]}"; do
  cmp "kept/${file##*/}" "check/$file"
  cmp "kept/${file##*/}" "out/${file##*/}"
done
"${pacman[@]}" -Sy

# With FEDORA_RELEASES, an RPM for any distribution goes to those Fedora releases, signed once.
rm -rf out
mkdir out
make_rpm anyfedora 1.0.0 1
FEDORA_RELEASES='44 45' PACKAGES='out/*.rpm' /publish.sh
for fedora in 44 45; do
  cmp out/anyfedora-1.0.0-1.x86_64.rpm "check/fedora/$fedora/x86_64/anyfedora-1.0.0-1.x86_64.rpm"
done
[ ! -e check/rpm/x86_64/anyfedora-1.0.0-1.x86_64.rpm ]
[ -e "check/fedora/45/x86_64/$rpm" ]

# The server does not notice files put into its directory, so the lock goes through it.
s3() {
  RCLONE_CONFIG=/notfound rclone --s3-provider Rclone --s3-endpoint "$ENDPOINT" --s3-access-key-id "$ACCESS_KEY_ID" \
    --s3-secret-access-key "$SECRET_ACCESS_KEY" "$@"
}

# A run waits while another holds the lock, and removes its own.
[ ! -e check/lock ]
echo 'another run' | s3 rcat :s3:pkgs/lock
publish 1.0.2 &
sleep 4
[ ! -e check/arch/x86_64/demo-1.0.2-1-x86_64.pkg.tar.zst ]
s3 deletefile :s3:pkgs/lock
wait $!
[ -e check/arch/x86_64/demo-1.0.2-1-x86_64.pkg.tar.zst ]
[ ! -e check/lock ]

# It takes over a lock that a run left behind.
echo 'a run that failed' > stale
touch -d '1 hour ago' stale
s3 copyto stale :s3:pkgs/lock
publish 1.0.3
[ -e check/arch/x86_64/demo-1.0.3-1-x86_64.pkg.tar.zst ]
[ ! -e check/lock ]

# The indexes of the previous Release stay for the clients that read it; older ones go.
[ "$(find check/apt/dists/stable/main/binary-amd64/by-hash -type f | wc -l)" = 4 ]

if [ $# -gt 0 ]; then
  cp -r s3/pkgs/. "$1/"
  chmod -R a+rX "$1"
fi

echo "All checks passed"
