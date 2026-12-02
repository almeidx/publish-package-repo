# publish-package-repo

GitHub Action that adds pacman and RPM packages to a pacman and dnf repository in an S3-compatible bucket, such as
Cloudflare R2.

## Usage

```yaml
- uses: almeidx/publish-package-repo@v1
  with:
    repo-name: almeidx
    packages: |
      dist/*.pkg.tar.zst
      dist/*.rpm
    bucket: pkgs
    endpoint: ${{ secrets.R2_ENDPOINT }}
    access-key-id: ${{ secrets.R2_ACCESS_KEY_ID }}
    secret-access-key: ${{ secrets.R2_SECRET_ACCESS_KEY }}
```

Needs a Linux runner.

| Input               | Description                                                                             |
| ------------------- | --------------------------------------------------------------------------------------- |
| `repo-name`         | Name of the repository, as users write it in `pacman.conf`.                             |
| `packages`          | Package files (`.pkg.tar.zst`, `.pkg.tar.xz`, `.rpm`), as globs separated by whitespace. |
| `bucket`            | Bucket the repository lives in.                                                         |
| `endpoint`          | URL of the S3 API. For R2, `https://<account id>.r2.cloudflarestorage.com`.             |
| `access-key-id`     | Access key that can read, write and delete objects in the bucket.                       |
| `secret-access-key` | Secret of the access key.                                                               |
| `region`            | Region of the bucket. Default `auto`.                                                   |
| `provider`          | The [rclone S3 provider](https://rclone.org/s3/) of the storage. Default `Cloudflare`.  |

## Layout

Each package goes to the directory for its architecture and, for an RPM, the Fedora release in its dist tag (`1.fc45`):

```
arch/x86_64/        almeidx.db, almeidx.files, *.pkg.tar.zst
fedora/45/x86_64/   repodata/, *.rpm
```

A repository keeps one version of each package: publishing a new one removes the previous. Packages are uploaded
before the index that lists them, so a client never sees an index entry without its file.

## Using the repository

With the bucket served at `https://pkgs.example.com`:

```ini
# /etc/pacman.conf
[almeidx]
SigLevel = Optional TrustAll
Server = https://pkgs.example.com/arch/$arch
```

```ini
# /etc/yum.repos.d/almeidx.repo
[almeidx]
name=almeidx
baseurl=https://pkgs.example.com/fedora/$releasever/$basearch
gpgcheck=0
```

## Limits

- Packages and indexes are not signed.
- Architecture-independent packages (`any`, `noarch`) are not supported.
- Two runs publishing to the same directory at once can lose one of the packages from the index. Give the publishing
  job a `concurrency` group; runs in different repositories are not serialized by it.
- Every run downloads the directories it publishes to, so it suits repositories of a few packages.

## Development

```sh
docker build -t publish-package-repo .
docker run --rm -v "$PWD/test.sh:/test.sh:ro" --entrypoint /test.sh publish-package-repo
```

The test publishes two versions of a package to a local S3 server and checks the result with pacman.

## License

[Apache License 2.0](LICENSE)
