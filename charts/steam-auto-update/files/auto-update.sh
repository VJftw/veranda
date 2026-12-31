#!/bin/bash
# Restarts annotated Steam game servers when Steam has a newer build and nobody is connected.
# See values.yaml for the annotations.
set -euo pipefail

PREFIX=veranda.vjftw.github.io/steam-auto-update
SAMPLE_SECONDS=${SAMPLE_SECONDS:-60}
# State, kept as StatefulSet annotations (outside the pod template, so Helm leaves them alone)
EMPTY_SINCE=$PREFIX-empty-since
ATTEMPTED=$PREFIX-attempted-manifest

fmt() { date -u -d "@$1" +%FT%TZ; }
is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# Checks one server, given its StatefulSet as JSON. Runs in its own subshell.
check() {
  local sts_json=$1 ns sts pod container app_id depot_id manifests saves min_empty max_idle
  ns=$(jq -r .metadata.namespace <<<"$sts_json")
  sts=$(jq -r .metadata.name <<<"$sts_json")
  pod=$sts-0
  container=$(jq -r '.spec.template.spec.containers[0].name' <<<"$sts_json")

  log() { echo "$(date -u +%FT%TZ) $ns/$sts: $*"; }
  annotation() { jq -r --arg k "$1" --arg d "${2:-}" '.metadata.annotations[$k] // $d' <<<"$sts_json"; }
  annotate() { kubectl -n "$ns" annotate statefulset "$sts" --overwrite "$@" >/dev/null; }
  in_pod() { kubectl -n "$ns" exec "$pod" -c "$container" -- "$@"; }

  app_id=$(annotation $PREFIX-app-id)
  depot_id=$(annotation $PREFIX-depot-id)
  manifests=$(annotation $PREFIX-manifests)
  saves=$(annotation $PREFIX-saves)
  min_empty=$(annotation $PREFIX-min-empty-minutes 30)
  max_idle=$(annotation $PREFIX-max-idle-packets 20)
  if ! is_number "$app_id" || ! is_number "$depot_id" || ! is_number "$min_empty" || ! is_number "$max_idle" || [ -z "$manifests" ]; then
    log "ERROR: missing or invalid $PREFIX annotations"; return 1
  fi
  if [ "$(jq -r .spec.replicas <<<"$sts_json")" != 1 ]; then
    log "does not have exactly one replica, skipping"; return 0
  fi

  local ready
  ready=$(kubectl -n "$ns" get pod "$pod" --ignore-not-found -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}') || {
    log "ERROR: could not read pod $pod"; return 1
  }
  if [ "$ready" != True ]; then
    log "pod $pod is not ready, skipping"; return 0
  fi

  # 1. Is anyone connected? Connected players send a constant stream of UDP packets; an empty
  #    server receives almost none. Checked on every run, so the server has to be seen empty
  #    continuously before it can be restarted.
  local before after packets now empty_since
  udp_in() { in_pod cat /proc/net/snmp | awk '/^Udp: [0-9]/ {print $2}'; }
  before=$(udp_in); sleep "$SAMPLE_SECONDS"; after=$(udp_in)
  if ! is_number "$before" || ! is_number "$after"; then
    log "ERROR: could not count UDP packets"; return 1
  fi
  packets=$((after - before))
  now=$(date +%s)
  empty_since=$(annotation $EMPTY_SINCE)
  # A negative count means that the pod was replaced meanwhile
  if [ "$packets" -gt "$max_idle" ] || [ "$packets" -lt 0 ]; then
    [ -z "$empty_since" ] || annotate "$EMPTY_SINCE-"
    log "players connected ($packets UDP packets in ${SAMPLE_SECONDS}s)"; return 0
  fi
  if ! is_number "$empty_since"; then
    annotate "$EMPTY_SINCE=$now"
    log "server empty ($packets UDP packets in ${SAMPLE_SECONDS}s), starting the empty timer"; return 0
  fi

  # 2. Is there an update?
  local latest installed
  latest=$(curl -fsS --retry 3 "https://api.steamcmd.net/v1/info/$app_id" |
    jq -er --arg app "$app_id" --arg depot "$depot_id" '.data[$app].depots[$depot].manifests.public.gid')
  # DepotDownloader keeps a <depot>_<manifest>.manifest per installed build; the newest is current.
  installed=$(in_pod sh -c 'ls -t "$1" 2>/dev/null' _ "$manifests" |
    sed -nE "s/^${depot_id}_([0-9]+)\.manifest$/\1/p" | awk 'NR == 1')
  if ! is_number "$latest" || ! is_number "$installed"; then
    log "ERROR: could not read the latest ($latest) or installed ($installed) manifest"; return 1
  fi
  if [ "$latest" = "$installed" ]; then
    log "up to date (manifest $installed), empty since $(fmt "$empty_since")"; return 0
  fi
  # If a restart for this manifest already happened and it still is not installed, do not loop.
  if [ "$(annotation $ATTEMPTED)" = "$latest" ]; then
    log "WARNING: already restarted for manifest $latest but $installed is still installed, not retrying"; return 0
  fi
  log "update available: installed $installed, latest $latest"

  # 3. Has it been empty long enough, and has the world been saved since everyone left?
  local empty_minutes=$(((now - empty_since) / 60)) saved
  if [ "$empty_minutes" -lt "$min_empty" ]; then
    log "empty for ${empty_minutes}m, waiting until ${min_empty}m"; return 0
  fi
  if [ -n "$saves" ]; then
    # $1 is unquoted to expand the glob
    saved=$(in_pod sh -c 'stat -c %Y $1 2>/dev/null' _ "$saves" | sort -n | awk 'END {print}')
    if ! is_number "$saved" || [ "$saved" -le "$empty_since" ]; then
      log "no save since the server became empty at $(fmt "$empty_since"), waiting"; return 0
    fi
  fi

  log "empty since $(fmt "$empty_since"), restarting $pod to update"
  annotate "$ATTEMPTED=$latest"
  kubectl -n "$ns" delete pod "$pod" --wait=false
}

servers=$(kubectl get statefulsets -A -o json |
  jq -c --arg k $PREFIX-app-id '.items[] | select(.metadata.annotations[$k]?)')
if [ -z "$servers" ]; then
  echo "no StatefulSets annotated with $PREFIX-app-id"; exit 0
fi

# Side by side, so one slow or broken server does not hold up the others
pids=()
while IFS= read -r server; do
  (check "$server") &
  pids+=($!)
done <<<"$servers"
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
exit $failed
