#!/bin/bash

if [ -z "$KRSYNC_STARTED" ]; then
    export KRSYNC_STARTED=true
    exec rsync --blocking-io --rsh "$0" "$@"
fi

pod=$1
shift

namespace=""

# If user uses pod@namespace, rsync passes args as:
#   -l <pod> <namespace> ...
if [ "$pod" = "-l" ]; then
    pod=$1
    shift
    namespace="$1"
    shift
fi

if [ -n "$namespace" ]; then
    exec kubectl -n "$namespace" exec -i "$pod" -- "$@"
else
    exec kubectl exec -i "$pod" -- "$@"
fi
