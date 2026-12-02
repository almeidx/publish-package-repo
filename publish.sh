#!/usr/bin/env bash
# Adds the packages in $PACKAGES to the repositories in the bucket:
#   arch/<arch>/                 pacman repository named $REPO_NAME
#   fedora/<release>/<arch>/     dnf repository
# Each repository keeps one version of a package: the one published last.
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

# Repository directory -> the files that go into it, one per line.
declare -A incoming
for file in "${files[@]}"; do
  case "$file" in
    *.pkg.tar.zst | *.pkg.tar.xz)
      arch="$(bsdtar -xOf "$file" .PKGINFO | sed -n 's/^arch = //p')"
      [ "$arch" != any ] || die "$file: architecture-independent packages are not supported"
      dir="arch/$arch"
      ;;
    *.rpm)
      read -r arch release < <(rpm -qp --queryformat '%{ARCH} %{RELEASE}\n' "$file")
      [ "$arch" != noarch ] || die "$file: architecture-independent packages are not supported"
      # A package built on Fedora 45 has a release like 1.fc45.
      [[ "$release" =~ \.fc([0-9]+)$ ]] || die "$file: no Fedora release in '$release'"
      dir="fedora/${BASH_REMATCH[1]}/$arch"
      ;;
    *)
      die "$file: not a pacman or RPM package"
      ;;
  esac
  incoming[$dir]+="$file"$'\n'
done

work="$(mktemp -d)"
no_cache=(--header-upload "Cache-Control: no-cache")

for dir in "${!incoming[@]}"; do
  local_dir="$work/$dir"
  remote="repo:$BUCKET/$dir"
  mapfile -t new < <(printf '%s' "${incoming[$dir]}")
  echo "Publishing to $dir: ${new[*]}"

  mkdir -p "$local_dir"
  # Exit code 3: the directory does not exist yet, on the first publish.
  rclone sync "$remote" "$local_dir" || [ $? -eq 3 ]

  if [[ "$dir" == arch/* ]]; then
    cp -- "${new[@]}" "$local_dir/"
    # --remove deletes the package file an entry replaces.
    (cd "$local_dir" && repo-add --quiet --remove "$REPO_NAME.db.tar.gz" "${new[@]##*/}")
    rm -f "$local_dir"/*.old
    index=("/$REPO_NAME.db*" "/$REPO_NAME.files*")
    last="/$REPO_NAME.db*"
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
