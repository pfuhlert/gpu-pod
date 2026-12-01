#!/bin/bash
#
# krsync: rsync to/from Kubernetes pods.
#
#   krsync -Pav ./local/dir   pod:/remote/dir          # local  <-> pod
#   krsync -Pav pod@namespace:/remote/dir ./local/dir  # with a namespace
#   krsync -Pav sshhost:/src  pod:/dest                # ssh host <-> pod
#   krsync -Pav pod:/src      user@sshhost:/dest       # pod <-> ssh host
#
# A "host:" is treated as a pod if `kubectl get pod host` finds it, otherwise
# as a normal ssh host.
#
# ssh host <-> pod: plain rsync cannot copy between two remote machines, so
# rsync runs inside the pod and its connection to the ssh host is relayed
# through this machine (kubectl exec <-> ssh). The pod never needs network
# access to the ssh host, and the ssh host needs neither kubectl nor access to
# the cluster. Both need rsync installed. Data flows through this machine.
#
# Environment:
#   KRSYNC_SSH  ssh command used for the ssh host (default: ssh),
#               e.g. KRSYNC_SSH="ssh -p 2222 -i ~/.ssh/other_key"

# --- Mode 1: invoked by rsync as its remote shell (rsync -> kubectl exec) ---
if [ -n "$KRSYNC_STARTED" ]; then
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
fi

# --- Find the remote paths (host:path) among the arguments ---
# rsync's rule: a colon before the first slash means host:path.
args=("$@")
remotes=()   # indices into args
for i in "${!args[@]}"; do
    a=${args[$i]}
    case "$a" in -*) continue ;; esac
    host=${a%%:*}
    [ "$host" = "$a" ] && continue           # no colon
    case "$host" in */*|"") continue ;; esac # slash before colon -> local path
    remotes+=("$i")
done

is_pod() {  # is_pod <host>   (host is "pod" or "pod@namespace")
    local name=${1%%@*} ns=""
    [ "$name" != "$1" ] && ns=${1#*@}
    kubectl ${ns:+-n "$ns"} get pod "$name" -o name >/dev/null 2>&1
}

pod_idx=""
ssh_idx=""
if [ "${#remotes[@]}" -eq 2 ]; then
    for i in "${remotes[@]}"; do
        if is_pod "${args[$i]%%:*}"; then
            [ -n "$pod_idx" ] && { echo "krsync: copying between two pods is not supported" >&2; exit 1; }
            pod_idx=$i
        else
            ssh_idx=$i
        fi
    done
    if [ -z "$pod_idx" ]; then
        echo "krsync: neither '${args[${remotes[0]}]%%:*}' nor '${args[${remotes[1]}]%%:*}' is a pod (kubectl get pod)" >&2
        exit 1
    fi
fi

# --- Mode 2: local <-> pod ---
if [ -z "$ssh_idx" ]; then
    export KRSYNC_STARTED=true
    exec rsync --blocking-io --rsh "$0" "$@"
fi

# --- Mode 3: ssh host <-> pod, relayed through this machine ---
#
#   pod:   rsync (client)  --rsh=helper--> fd 3/4 = kubectl exec stdin/stdout
#   here:  kubectl exec ... <fifo | ssh sshhost rsync --server ... >fifo
#
# The helper inside the pod first prints the remote command rsync wants to
# run (one line), then just shuttles bytes. Here we read that line and start
# it on the ssh host with ssh, wiring its stdin/stdout to the pod.

pod_host=${args[$pod_idx]%%:*}
pod_name=${pod_host%%@*}
pod_ns=""
[ "$pod_name" != "$pod_host" ] && pod_ns=${pod_host#*@}

# The pod-side path loses its "pod:" prefix: inside the pod it is local.
args[$pod_idx]=${args[$pod_idx]#*:}

pod_script='
h=$(mktemp) || exit 1
trap "rm -f \"$h\"" EXIT
cat > "$h" <<"EOF"
#!/bin/sh
printf "%s\n" "$*" >&4
exec 5<&0           # a background job in sh gets /dev/null as stdin,
cat <&5 >&4 &       # so pass the rsync pipe via another fd
exec cat <&3 5<&-
EOF
chmod +x "$h"
exec 3<&0 4>&1 1>&2
rsync --blocking-io --rsh "$h" "$@" </dev/null
'

kubectl_cmd=(kubectl)
[ -n "$pod_ns" ] && kubectl_cmd+=(-n "$pod_ns")
kubectl_cmd+=(exec -i "$pod_name" -- sh -c "$pod_script" krsync "${args[@]}")

tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
mkfifo "$tmp/fifo" || exit 1

"${kubectl_cmd[@]}" <"$tmp/fifo" | {
    IFS= read -r remote_cmd || exit 1
    set -f
    # rsync passes "[-l user] host rsync --server ..."; ssh joins the words
    # back into one remote command line, exactly as rsync -e ssh would.
    exec ${KRSYNC_SSH:-ssh} $remote_cmd
} >"$tmp/fifo"
# rsync normally learns the remote side's status from ssh's exit code, which
# the relay hides from it, so report whichever side failed.
status=("${PIPESTATUS[@]}")
[ "${status[0]}" -ne 0 ] && exit "${status[0]}"
exit "${status[1]}"
