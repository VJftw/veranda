#!/usr/bin/env nu

# Backs up the kind cluster things that can't be recreated from git:
#   - cert-manager TLS Secrets and ACME account keys (avoids Let's Encrypt re-issuance)
#   - PVCs that opt in with the label  veranda.vjftw.github.io/kind-backup=true
# Writes plain, unencrypted files to $BACKUP_DESTINATION_PATH/kind.
#
# PVC options (set via the PVC's metadata; for a StatefulSet, volumeClaimTemplates metadata):
#   labels:       veranda.vjftw.github.io/kind-backup: "true"
#   annotations:  veranda.vjftw.github.io/kind-backup-paths: "sub/dir other/dir"   # optional; default: whole volume
#
# The volume is read straight from the kind node's filesystem (local-path provisioner),
# so it works whether or not a pod is running. It is a live copy: apps that can be
# mid-write (databases!) need their own consistent dump instead.
#
# Usage:
#   backup.nu                                   back up (what the systemd timer runs)
#   backup.nu restore certs [file]              kubectl apply the newest (or given) cert-secrets backup
#   backup.nu restore pvc <namespace> <name> [file]
#       extract the newest (or given) tar into the PVC's directory on the kind node. The PVC must be
#       Bound and no pod may be using it: scale the workload to 0 first, scale it back up afterwards.
#       Files are extracted over the volume; nothing is deleted first.
#
# Env (optional): BACKUP_DESTINATION_PATH (default: backup.destinationPath in settings.yaml),
#   KUBE_CONTEXT (default: current kubectl context), BACKUP_KEEP (default 14)

use std/log

const SETTINGS = (path self ../settings.yaml)

const BACKUP_LABEL = "veranda.vjftw.github.io/kind-backup=true"
const PATHS_ANNOTATION = "veranda.vjftw.github.io/kind-backup-paths"

# Server-side fields that must not be re-applied.
const DROP_METADATA = [uid resourceVersion creationTimestamp managedFields ownerReferences generation selfLink]

def --wrapped kubectl [...args: string] {
    ^kubectl --context $env.KUBE_CONTEXT ...$args
}

# Fill in BACKUP_DESTINATION_PATH / KUBE_CONTEXT when not provided (the systemd unit sets both).
def --env setup-env [] {
    if ($env.BACKUP_DESTINATION_PATH? | default "" | is-empty) {
        $env.BACKUP_DESTINATION_PATH = (open $SETTINGS | get backup.destinationPath)
    }
    if ($env.KUBE_CONTEXT? | default "" | is-empty) {
        $env.KUBE_CONTEXT = (^kubectl config current-context | str trim)
    }
}

# Node and directory backing a bound PVC (kind's local-path provisioner). Errors if it isn't node-local.
def pvc-location [pvc: record] {
    let pv = (kubectl get pv $pvc.spec.volumeName -o json | from json)
    let path = ($pv.spec.hostPath?.path? | default ($pv.spec.local?.path? | default ""))
    let node = ($pv.spec.nodeAffinity?.required?.nodeSelectorTerms?.0?.matchExpressions?.0?.values?.0? | default "")
    if ($path | is-empty) or ($node | is-empty) {
        error make {msg: $"($pvc.metadata.namespace)/($pvc.metadata.name): PV is not a node-local volume"}
    }
    {node: $node, path: $path}
}

# Regex matching backup files of one PVC: pvc-<ns>-<name>-<timestamp>...
def file-pattern [prefix: string] {
    $"^($prefix | str replace --all --regex '([.+*?()\\[\\]{}|^$\\\\])' '\\$1')\\d{4}-"
}

# TLS Secrets issued by cert-manager (by annotation) plus its ACME account keys.
def backup-cert-secrets [dir: string, timestamp: string] {
    let secrets = (
        kubectl get secret -A -o json
        | from json
        | get items
        | where { |s|
            let issued = ("cert-manager.io/certificate-name" in ($s.metadata.annotations? | default {} | columns))
            let accountKey = ($s.metadata.namespace == "cert-manager" and ($s.metadata.name | str ends-with "-account-key"))
            $issued or $accountKey
        }
        | each { |s| $s | update metadata { |row| $row.metadata | reject -o ...$DROP_METADATA } }
    )

    if ($secrets | is-empty) {
        log warning "No cert-manager secrets found; skipping"
        return
    }

    let path = ([ $dir, $"kind-cert-secrets-($timestamp).yaml" ] | path join)
    # Private keys: create the file owner-only before writing.
    ^install -m 600 /dev/null $path
    {apiVersion: "v1", kind: "List", items: $secrets} | to yaml | save -f $path
    log info $"Backed up ($secrets | length) secrets to ($path)"
}

