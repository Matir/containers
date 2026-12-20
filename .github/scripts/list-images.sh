#!/bin/bash
# Works out which images to build and splits them into build stages.
#
# Inputs (environment): EVENT_NAME, BASE_REF, HEAD_REF, BEFORE_SHA, REPOSITORY.
# Outputs (GITHUB_OUTPUT): base-images, derived-images (JSON arrays of directories).
set -euo pipefail

GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/stdout}"

# All directories with a Dockerfile, excluding dotfiles.
all_images=$(find * -maxdepth 1 -name Dockerfile -print0 | xargs -0 -n1 dirname | grep -v '^\.' | jq -R . | jq -cs .)
echo "All images: ${all_images}"

# Prints the images whose directories contain changed files.
images_for_changes() {
  local changed_files="$1"
  echo "Changed files: ${changed_files}" >&2

  # If .github itself changed, the build config may have changed — rebuild everything
  if echo "${changed_files}" | grep -q '^\.github/'; then
    echo "Build configuration changed, rebuilding all images" >&2
    echo "${all_images}"
    return
  fi

  # Intersect with all_images to exclude dotfiles and directories without a Dockerfile
  local changed_dirs
  changed_dirs=$(echo "${changed_files}" | grep -o '^[^/]*' | sort -u | jq -R . | jq -cs .)
  jq -nc --argjson all "${all_images}" --argjson changed "${changed_dirs}" \
    '$changed | map(select(. as $x | $all | index($x)))'
}

if [[ "${EVENT_NAME}" == 'pull_request' ]]; then
  # For PRs, find images with changed files in their directories
  echo "Comparing ${HEAD_REF} against ${BASE_REF}"
  changed_files=$(git diff --name-only "origin/${BASE_REF}...HEAD" 2>/dev/null || git diff --name-only "${BASE_REF}...HEAD" 2>/dev/null || echo "")

  if [[ -z "${changed_files}" ]]; then
    echo "No changes detected, building all images"
    images="${all_images}"
  else
    images=$(images_for_changes "${changed_files}")
  fi
else
  # For push to main, diff against the previous HEAD to find what actually changed
  if [[ "${BEFORE_SHA}" =~ ^0+$ ]] || ! git rev-parse --verify --quiet "${BEFORE_SHA}^{commit}" >/dev/null; then
    echo "No previous commit reference, building all images"
    images="${all_images}"
  else
    echo "Comparing HEAD against ${BEFORE_SHA}"
    changed_files=$(git diff --name-only "${BEFORE_SHA}" HEAD 2>/dev/null || echo "")

    if [[ -z "${changed_files}" ]]; then
      echo "No changes detected, skipping all builds"
      images='[]'
    else
      images=$(images_for_changes "${changed_files}")
    fi
  fi
fi
echo "Changed images: ${images}"

# Map each image to the image in this repository it builds FROM, if any
# (e.g. devfull -> devbase for "FROM ghcr.io/matir/containers/devbase:latest").
registry_prefix="ghcr.io/${REPOSITORY,,}/"
parents='{}'
for image in $(echo "${all_images}" | jq -r '.[]'); do
  parent=$(awk 'toupper($1) == "FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; break } }' "${image}/Dockerfile" \
    | tr '[:upper:]' '[:lower:]' \
    | { grep -F "${registry_prefix}" || true; } \
    | sed -e "s|^${registry_prefix}||" -e 's|[:@].*||' \
    | head -n 1)
  if [[ -n "${parent}" ]]; then
    parents=$(jq -c --arg image "${image}" --arg parent "${parent}" '. + {($image): $parent}' <<<"${parents}")
  fi
done
echo "In-repo base images: ${parents}"

# Rebuild every image whose in-repo base image is being rebuilt, repeating until nothing is added.
while :; do
  expanded=$(jq -c --argjson parents "${parents}" \
    '. as $build | (. + [$parents | to_entries[] | select(.value as $p | $build | index($p)) | .key]) | unique' <<<"${images}")
  [[ "${expanded}" == "$(jq -c 'unique' <<<"${images}")" ]] && break
  images="${expanded}"
done
images=$(jq -c 'unique' <<<"${images}")
echo "Images to build: ${images}"

# Two stages: images with no in-repo base first, then images built on one.
# A third level of nesting (an image FROM a derived image) is not ordered.
base_images=$(jq -c --argjson parents "${parents}" 'map(select($parents[.] == null))' <<<"${images}")
derived_images=$(jq -c --argjson parents "${parents}" 'map(select($parents[.] != null))' <<<"${images}")
echo "Base stage: ${base_images}"
echo "Derived stage: ${derived_images}"

echo "base-images=${base_images}" >> "${GITHUB_OUTPUT}"
echo "derived-images=${derived_images}" >> "${GITHUB_OUTPUT}"
