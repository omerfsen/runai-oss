#!/usr/bin/env bash
# Lab 11: a background Deployment runs on the idle GPU, is evicted when team-a
# claims its half, and comes back when team-a is done.
set -euo pipefail
cd "$(dirname "$0")" && source ../lib.sh
trap 'k delete -f background.yaml -f foreground.yaml --ignore-not-found --wait=true --timeout=120s >/dev/null' EXIT

project_create batch 0
running_bg() {  # name of the Running background pod, if any
  k -n runai-batch get pods -l app=background --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}
wait_bg() { for _ in $(seq 1 80); do bg=$(running_bg); [[ -n $bg ]] && return 0; sleep 3; done; return 1; }

k apply -f background.yaml >/dev/null
wait_bg || { echo "FAIL: background pod never ran on the idle GPU"; exit 1; }
first=$bg
pg=$(k -n runai-batch get pod "$first" -o jsonpath='{.metadata.annotations.pod-group-name}')
[[ -n $pg ]] || { echo "FAIL: $first has no pod-group-name annotation"; exit 1; }
echo "  idle GPU: background pod $first Running"

k apply -f foreground.yaml >/dev/null
wait_phase runai-team-a foreground Running 300 || { pending_reason runai-team-a foreground; exit 1; }
if [[ $(k -n runai-batch get pod "$first" -o jsonpath='{.status.phase}{.metadata.deletionTimestamp}' 2>/dev/null || true) == Running ]]; then
  echo "FAIL: team-a runs but $first still holds the GPU"; exit 1
fi
# On 3.0.28 (KAI scheduler v0.18.9) a background pod is not preempted: the
# backgroundpods plugin evicts it with a fixed message that names no
# workload, so match it on the pod's PodGroup, after team-a's pod was created.
since=$(k -n runai-team-a get pod foreground -o jsonpath='{.metadata.creationTimestamp}')
why=""
for _ in $(seq 1 20); do
  why=$(k -n runai-batch get events --field-selector "reason=Evict,involvedObject.name=$pg" -o json \
    | jq -r --arg t "$since" '.items[] | select(((.lastTimestamp // .eventTime // "") | sub("\\.[0-9]+Z$"; "Z")) >= $t) | .message' \
    | grep -x "Evicted to make room for a workload on this node" | tail -1 || true)
  [[ -n $why ]] && break; sleep 3
done
[[ -n $why ]] || { echo "FAIL: background pod was not evicted for team-a"; exit 1; }
echo "  Evict $pg: $why"

k delete -f foreground.yaml --wait=true >/dev/null
wait_bg || { echo "FAIL: background did not come back after team-a finished"; exit 1; }
echo "  team-a done: background pod $bg Running again"
echo "PASS: background work used only idle GPU time"
