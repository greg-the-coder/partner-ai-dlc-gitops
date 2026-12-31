#!/bin/bash
# Copy the shared workspace module into every template directory. Coder
# uploads only a template's own directory, so each template refers to
# ./modules/aidlc-workspace. The copies are not committed (.gitignore).
# Run before `terraform validate` in a template or a GitOps apply.
set -euo pipefail
dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for template in "$dir"/*/main.tf; do
  template="$(dirname "$template")"
  [ "$template" = "$dir/modules" ] && continue
  rm -rf "$template/modules"
  mkdir -p "$template/modules"
  cp -R "$dir/modules/aidlc-workspace" "$template/modules/aidlc-workspace"
done
