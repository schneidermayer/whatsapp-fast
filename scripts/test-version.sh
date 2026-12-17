#!/bin/sh
set -eu
script="$PWD/scripts/version.sh"
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
cd "$folder"
git init -q
git config user.name "Hannes Schneidermayer"
git config commit.gpgsign false
git config tag.gpgsign false
git config user.email "hannes@localhost"
test "$("$script")" = 0.0-0
git commit -qm Initial --allow-empty
test "$("$script")" = 0.0-1
git tag 1.0
test "$("$script")" = 1.0-0
git commit -qm Next --allow-empty
test "$("$script")" = 1.0-1
git tag v2.1
test "$("$script")" = 2.1-0
