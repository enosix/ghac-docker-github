# Docker Push GitHub Action

Builds a Docker image, scans it, and pushes it with a license-complete SBOM and SLSA provenance attached.

## What you get

- **One build, scanned before push.** The image is built once and scanned with Docker Scout. The pushed digest is the one that was scanned, and fixable critical or high vulnerabilities stop the push.
- **Attestations that travel with the image.** The SBOM and `mode=max` provenance are attached to the image index, so they follow the image when it is copied to another registry. Read them with `docker buildx imagetools inspect <image> --format '{{json .SBOM.SPDX}}'` (or `.Provenance.SLSA`).
- **SBOM licenses filled in before push.** Packages the SBOM scanner leaves without a license get one from your overrides file or from nuget.org. The digest does not change after push.
- **Automatic registry login** for GitHub Container Registry, Azure Container Registry, and Docker Hub.
- **Cached builds.** Final image layers are cached in your registry (`cache_ref`) or the GitHub Actions cache. `cache_mode: max` also caches intermediate stages.

## Inputs

| Name | Required | Default | Description |
| --- | --- | --- | --- |
| `image` | Yes | | Image name, including the registry, such as `ghcr.io/org/app` or `myacr.azurecr.io/app`. |
| `version` | No | | Version tag. Without it, the image is tagged `edge` on the default branch and `pr-<number>` on pull requests. |
| `context` | No | Git context | Build context directory. |
| `dockerfile` | No | `Dockerfile` | Dockerfile path. |
| `build_args` | No | | Build arguments, one `NAME=value` per line. |
| `secrets` | No | | Build secrets from environment variables, one `SECRET_ID=ENV_VAR` per line. |
| `tag_latest` | No | `auto` | Also tag `latest`: `true`, `false`, or `auto`. |
| `tag_sha` | No | | `true` to also tag the commit SHA. |
| `github_token` | No | `github.token` | Logs in to `ghcr.io`. Docker Scout also uses it to comment on pull requests. |
| `dockerhub_username` | No | | Logs in to Docker Hub and enables the Docker Scout scan. Without it, the scan is skipped with a warning. |
| `dockerhub_password` | No | | Docker Hub password or access token. Needs write access if `image` is on Docker Hub; read-only is enough otherwise. |
| `allow_vulnerabilities` | No | `false` | Push even if fixable critical or high vulnerabilities are found. |
| `sbom_licenses` | No | | Path to a JSON file of SBOM license overrides. See [SBOM licenses](#sbom-licenses). |
| `sbom_nuget_licenses` | No | `true` | Look up missing NuGet package licenses on nuget.org. |
| `cache_ref` | No | | Registry reference for the build cache, such as `myacr.azurecr.io/app-cache:buildcache`. Without it, the action uses the GitHub Actions cache. See [Build cache](#build-cache). |
| `cache_mode` | No | `min` | `min` caches final image layers. `max` also caches intermediate stages, such as dependency restores. |
| `sbom_referrer` | No | `false` | Also push the SBOM as an OCI referrer (`application/spdx+json`) of the image, for tools that find SBOMs with `oras discover` or the registry's referrers view. Registries without the referrers API get a `sha256-<digest>` tag instead. |
| `slack_webhook_url` | No | | Slack incoming webhook to notify when the action fails. |

## Outputs

| Name | Description |
| --- | --- |
| `version` | The version the image was tagged with. |
| `digest` | Digest of the pushed image index. |
| `sbom_dir` | Directory holding the pushed SPDX SBOM documents, one per platform, named `sbom-<os>-<arch>.spdx.json`. Upload it as an artifact to keep a copy. |
| `sbom_referrer_digest` | Digest of the SPDX referrer, when `sbom_referrer` is `true`. |

## Registry login

The action picks the login from the registry in `image`:

- `ghcr.io`: logs in as `github.actor` with `github_token`. The job needs `packages: write`.
- `*.azurecr.io`: runs `az acr login`. Log in to Azure first, for example with `azure/login` and OIDC.
- Docker Hub: logs in with `dockerhub_username` and `dockerhub_password`. The action also logs in to Docker Hub when pushing elsewhere, which raises base image pull limits.

For any other registry, or to pull base images from a private registry, log in with `docker/login-action` before calling this action.

## Build cache

Set `cache_ref` to keep the build cache in a registry, ideally the same registry as the image. It has no size limit and is shared by every branch. The GitHub Actions cache is limited to 10 GB per repository, and each pull request writes its own entries.

`cache_mode` picks what is cached:

- `min` (default) caches the final image layers. Exporting is nearly free, because the image build already compressed those layers.
- `max` also caches intermediate stages. It helps when a stage is slow to rebuild and rarely changes. A cached stage still has to be downloaded and unpacked before the next step can use it, and stages that change every commit are compressed and uploaded on every build. For a `dotnet restore` that takes under a minute, `min` is usually faster.

Layers that exist only in the cache are compressed with zstd. The image keeps gzip layers.

For a registry cache:

- Each build moves the tag and leaves the previous cache manifest untagged. Clean these up with a registry retention policy or a scheduled `az acr purge --untagged`.
- Use a separate repository for the cache, such as `app-cache`, to keep the cache tag out of the image's tag list.
- The action logs in only to the image's registry and Docker Hub. For a cache in another registry, log in before calling the action.

## SBOM licenses

BuildKit's SBOM scanner often leaves package licenses as `NOASSERTION`, mostly for NuGet packages. The action fills them in this order, and never replaces a license the scanner found:

1. The first matching entry in `sbom_licenses`.
2. The `<license type="expression">` in the package's nuspec on nuget.org, when `sbom_nuget_licenses` is `true`. Packages that nuget.org does not have, such as private packages and runtime packs, need an override.

The overrides file is a JSON array. `name` is matched against the SPDX package name, case-insensitively, and may use `*` as a wildcard. `version` is optional. Any `LicenseRef-` license is added to the SBOM's extracted licenses, with `license_text` as its text.

```json
[
  { "name": "enosix.*", "license": "LicenseRef-Proprietary", "license_text": "Proprietary software license. See the applicable commercial agreement." },
  { "name": "runtimepack.Microsoft.*", "license": "MIT" },
  { "name": "libcrypt1", "version": "1:4.4.36-5", "license": "LGPL-2.1-or-later" }
]
```

The step log lists the packages that still have no license.

## Runner requirements

The action runs on Linux x64 or ARM64 runners and needs `jq` and `curl`, which GitHub-hosted Ubuntu runners include. It downloads pinned, checksum-verified [ORAS](https://oras.land) to push the image.

## Usage

```yaml
permissions:
  contents: read
  packages: write       # push to ghcr.io
  pull-requests: write  # Docker Scout pull request comments

steps:
  - uses: actions/checkout@<commit-sha> # v7
    with:
      persist-credentials: false

  - name: Docker Push
    uses: enosix/ghac-docker-github@<commit-sha> # v3.x
    with:
      image: ghcr.io/your-org/your-image
      version: 1.2.3
      context: .
      dockerfile: Dockerfile
      build_args: |
        VERSION=1.2.3
        COMMIT_SHA=${{ github.sha }}
      dockerhub_username: ${{ vars.DOCKERHUB_USERNAME }}
      dockerhub_password: ${{ secrets.DOCKERHUB_TOKEN }}
      sbom_licenses: ./sbom-license-overrides.json
```
