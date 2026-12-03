#!/usr/bin/env bash
# Adds the packages in $PACKAGES to the repositories in the bucket:
#   arch/<arch>/                 pacman repository named $REPO_NAME
#   fedora/<release>/<arch>/     dnf repository for the RPMs with that Fedora release in their dist tag
#   rpm/<arch>/                  dnf repository for the other RPMs, which run on any distribution;
#                                with $FEDORA_RELEASES they go to each of those Fedora releases instead
#   apt/                         apt repository, suite stable, component main
# Each repository keeps one version of a package: the one published last.
#
# With $GPG_PRIVATE_KEY, the packages are signed where they are, the indexes are signed, and the
# public key goes to key.asc at the top of the bucket.
set -euo pipefail
shopt -s nullglob

die() {
  echo "::error::$*" >&2
  exit 1
}

# The remote is configured here, not in a file.
export RCLONE_CONFIG=/notfound
export RCLONE_CONFIG_REPO_TYPE=s3
export RCLONE_CONFIG_REPO_PROVIDER="$PROVIDER"
export RCLONE_CONFIG_REPO_ENDPOINT="$ENDPOINT"
export RCLONE_CONFIG_REPO_REGION="$REGION"
export RCLONE_CONFIG_REPO_ACCESS_KEY_ID="$ACCESS_KEY_ID"
export RCLONE_CONFIG_REPO_SECRET_ACCESS_KEY="$SECRET_ACCESS_KEY"
# A key scoped to one bucket may not look up or create buckets.
export RCLONE_CONFIG_REPO_NO_CHECK_BUCKET=true

# Unquoted on purpose: splits the input on whitespace and expands its globs.
# shellcheck disable=SC2206
files=($PACKAGES)
[ "${#files[@]}" -gt 0 ] || die "No file matches: $PACKAGES"

# Repository directory -> the files that go into it, and file -> its directories; one per line.
declare -A incoming directories
route() {
  incoming[$1]+="$2"$'\n'
  directories[$2]+="$1"$'\n'
}

# Unquoted on purpose: splits the input on whitespace.
# shellcheck disable=SC2206
fedora_releases=(${FEDORA_RELEASES:-})

for file in "${files[@]}"; do
  case "$file" in
    *.pkg.tar.zst | *.pkg.tar.xz)
      arch="$(bsdtar -xOf "$file" .PKGINFO | sed -n 's/^arch = //p')"
      [ "$arch" != any ] || die "$file: architecture-independent packages are not supported"
      route "arch/$arch" "$file"
      ;;
    *.rpm)
      read -r arch release < <(rpm -qp --queryformat '%{ARCH} %{RELEASE}\n' "$file")
      [ "$arch" != noarch ] || die "$file: architecture-independent packages are not supported"
      # A package built on Fedora 45 has a release like 1.fc45.
      if [[ "$release" =~ \.fc([0-9]+)$ ]]; then
        route "fedora/${BASH_REMATCH[1]}/$arch" "$file"
      elif [ "${#fedora_releases[@]}" -gt 0 ]; then
        for fedora in "${fedora_releases[@]}"; do
          route "fedora/$fedora/$arch" "$file"
        done
      else
        route "rpm/$arch" "$file"
      fi
      ;;
    *.deb)
      [ "$(dpkg-deb --field "$file" Architecture)" != all ] ||
        die "$file: architecture-independent packages are not supported"
      route apt "$file"
      ;;
    *)
      die "$file: not a pacman, RPM or Debian package"
      ;;
  esac
done

no_cache=(--header-upload "Cache-Control: no-cache")

key=""
repo_add_sign=()
if [ -n "${GPG_PRIVATE_KEY:-}" ]; then
  GNUPGHOME="$(mktemp -d)"
  export GNUPGHOME
  gpg --batch --quiet --import <<< "$GPG_PRIVATE_KEY"
  key="$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }')"
  [ -n "$key" ] || die "gpg-private-key holds no secret key"
  repo_add_sign=(--sign --key "$key")
  gpg --batch --armor --export "$key" | rclone rcat "repo:$BUCKET/key.asc" "${no_cache[@]}"
