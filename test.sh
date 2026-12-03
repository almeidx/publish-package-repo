#!/usr/bin/env bash
# Publishes versions of a package to a local S3 server, signed with a throwaway key, then checks
# that pacman, rpm and gpg accept the result, and that a run waits for the lock. Runs inside the action's image:
#   docker build -t publish-package-repo . &&
#     docker run --rm -v "$PWD/test.sh:/test.sh:ro" --entrypoint /test.sh publish-package-repo
set -euo pipefail

tmp="$(mktemp -d)"
cd "$tmp"

mkdir -p s3/pkgs
RCLONE_CONFIG=/notfound rclone serve s3 --auth-key test,test-secret --addr 127.0.0.1:9000 "$tmp/s3" &
server=$!
trap 'kill $server' EXIT
until (exec 3<> /dev/tcp/127.0.0.1/9000) 2> /dev/null; do sleep 0.2; done

export REPO_NAME=testrepo BUCKET=pkgs REGION=auto PROVIDER=Rclone
export ENDPOINT=http://127.0.0.1:9000 ACCESS_KEY_ID=test SECRET_ACCESS_KEY=test-secret FEDORA_RELEASES='44 45'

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

# make_rpm <name> <version> <release>
make_rpm() {
  printf '%s\n' "Name: $1" "Version: $2" "Release: $3" 'Summary: Demo' 'License: MIT' \
    '%description' 'Demo' '%files' > demo.spec
  rpmbuild --quiet -bb --define "_topdir $tmp/rpmbuild" --define "_rpmdir $tmp/out" \
    --define '_rpmfilename %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' demo.spec
}

publish() {
  rm -rf out
  mkdir out
  make_pkg "$1"
  make_rpm demo "$1" 1.fc45
  # Built for no Fedora release in particular: goes to each one in FEDORA_RELEASES.
  make_rpm anyfedora "$1" 1
  PACKAGES='out/*.pkg.tar.zst out/*.rpm' /publish.sh
}

publish 1.0.0
publish 1.0.1

# The server keeps the bucket in this directory.
ln -s s3/pkgs check
find check/ -type f | sort
pkg=demo-1.0.1-1-x86_64.pkg.tar.zst
rpm=demo-1.0.1-1.fc45.x86_64.rpm
any_rpm=anyfedora-1.0.1-1.x86_64.rpm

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
# package is gone.
"${gpg[@]}" --verify check/fedora/45/x86_64/repodata/repomd.xml.asc check/fedora/45/x86_64/repodata/repomd.xml
primary="$(bsdcat check/fedora/45/x86_64/repodata/*-primary.xml.*)"
grep -q 'ver="1.0.1"' <<< "$primary"
! grep -q 'ver="1.0.0"' <<< "$primary"
[ "$(echo check/fedora/45/x86_64/*.rpm)" = "check/fedora/45/x86_64/$any_rpm check/fedora/45/x86_64/$rpm" ]
[ "$(echo check/fedora/44/x86_64/*.rpm)" = "check/fedora/44/x86_64/$any_rpm" ]
rpmkeys --dbpath "$tmp/rpmdb" --import check/key.asc
rpmkeys --dbpath "$tmp/rpmdb" --checksig "check/fedora/45/x86_64/$rpm" | tee /dev/stderr | grep -q 'signatures OK'

# The files the caller goes on to release are the signed ones.
cmp "out/$rpm" "check/fedora/45/x86_64/$rpm"
cmp "out/$pkg.sig" "check/arch/x86_64/$pkg.sig"
# An RPM published to two Fedora releases is signed once.
cmp "out/$any_rpm" "check/fedora/44/x86_64/$any_rpm"
cmp "out/$any_rpm" "check/fedora/45/x86_64/$any_rpm"
rpmkeys --dbpath "$tmp/rpmdb" --checksig "check/fedora/44/x86_64/$any_rpm" | grep -q 'signatures OK'

# Publishing a version again keeps the published files, and hands them back.
cp "check/fedora/45/x86_64/$rpm" "check/fedora/44/x86_64/$any_rpm" "check/arch/x86_64/$pkg" "check/arch/x86_64/$pkg.sig" "$tmp/"
sleep 1
publish 1.0.1
for file in "fedora/45/x86_64/$rpm" "fedora/44/x86_64/$any_rpm" "fedora/45/x86_64/$any_rpm" \
  "arch/x86_64/$pkg" "arch/x86_64/$pkg.sig"; do
  cmp "$tmp/${file##*/}" "check/$file"
  cmp "$tmp/${file##*/}" "out/${file##*/}"
done
"${pacman[@]}" -Sy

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

echo "All checks passed"
