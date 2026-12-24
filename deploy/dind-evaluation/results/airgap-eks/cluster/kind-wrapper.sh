#!/bin/sh
# kind with the node image taken from KIND_NODE_IMAGE when it is set, so
# `kind create cluster` pulls from a mirror. Without it, kind runs unchanged.
if [ -n "${KIND_NODE_IMAGE:-}" ] && [ "${1:-}" = create ] && [ "${2:-}" = cluster ]; then
	shift 2
	exec /usr/local/bin/kind.real create cluster --image "$KIND_NODE_IMAGE" "$@"
fi
exec /usr/local/bin/kind.real "$@"
