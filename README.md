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
    gpg-private-key: ${{ secrets.REPO_GPG_KEY }}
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
| `gpg-private-key`   | ASCII-armoured private key, without a passphrase, to sign with. Unsigned when empty.    |
| `fedora-releases`   | Fedora releases (`44 45`) for an RPM with none in its dist tag. See below.              |
| `region`            | Region of the bucket. Default `auto`.                                                   |
| `provider`          | The [rclone S3 provider](https://rclone.org/s3/) of the storage. Default `Cloudflare`.  |

## Layout

Each package goes to the directory for its architecture and, for an RPM, the Fedora release in its dist tag (`1.fc45`):

```
key.asc
lock                while a run publishes
arch/x86_64/        almeidx.db, almeidx.files, *.pkg.tar.zst
fedora/45/x86_64/   repodata/, *.rpm
```

An RPM built outside Fedora, with a release like `1`, has no Fedora release to go by. It is published to each release
named in `fedora-releases`, and the action fails when that is empty.

Runs take turns, including runs in different GitHub repositories that publish to one bucket: a run holds the `lock`
object in the bucket while it publishes, and the others wait for it. A lock that a failed run left behind is taken
over after ten minutes. This needs storage that supports conditional writes (`If-None-Match`, `If-Match`), as R2 and
S3 do.

A repository keeps one version of each package: publishing a new one removes the previous. Packages are uploaded
before the index that lists them, so a client never sees an index entry without its file.

## Signing

With `gpg-private-key`, the action signs the package files where they are, before it publishes them: each pacman
package gets a `.sig` file next to it, and each RPM has the signature written into it. Steps after the action, such as
one that creates a GitHub release, see the signed files. The indexes are signed too, and the public key is published as
`key.asc`.

A file that is already in the repository is never replaced. Publishing it again, as a rerun of a failed job does,
overwrites the local file with the published one instead.

Without a key, use `SigLevel = Optional TrustAll` and `gpgcheck=0` below, and leave out `repo_gpgcheck` and `gpgkey`.

## Using the repository

With the bucket served at `https://pkgs.example.com`:

```sh
# Arch, once, with the fingerprint of the key
curl -fsSL https://pkgs.example.com/key.asc | sudo pacman-key --add -
sudo pacman-key --lsign-key <fingerprint>
```

```ini
# /etc/pacman.conf
[almeidx]
SigLevel = Required
Server = https://pkgs.example.com/arch/$arch
```

```ini
# /etc/yum.repos.d/almeidx.repo
[almeidx]
name=almeidx
baseurl=https://pkgs.example.com/fedora/$releasever/$basearch
gpgcheck=1
repo_gpgcheck=1
gpgkey=https://pkgs.example.com/key.asc
```

## Limits

- Architecture-independent packages (`any`, `noarch`) are not supported.
- Every run downloads the directories it publishes to, so it suits repositories of a few packages.

## Development

```sh
docker build -t publish-package-repo .
docker run --rm -v "$PWD/test.sh:/test.sh:ro" --entrypoint /test.sh publish-package-repo
```

The test publishes two versions of a package to a local S3 server, signed with a throwaway key, and checks that
pacman, rpm and gpg accept the result.

## License

[Apache License 2.0](LICENSE)
