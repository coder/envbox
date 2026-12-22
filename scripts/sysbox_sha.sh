#!/usr/bin/env bash
set -euo pipefail

case "${1:-linux/$(go env GOARCH)}" in
	linux/amd64)
		printf '%s\n' '50cde0e1124c2f028792ca66ab6b3949730ec38768dca1ef93d669802275ddd9'
		;;
	linux/arm64)
		printf '%s\n' 'b565c1ae4fbd4df4892e771edf121e4308db5b4699402b45768d00cda52ea2e9'
		;;
	*)
		echo "unsupported architecture: ${1:-}" >&2
		exit 1
		;;
esac
