#!/bin/sh
set -eu

tag="$(git describe --tags --abbrev=0 --match '[0-9]*' --match 'v[0-9]*' 2>/dev/null || true)"
if [ -n "$tag" ]; then
    count="$(git rev-list --count "$tag"..HEAD)"
    printf '%s-%s\n' "${tag#v}" "$count"
else
    count="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
    printf '0.0-%s\n' "$count"
fi