fi

sign() {
  gpg --batch --yes --local-user "$key" "$@"
}

# Runs in other repositories publish to the same bucket, and two rebuilding an index at once would
# lose a package from it. So a run holds the lock object while it publishes. Both writes below are
# conditional on what the object was when it was looked at: of two runs, one succeeds.
lock="repo:$BUCKET/lock"
lock_id="${GITHUB_REPOSITORY:-local} run ${GITHUB_RUN_ID:-0}, $(date -u '+%F %T') UTC, $RANDOM$RANDOM"

write_lock() {
  rclone rcat "$lock" --retries 1 --low-level-retries 1 --header-upload "$1" <<< "$lock_id" 2> /dev/null
}

acquire_lock() {
  local deadline=$((SECONDS + 900)) day time md5
  while :; do
    day=""
    read -r _ day time _ < <(rclone lsl --use-server-modtime "$lock" 2> /dev/null) || true
    if [ -z "$day" ]; then
      ! write_lock "If-None-Match: *" || return 0
    elif [ $(($(date +%s) - $(date -d "$day $time" +%s))) -gt 600 ]; then
      # Far longer than a publish takes: the run that made it failed before it could remove it.
      md5="$(rclone md5sum "$lock" | cut -d ' ' -f 1)"
      echo "::warning::Taking over the lock left behind by $(rclone cat "$lock")"
      ! write_lock "If-Match: \"$md5\"" || return 0
    else
      echo "Waiting for $(rclone cat "$lock")"
    fi
    [ "$SECONDS" -lt "$deadline" ] || die "Another run still holds $lock"
    sleep 5
  done
}

release_lock() {
  # Not when another run took the lock over.
  [ "$(rclone cat "$lock" 2> /dev/null)" != "$lock_id" ] || rclone deletefile "$lock"
}

acquire_lock
trap release_lock EXIT

work="$(mktemp -d)"

# Where a repository keeps a package file.
stored() {
  if [ "$1" = apt ]; then
    echo "$work/apt/pool/${2##*/}"
  else
    echo "$work/$1/${2##*/}"
  fi
}

for dir in "${!incoming[@]}"; do
  mkdir -p "$work/$dir"
  # Exit code 3: the directory does not exist yet, on the first publish.
  rclone sync "repo:$BUCKET/$dir" "$work/$dir" || [ $? -eq 3 ]
done

for file in "${files[@]}"; do
  published=""
  while read -r dir; do
    [ ! -e "$(stored "$dir" "$file")" ] || published="$(stored "$dir" "$file")"
  done < <(printf '%s' "${directories[$file]}")

  if [ -n "$published" ]; then
    # A rerun: clients and caches may hold the published file, so its bytes must not change.
    echo "::notice::${file##*/} is already published; keeping the published file"
    cp -- "$published" "$file"
    [ ! -e "$published.sig" ] || cp -- "$published.sig" "$file.sig"
  elif [ -z "$key" ] || [[ "$file" == *.deb ]]; then
    # apt checks a package against the signed index, not a signature of its own.
    :
  elif [[ "$file" == *.rpm ]]; then
    rpmsign --addsign --define "_gpg_name $key" "$file" > /dev/null
  else
    sign --detach-sign --output "$file.sig" "$file"
  fi
done

