#!/usr/bin/env bash
# Adds licenses to the SPDX SBOM attestations in an OCI layout, rewriting the
# attestation manifests and image index in place so the push carries them.
#
# Env:
#   LAYOUT          OCI layout directory (required)
#   SBOM_DIR        Directory that receives the final SPDX documents (required)
#   LICENSES_FILE   JSON array of {name, version?, license, license_text?} (optional)
#   NUGET_LICENSES  "true" to look up missing NuGet licenses on nuget.org
#   NUGET_URL       NuGet flat container base URL
#   GITHUB_OUTPUT   Receives digest, ref_name, and sbom_dir
set -euo pipefail

: "${LAYOUT:?}" "${SBOM_DIR:?}"
NUGET_LICENSES="${NUGET_LICENSES:-false}"
NUGET_URL="${NUGET_URL:-https://api.nuget.org/v3-flatcontainer}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/null}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sha256() {
  if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

blob_path() { echo "$LAYOUT/blobs/${1/://}"; }

# Writes stdin as a blob and prints "<digest> <size>".
put_blob() {
  local tmp="$work/blob"
  cat > "$tmp"
  local hex size
  hex=$(sha256 "$tmp")
  size=$(wc -c < "$tmp" | tr -d ' ')
  mv "$tmp" "$LAYOUT/blobs/sha256/$hex"
  echo "sha256:$hex $size"
}

