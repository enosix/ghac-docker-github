# Docker Push GitHub Action

This GitHub Action, named `Docker Push`, builds a Docker image once, adds licenses to its SBOM, scans it with Docker Scout, and pushes the exact image that was scanned. The pushed image carries SBOM and SLSA provenance attestations.

## Inputs

- `github_token`: GitHub Token. Not required, defaults to the job's `github.token`. Used to log in to `ghcr.io` and by Docker Scout to comment on pull requests.
- `dockerhub_username`: DockerHub Username. Not required. Used to log in to Docker Hub and enables the Docker Scout CVE scan. Without it the scan is skipped with a warning.
- `dockerhub_password`: DockerHub Password or access token. Not required. Needs write access if `image` is on Docker Hub; read-only is enough otherwise.
- `image`: Image Name. Required.
- `context`: Build context directory. Not required.
- `build_args`: Build Args. Not required.
- `secrets`: Secrets passed to the build (format: `MY_SECRET=MY_ENV_VAR`). Not required.
- `dockerfile`: Dockerfile path. Not required, defaults to `Dockerfile`.
- `tag_latest`: Tag as latest. Not required, defaults to `auto`.
- `tag_sha`: Tag with the commit SHA. Not required.
- `version`: Version to tag the image with. Not required, defaults to `edge` tag.
- `allow_vulnerabilities`: Push the image even if vulnerabilities are found. Not required, defaults to `false`.
- `sbom_licenses`: Path to a JSON file of SBOM license overrides. Not required. See [SBOM licenses](#sbom-licenses).
- `sbom_nuget_licenses`: Look up licenses on nuget.org for NuGet packages the SBOM scanner left without one. Not required, defaults to `true`.
- `slack_webhook_url`: Slack Webhook URL to send notifications on failure. Not required.
- `prune_build_cache`: Deprecated and ignored.

## Outputs

- `version`: The version of the image that was built.
- `digest`: The digest of the pushed image index.
- `sbom_dir`: A directory holding the pushed SPDX SBOM documents, one per platform. Upload it as an artifact if you need a copy.

## Steps

1. Set up Docker Buildx.
2. Generate Docker tags from the inputs.
3. Determine the target registry, version, and build cache scope.
4. Log in to registries (see [Registry login](#registry-login)).
5. Build the image once to a local OCI layout, with SBOM and `mode=max` provenance attestations. The build reads and writes a scoped `mode=max` GitHub Actions cache.
6. Add licenses to the SBOM attestations in the layout (see below). This happens before the push, so the pushed digest is final.
7. Scan the layout with Docker Scout for fixable critical and high vulnerabilities. Scout reads the SBOM and provenance attestations, so it does not index the image again.
8. Push the scanned layout to every tag with `skopeo`, keeping its digest and attestations.
9. Send a Slack notification if a step fails and `slack_webhook_url` is set.

## Registry login

The action picks the login from the registry in `image`:

- `ghcr.io`: logs in as `github.actor` with `github_token`. The job needs `packages: write`.
- `*.azurecr.io`: runs `az acr login`. Log in to Azure first, for example with `azure/login` and OIDC.
- Docker Hub: logs in with `dockerhub_username` and `dockerhub_password`. The action also logs in to Docker Hub when pushing elsewhere, which raises base image pull limits.

For any other registry, or to pull base images from a private registry, log in with `docker/login-action` before calling this action.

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

The action runs on Linux runners and needs `jq`, `curl`, and `skopeo`. GitHub-hosted Ubuntu runners include all three.

## Usage

To use this action, include it in your workflow file with the necessary inputs. Here's an example:

```yaml
- name: Docker Push
  uses: enosix/ghac-docker-github@<commit-sha> # v3.x
  with:
    dockerhub_username: ${{ secrets.DOCKERHUB_USER }}
    dockerhub_password: ${{ secrets.DOCKERHUB_PASSWORD }}
    image: 'your-image-name'
    context: '.'
    build_args: 'ARG1=value1,ARG2=value2'
    secrets: 'MY_SECRET=MY_ENV_VAR'
    dockerfile: 'Dockerfile'
    tag_latest: 'auto'
    tag_sha: 'true'
    version: '1.0.0'
    allow_vulnerabilities: 'false'
    sbom_licenses: './sbom-license-overrides.json'
    slack_webhook_url: ${{ secrets.SLACK_WEBHOOK_URL }}
```

Replace `your-image-name`, `ARG1=value1`, `ARG2=value2`, and `1.0.0` with your own values. Make sure to set appropriate secrets in your repository settings.