for dir in "${!incoming[@]}"; do
  local_dir="$work/$dir"
  remote="repo:$BUCKET/$dir"
  mapfile -t new < <(printf '%s' "${incoming[$dir]}")
  echo "Publishing to $dir: ${new[*]}"

  if [[ "$dir" == arch/* ]]; then
    for file in "${new[@]}"; do
      cp -- "$file" "$local_dir/"
      [ ! -e "$file.sig" ] || cp -- "$file.sig" "$local_dir/"
    done
    # --remove deletes the package file an entry replaces.
    (cd "$local_dir" && repo-add --quiet --remove "${repo_add_sign[@]}" "$REPO_NAME.db.tar.gz" "${new[@]##*/}")
    rm -f "$local_dir"/*.old "$local_dir"/*.old.sig
    index=("/$REPO_NAME.db*" "/$REPO_NAME.files*")
    last="/$REPO_NAME.db*"
  elif [ "$dir" = apt ]; then
    suite="$local_dir/dists/stable"
    mkdir -p "$local_dir/pool" "$suite"
    for file in "${new[@]}"; do
      id="$(dpkg-deb --showformat '${Package} ${Architecture}' --show "$file")"
      for old in "$local_dir"/pool/*.deb; do
        if [ "$(dpkg-deb --showformat '${Package} ${Architecture}' --show "$old")" = "$id" ]; then
          rm -- "$old"
        fi
      done
      cp -- "$file" "$local_dir/pool/"
    done

    # A client that read the previous Release may still ask for the indexes it names.
    wanted="$(awk 'NF == 3 { print $1 }' "$suite/Release" 2> /dev/null || true)"
    rm -f "$suite"/Release* "$suite/InRelease" "$suite"/main/binary-*/Packages*
    mapfile -t debian_archs < <(
      for deb in "$local_dir"/pool/*.deb; do dpkg-deb --field "$deb" Architecture; done | sort -u
    )
    for arch in "${debian_archs[@]}"; do
      binary="$suite/main/binary-$arch"
      mkdir -p "$binary/by-hash/SHA256"
      (cd "$local_dir" && dpkg-scanpackages --arch "$arch" pool /dev/null 2> /dev/null) > "$binary/Packages"
      gzip --best --no-name --keep "$binary/Packages"
      for index_file in "$binary/Packages" "$binary/Packages.gz"; do
        cp "$index_file" "$binary/by-hash/SHA256/$(sha256sum < "$index_file" | cut -d ' ' -f 1)"
      done
    done
    {
      printf '%s\n' "Origin: $REPO_NAME" "Label: $REPO_NAME" 'Suite: stable' 'Codename: stable' \
        "Architectures: ${debian_archs[*]}" 'Components: main' \
        "Date: $(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S UTC')" 'Acquire-By-Hash: yes' 'SHA256:'
      (cd "$suite" && for index_file in main/binary-*/Packages*; do
        echo " $(sha256sum < "$index_file" | cut -d ' ' -f 1) $(stat --format %s "$index_file") $index_file"
      done)
    } > "$suite/Release"
    wanted+=$'\n'"$(awk 'NF == 3 { print $1 }' "$suite/Release")"
    for hashed in "$suite"/main/binary-*/by-hash/SHA256/*; do
      grep -qxF "${hashed##*/}" <<< "$wanted" || rm -- "$hashed"
    done
    if [ -n "$key" ]; then
      sign --clearsign --output "$suite/InRelease" "$suite/Release"
      sign --detach-sign --armor --output "$suite/Release.gpg" "$suite/Release"
    fi
    index=("/dists/stable/Release*" "/dists/stable/InRelease" "/dists/stable/main/binary-*/Packages*")
    last="/dists/stable/${key:+In}Release"
  else
    for file in "${new[@]}"; do
      name="$(rpm -qp --queryformat '%{NAME}' "$file")"
      for old in "$local_dir"/*.rpm; do
        if [ "$(rpm -qp --queryformat '%{NAME}' "$old")" = "$name" ]; then
          rm -- "$old"
        fi
      done
      cp -- "$file" "$local_dir/"
    done
    createrepo_c --quiet "$local_dir"
    [ -z "$key" ] || sign --detach-sign --armor --output "$local_dir/repodata/repomd.xml.asc" "$local_dir/repodata/repomd.xml"
    index=("/repodata/**")
    last="/repodata/repomd.xml"
  fi

  # Packages first, then the index, and the file clients read first goes last: at no point does the
  # repository refer to a file that is not there. The sync then deletes what was replaced.
  # --copy-links uploads the files behind the index symlinks repo-add makes.
  rclone copy --copy-links "$local_dir" "$remote" "${index[@]/#/--exclude=}"
  rclone copy --copy-links "$local_dir" "$remote" --exclude="$last" "${no_cache[@]}"
  rclone sync --copy-links "$local_dir" "$remote" "${no_cache[@]}"
done
