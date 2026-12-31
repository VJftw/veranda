#!/usr/bin/env nu

# Writes the kind cluster config and the systemd user units that run the cluster, from settings.yaml.
# The units run the scripts in this repo from wherever it is checked out, so run this again after moving it.
# Nothing is started or restarted.

use std/log

const REPO = (path self .)

def write [path: string, content: string] {
    mkdir ($path | path dirname)
    $content | save -f $path
    log info $"wrote ($path)"
}

# A record of sections to a systemd unit. Trailing underscores on keys are dropped, to allow repeated keys.
def to-unit []: record -> string {
    transpose section data | each {|s|
        $"[($s.section)]\n" + ($s.data | transpose k v | each {|kv| $"($kv.k | str trim --right --char '_')=($kv.v)" } | str join "\n")
    } | str join "\n\n" | $in + "\n"
}

def main [
    --home: path # write below this folder instead of your home folder, to see what would be written
] {
    let settingsPath = ($env.VERANDA_SETTINGS? | default ([$REPO settings.yaml] | path join))
    if not ($settingsPath | path exists) {
        error make {msg: $"($settingsPath) not found. Copy settings.example.yaml to it and fill it in."}
    }
    let settings = (open $settingsPath)

    let config = ([($home | default $nu.home-dir) .config] | path join)
    let units = ([$config systemd user] | path join)
    let cluster = $"kind-(whoami)"
    let clusterConfig = ([$config veranda $"($cluster).cluster.yaml"] | path join)

    let shims = ([$nu.home-dir .local share mise shims] | path join)
    let nu_ = $"($shims)/nu"
    let scripts = ([$REPO scripts] | path join)
    # WorkingDirectory makes mise use the versions in this repo's mise.toml
    let common = {
        WorkingDirectory: $REPO
        Environment: $"PATH=($shims):/usr/local/bin:/usr/bin:/bin"
    }

    # Podman's default port forwarder hides clients' addresses from containers; pasta's keeps them.
    # Only change this while no containers are running.
    write ([$config containers containers.conf.d kind.conf] | path join) "[network]
rootless_port_forwarder = \"pasta\"
"

    let mounts = ($settings.mounts? | default [] | each {|m| $"
      - hostPath: ($m.hostPath)
        containerPath: /mnt/($m.name)
        readOnly: ($m.readOnly? | default true)
        selinuxRelabel: false"
    } | str join)

    write $clusterConfig $"---
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ($cluster)
nodes:
  - role: control-plane
  - role: worker
    extraMounts:
      - hostPath: ($nu.home-dir)/.($cluster)-mounts
        containerPath: /mnt/host
        selinuxRelabel: true
        propagation: HostToContainer($mounts)
"

    write $"($units)/($cluster).service" ({
        Unit: {
            Description: $"kind Cluster: ($cluster)"
            After: "podman.socket network-online.target"
            Wants: "network-online.target"
            Requires: "podman.socket"
            # Keep the NodePort forwarders running whenever the cluster is up. Requires= on that unit
            # stops it with the cluster, but nothing started it again afterwards.
            Upholds: $"($cluster)-nodeports.service"
        }
        Service: {
            Type: "oneshot"
            Restart: "on-failure"
            RestartSec: 5
            RemainAfterExit: "yes"
            ...$common
            Environment_: "KIND_EXPERIMENTAL_PROVIDER=podman"
            ExecStartPre: $"/usr/bin/mkdir -p %h/.($cluster)-mounts"
            ExecStartPre_: $"-($nu_) ($scripts)/clear-stale-dns.nu"
            # Does nothing if the cluster already exists
            ExecStartPre__: $"-($shims)/kind create cluster --config ($clusterConfig)"
            ExecStart: $"-/usr/bin/podman start ($cluster)-control-plane ($cluster)-worker"
            # kind creates the node containers without a restart policy, so nothing brings them back
            # if they exit unexpectedly. Re-applied on every start so it survives the cluster being recreated.
            # A deliberate `podman stop` (including ExecStop) does not trigger a restart.
            # (`podman update` takes one container per call). "-" so a failure here can't fail the unit:
            # systemd would then kill the unit's cgroup, which holds podman's API port forwarder.
            ExecStartPost: $"-/usr/bin/podman update --restart=always ($cluster)-control-plane"
            ExecStartPost_: $"-/usr/bin/podman update --restart=always ($cluster)-worker"
            ExecStop: $"/usr/bin/podman stop ($cluster)-control-plane ($cluster)-worker"
        }
        Install: { WantedBy: "default.target" }
    } | to-unit)

    write $"($units)/($cluster)-nodeports.service" ({
        Unit: {
            Description: $"Auto-sync Kubernetes NodePorts to Rootless Podman for ($cluster)"
            After: $"($cluster).service"
            Wants: "network-online.target"
            Requires: $"($cluster).service"
        }
        Service: {
            Type: "simple"
            ...$common
            ExecStart: $"($nu_) ($scripts)/nodeport-sync.nu"
            # The forwarders' processes live in this cgroup. Only stop the watcher, so restarting it
            # doesn't cut off everyone using a NodePort (e.g. people in a game).
            KillMode: "process"
            Restart: "always"
            RestartSec: "5s"
        }
        Install: { WantedBy: "default.target" }
    } | to-unit)

    # Selects a power profile while services annotated with veranda.vjftw.github.io/power-profile are busy
    write $"($units)/($cluster)-power-profile.service" ({
        Unit: {
            Description: $"Power profile for busy annotated services on ($cluster)"
            After: $"($cluster).service"
            Wants: "network-online.target"
        }
        Service: {
            Type: "simple"
            ...$common
            Environment_: $"KUBE_CONTEXT=kind-($cluster)"
            ExecStart: $"($nu_) ($scripts)/power-profile.nu"
            ExecStopPost: $"($nu_) ($scripts)/power-profile.nu restore"
            StateDirectory: $"($cluster)-power-profile"
            Restart: "always"
            RestartSec: "10s"
        }
        Install: { WantedBy: "default.target" }
    } | to-unit)

    write $"($units)/($cluster)-backup.service" ({
        Unit: {
            Description: $"Back up cert-manager secrets and labelled PVCs from ($cluster)"
            After: $"($cluster).service"
            Wants: "network-online.target"
        }
        Service: {
            Type: "oneshot"
            Restart: "on-failure"
            RestartSec: 5
            ...$common
            Environment_: $"KUBE_CONTEXT=kind-($cluster)"
            Environment__: $"BACKUP_DESTINATION_PATH=($settings.backup.destinationPath)"
            ExecStart: $"($nu_) ($scripts)/backup.nu"
        }
        Install: { WantedBy: "default.target" }
    } | to-unit)

    write $"($units)/($cluster)-backup.timer" ({
        Unit: { Description: $"Daily backup for ($cluster)" }
        Timer: {
            OnCalendar: "daily"
            Persistent: "true"
            Unit: $"($cluster)-backup.service"
        }
        Install: { WantedBy: "timers.target" }
    } | to-unit)

    if $home != null { return }

    ^systemctl --user daemon-reload
    print $"
To start everything, now and at login:
  systemctl --user enable --now ($cluster).service ($cluster)-power-profile.service ($cluster)-backup.timer
Then install the apps:
  helmfile apply"
}
