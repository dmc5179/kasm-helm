#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || ${1:-} == --help || ${1:-} == -h ]]; then
  printf 'Usage: %s <values-file>\n' "$0"
  exit $(( $# == 1 ? 0 : 2 ))
fi

values_file=$1
chart_dir=${CHART_DIR:-charts/kasm-helm}
for command in helm yq skopeo; do
  command -v "$command" >/dev/null 2>&1 || {
    printf 'Required command not found: %s\n' "$command" >&2
    exit 2
  }
done

rendered=$(mktemp)
images=$(mktemp)
trap 'rm -f "$rendered" "$images"' EXIT
helm template image-check "$chart_dir" -n image-check -f "$values_file" >"$rendered"
yq eval-all -r '.. | select(tag == "!!map") | .image | select(. != null)' "$rendered" |
  sed '/^---$/d; /^null$/d; /^$/d' | sort -u >"$images"

printf 'IMAGE\tRESULT\tDIGEST OR ERROR\n'
missing=0
while IFS= read -r image; do
  [[ -n "$image" ]] || continue
  image=${image#docker.io/}
  image=${image#registry-1.docker.io/}
  if digest=$(skopeo inspect --no-tags --format '{{.Digest}}' "docker://docker.io/$image" 2>&1); then
    printf '%s\texists\t%s\n' "$image" "$digest"
  else
    printf '%s\tmissing\t%s\n' "$image" "$(printf '%s' "$digest" | tr '\n\t' '  ')"
    missing=$((missing + 1))
  fi
done <"$images"

(( missing == 0 )) || exit 1