# Glob overrides, first match wins; only fills licenses the scanner left empty.
apply_overrides() {
  jq --slurpfile overrides "$1" '
    def unset: (. // "") as $l | ($l == "" or ($l | ascii_upcase) == "NOASSERTION");
    def glob_re: "^" + (gsub("(?<c>[.+?^${}()|\\[\\]\\\\])"; "\\\(.c)") | gsub("\\*"; ".*")) + "$";
    ($overrides[0] | map(. + {re: (.name | glob_re)})) as $rules
    | .packages |= map(
        . as $pkg
        | if ($pkg.licenseDeclared | unset) then
            (first($rules[] as $r
                   | select(($pkg.name // "") | test($r.re; "i"))
                   | select($r.version == null or $r.version == $pkg.versionInfo)
                   | $r) // null) as $rule
            | if $rule then .licenseDeclared = $rule.license else . end
          else . end)'
}

nuget_refs() {
  jq -r '
    def unset: (. // "") as $l | ($l == "" or ($l | ascii_upcase) == "NOASSERTION");
    .packages[]
    | select(.licenseDeclared | unset)
    | (.externalRefs // [])[]
    | select(.referenceType == "purl")
    | .referenceLocator
    | capture("^pkg:nuget/(?<id>[^@/]+)@(?<version>[^/?#]+)"; "i")
    | "\(.id)\t\(.version)"'
}

# Prints "id<TAB>version<TAB>license" when the nuspec declares an SPDX expression.
nuget_license() {
  local id="$1" version="$2" lid lver nuspec license
  lid=$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]')
  lver=$(printf '%s' "$version" | tr '[:upper:]' '[:lower:]')
  nuspec=$(curl -fsSL --retry 2 --max-time 20 "$NUGET_URL/$lid/$lver/$lid.nuspec" 2> /dev/null) || return 0
  license=$(printf '%s' "$nuspec" | tr '\n' ' ' \
    | sed -n -E 's#.*<license[^>]*type="expression"[^>]*>[[:space:]]*([^<]+[^<[:space:]])[[:space:]]*</license>.*#\1#p')
  if [[ -z "$license" ]]; then
    license=$(printf '%s' "$nuspec" | tr '\n' ' ' \
      | sed -n -E 's#.*<licenseUrl>[[:space:]]*https?://licenses\.nuget\.org/([^<[:space:]]+)[[:space:]]*</licenseUrl>.*#\1#p')
  fi
  if [[ -n "$license" ]]; then
    printf '%s\t%s\t%s\n' "$id" "$version" "$license"
  fi
}
export -f nuget_license
export NUGET_URL

apply_nuget() {
  jq --slurpfile found "$1" '
    def unset: (. // "") as $l | ($l == "" or ($l | ascii_upcase) == "NOASSERTION");
    ($found[0] | map({key: (.id + "@" + .version | ascii_downcase), value: .license}) | from_entries) as $map
    | .packages |= map(
        . as $pkg
        | if ($pkg.licenseDeclared | unset) then
            ([($pkg.externalRefs // [])[]
              | select(.referenceType == "purl")
              | .referenceLocator
              | capture("^pkg:nuget/(?<id>[^@/]+)@(?<version>[^/?#]+)"; "i")
              | $map[(.id + "@" + .version | ascii_downcase)] // empty] | first) as $license
            | if $license then .licenseDeclared = $license else . end
          else . end)'
}

# SPDX requires every LicenseRef used to be defined in the document.
define_license_refs() {
  jq --slurpfile overrides "$1" '
    ($overrides[0] | map(select(.license_text) | {key: .license, value: .license_text}) | from_entries) as $texts
    | ([.packages[].licenseDeclared // "" | scan("LicenseRef-[A-Za-z0-9.-]+")] | unique) as $used
    | ([.hasExtractedLicensingInfos // [] | .[].licenseId]) as $defined
    | .hasExtractedLicensingInfos = ((.hasExtractedLicensingInfos // []) + [
        $used[] | select(. as $id | $defined | index($id) | not)
        | {licenseId: ., name: (sub("^LicenseRef-"; "")), extractedText: ($texts[.] // "See the applicable license agreement.")}
      ])
    | if .hasExtractedLicensingInfos == [] then del(.hasExtractedLicensingInfos) else . end'
}

licenses_file="$work/licenses.json"
if [[ -n "${LICENSES_FILE:-}" ]]; then
  if ! jq -e 'type == "array" and all(.[]; (.name | type) == "string" and (.license | type) == "string" and .name != "" and .license != "")' \
    "$LICENSES_FILE" > /dev/null; then
    echo "::error::$LICENSES_FILE must be a JSON array of objects with non-empty string name and license values"
    exit 1
  fi
  cp "$LICENSES_FILE" "$licenses_file"
else
  echo '[]' > "$licenses_file"
fi

index_digest=$(jq -r '.manifests[0].digest' "$LAYOUT/index.json")
ref_name=$(jq -r '.manifests[0].annotations["org.opencontainers.image.ref.name"] // empty' "$LAYOUT/index.json")
if [[ -z "$ref_name" ]]; then
  echo "::error::OCI layout has no image reference name"
  exit 1
fi

mkdir -p "$SBOM_DIR"
image_index=$(cat "$(blob_path "$index_digest")")
attestations=$(jq -r '.manifests[] | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest") | .digest' <<< "$image_index")
sbom_count=0

for attestation in $attestations; do
  manifest=$(cat "$(blob_path "$attestation")")
  platform=$(jq -r --arg att "$attestation" '
    (.manifests[] | select(.digest == $att) | .annotations["vnd.docker.reference.digest"]) as $image
    | first(.manifests[] | select(.digest == $image) | .platform
            | [.os, .architecture, .variant] | map(select(. != null and . != "")) | join("-")) // "unknown"' <<< "$image_index")
  layers=$(jq -r '.layers[] | select(.annotations["in-toto.io/predicate-type"] // "" | startswith("https://spdx.dev/Document")) | .digest' <<< "$manifest")

  for layer in $layers; do
    sbom_count=$((sbom_count + 1))
    jq '.predicate' "$(blob_path "$layer")" > "$work/before.json"
    apply_overrides "$licenses_file" < "$work/before.json" > "$work/spdx.json"

    if [[ "$NUGET_LICENSES" == "true" ]]; then
      nuget_refs < "$work/spdx.json" | sort -u > "$work/nuget-refs.tsv"
      if [[ -s "$work/nuget-refs.tsv" ]]; then
        echo "Looking up $(wc -l < "$work/nuget-refs.tsv" | tr -d ' ') NuGet licenses"
        # shellcheck disable=SC2016
        tr '\t' '\n' < "$work/nuget-refs.tsv" \
          | xargs -n 2 -P 16 bash -c 'nuget_license "$1" "$2"' _ > "$work/nuget-found.tsv"
        jq -R -s 'split("\n") | map(select(. != "") | split("\t") | {id: .[0], version: .[1], license: .[2]})' \
          "$work/nuget-found.tsv" > "$work/nuget-found.json"
        apply_nuget "$work/nuget-found.json" < "$work/spdx.json" > "$work/spdx-nuget.json"
        mv "$work/spdx-nuget.json" "$work/spdx.json"
      fi
    fi

    define_license_refs "$licenses_file" < "$work/spdx.json" > "$work/spdx-final.json"
    mv "$work/spdx-final.json" "$work/spdx.json"
    # Extra stage scans (BUILDKIT_SBOM_SCAN_STAGE) add more SBOMs per platform.
    sbom_file="$SBOM_DIR/sbom-$platform.spdx.json"
    suffix=2
    while [[ -e "$sbom_file" ]]; do
      sbom_file="$SBOM_DIR/sbom-$platform-$suffix.spdx.json"
      suffix=$((suffix + 1))
    done
    cp "$work/spdx.json" "$sbom_file"

    jq '[.packages[] | select(.SPDXID // "" | startswith("SPDXRef-DocumentRoot") | not)]' "$work/spdx.json" > "$work/packages.json"
    jq -r '"SBOM: \(length) packages, \([.[] | select((.licenseDeclared // "NOASSERTION") | ascii_upcase == "NOASSERTION")] | length) without a declared license"' \
      "$work/packages.json"
    unassigned=$(jq -r '[.[] | select((.licenseDeclared // "NOASSERTION") | ascii_upcase == "NOASSERTION") | .name] | unique | join(", ")' "$work/packages.json")
    if [[ -n "$unassigned" ]]; then
      echo "Packages without a declared license: $unassigned"
    fi

    if jq -e --slurpfile before "$work/before.json" '. == $before[0]' "$work/spdx.json" > /dev/null; then
      continue
    fi

    read -r new_layer new_size < <(jq -c --slurpfile p "$work/spdx.json" '.predicate = $p[0]' "$(blob_path "$layer")" | put_blob)
    manifest=$(jq -c --arg old "$layer" --arg new "$new_layer" --argjson size "$new_size" \
      '.layers |= map(if .digest == $old then .digest = $new | .size = $size else . end)' <<< "$manifest")
  done

  if [[ "$manifest" != "$(cat "$(blob_path "$attestation")")" ]]; then
    read -r new_attestation new_size < <(printf '%s' "$manifest" | put_blob)
    image_index=$(jq -c --arg old "$attestation" --arg new "$new_attestation" --argjson size "$new_size" \
      '.manifests |= map(if .digest == $old then .digest = $new | .size = $size else . end)' <<< "$image_index")
  fi
done

if [[ "$sbom_count" -eq 0 ]]; then
  echo "::error::No SPDX SBOM attestation found in the built image"
  exit 1
fi

if [[ "$image_index" != "$(cat "$(blob_path "$index_digest")")" ]]; then
  read -r new_index new_size < <(printf '%s' "$image_index" | put_blob)
  jq --arg old "$index_digest" --arg new "$new_index" --argjson size "$new_size" \
    '.manifests |= map(if .digest == $old then .digest = $new | .size = $size else . end)' \
    "$LAYOUT/index.json" > "$work/index.json"
  mv "$work/index.json" "$LAYOUT/index.json"
  index_digest="$new_index"
fi

echo "digest: $index_digest"
{
  echo "digest=$index_digest"
  echo "ref_name=$ref_name"
  echo "sbom_dir=$SBOM_DIR"
} >> "$GITHUB_OUTPUT"