# Tar one PVC's directory out of its kind node. Returns true on success.
def backup-pvc [pvc: record, dir: string, timestamp: string] {
    let ns = $pvc.metadata.namespace
    let name = $pvc.metadata.name
    let label = $"($ns)/($name)"

    let loc = (try { pvc-location $pvc } catch { |e|
        log error $e.msg
        return false
    })
    let node = $loc.node
    let volumePath = $loc.path

    let subpaths = (($pvc.metadata.annotations? | default {} | get -o $PATHS_ANNOTATION | default ".") | split row " " | where { |p| $p != "" })
    let path = ([ $dir, $"pvc-($ns)-($name)-($timestamp).tar" ] | path join)
    let partial = $"($path).partial"

    # Redirect in bash (not a nu pipe) so podman's exit status is preserved.
    let res = (with-env {PARTIAL: $partial} {
        do { ^bash -c 'podman exec "$0" tar -C "$1" -cf - "${@:2}" > "$PARTIAL"' $node $volumePath ...$subpaths } | complete
    })
    let valid = ($res.exit_code == 0 and ((do { ^tar -tf $partial } | complete).exit_code == 0))
    if not $valid {
        log error $"($label): backup failed: ($res.stderr | str trim)"
        rm -f $partial
        return false
    }
    mv $partial $path
    log info $"Backed up ($label) \(($subpaths | str join ' ')\) to ($path)"
    true
}

# Keep only the newest `keep` files matching <prefix><timestamp>... for each prefix.
def prune [dir: string, prefix: string, keep: int] {
    let pattern = (file-pattern $prefix)
    let stale = (
        ls $dir
        | where { |f| ($f.name | path basename) =~ $pattern }
        | sort-by name --reverse
        | skip $keep
    )
    for f in $stale {
        log info $"Removing ($f.name)"
        rm $f.name
    }
}

# Newest backup file for a prefix, or null.
def latest-backup [dir: string, prefix: string] {
    if not ($dir | path exists) { return null }
    let pattern = (file-pattern $prefix)
    let files = (ls $dir | where { |f| ($f.name | path basename) =~ $pattern and not ($f.name | str ends-with ".partial") } | sort-by name)
    if ($files | is-empty) { null } else { $files | last | get name }
}

# Restore cert-manager secrets (kubectl apply, safe to repeat).
def "main restore certs" [file?: path] {
    setup-env
    let dir = ([ $env.BACKUP_DESTINATION_PATH, kind ] | path join)
    let source = ($file | default (latest-backup $dir "kind-cert-secrets-"))
    if ($source | is-empty) {
        error make {msg: $"no kind-cert-secrets-* backup in ($dir)"}
    }
    log info $"Applying ($source)"
    kubectl apply --server-side --force-conflicts -f $source
}

# Extract a PVC backup into the volume's directory on the kind node.
def "main restore pvc" [namespace: string, name: string, file?: path] {
    setup-env
    let dir = ([ $env.BACKUP_DESTINATION_PATH, kind ] | path join)
    let source = ($file | default (latest-backup $dir $"pvc-($namespace)-($name)-") | default "")
    if ($source | is-empty) or not ($source | path exists) {
        error make {msg: $"no backup found for ($namespace)/($name) in ($dir)"}
    }

    let pvc = (kubectl -n $namespace get pvc $name -o json | from json)
    if $pvc.status.phase != "Bound" {
        error make {msg: $"($namespace)/($name) is ($pvc.status.phase), not Bound. Create the workload first, then scale it to 0."}
    }

    let users = (
        kubectl get pods -A -o json | from json | get items
        | where { |p|
            let active = ($p.status.phase not-in ["Succeeded" "Failed"])
            let uses = ($p.spec.volumes? | default [] | any { |v| ($v.persistentVolumeClaim?.claimName? | default "") == $name })
            $active and $uses and $p.metadata.namespace == $namespace
        }
        | get metadata.name
    )
    if ($users | is-not-empty) {
        error make {msg: $"($namespace)/($name) is in use by pods: ($users | str join ', '). Scale the workload to 0 first."}
    }

    let loc = (pvc-location $pvc)
    log info $"Restoring ($source) into ($loc.node):($loc.path)"
    # Extract as root in the node so the numeric owners stored in the tar are preserved.
    with-env {SOURCE: $source} {
        ^bash -c 'podman exec -i "$0" tar -C "$1" -xf - < "$SOURCE"' $loc.node $loc.path
    }
    log info "Restored. Scale the workload back up."
}

def main [] {
    setup-env
    let dest = $env.BACKUP_DESTINATION_PATH
    let keep = ($env.BACKUP_KEEP? | default "14" | into int)
    let dir = ([ $dest, kind ] | path join)
    mkdir $dir
    let timestamp = (date now | date to-timezone UTC | format date "%Y-%m-%dT%H-%M-%SZ")

    backup-cert-secrets $dir $timestamp
    prune $dir "kind-cert-secrets-" $keep

    let pvcs = (kubectl get pvc -A -l $BACKUP_LABEL -o json | from json | get items | where { |p| $p.status.phase == "Bound" })
    if ($pvcs | is-empty) {
        log info $"No bound PVCs labelled ($BACKUP_LABEL)"
    }
    for pvc in $pvcs {
        if (backup-pvc $pvc $dir $timestamp) {
            prune $dir $"pvc-($pvc.metadata.namespace)-($pvc.metadata.name)-" $keep
        }
    }
}
