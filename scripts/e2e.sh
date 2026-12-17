#!/bin/bash
set -euo pipefail
case "${1:-all}" in
    all) "$0" chat; "$0" pairing ;;
    chat) swift scripts/NativeUI.swift e2e chat ;;
    pairing) (cd bridge && WA_TEST_QR=1 go test -count=1 -run '^TestQRHandshake$' ./...) ;;
    *) echo "Use CASE=chat or CASE=pairing" >&2; exit 2 ;;
esac
