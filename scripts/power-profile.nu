#!/usr/bin/env nu

# Selects a power profile on the host while annotated NodePort services are busy, and goes back to
# the previous profile once they are all quiet. Annotations on the Service:
#
#   veranda.vjftw.github.io/power-profile: performance                 # or balanced, power-saver
#   veranda.vjftw.github.io/power-profile-min-packets-per-second: "2"  # optional: UDP counts as busy from this rate
#   veranda.vjftw.github.io/power-profile-min-sessions: "1"            # optional: and from this many clients
#   veranda.vjftw.github.io/power-profile-quiet-for: 5min              # optional: how long to stay on it afterwards
#
# If several busy services ask for different profiles, the fastest wins. A service is busy while it has enough
# open sessions (UDP ones stay open for 2 minutes after a client leaves) and clients send it enough packets (UDP) or any data (TCP). That comes from the Envoy statistics of
# its forwarder container (see nodeport-sync.nu), so only traffic from the host's port counts.
#
# The previous profile is kept in a state file, so it is also restored after a crash or a reboot.
# `restore` is run by the unit's ExecStopPost. Choosing a profile by hand while a service is busy is
# left alone until everything has been quiet.

use std/log

const ANNOTATION = "veranda.vjftw.github.io/power-profile"
const FORWARDER_PREFIX = "k8s-np-"
const STATS_URL = "http://127.0.0.1:9901/stats?format=json&filter=^(udp|tcp|cluster)[.]node[.](down|up)stream_(sess|cx)_(active|rx_datagrams|rx_bytes_total)$"
const PROFILES = [power-saver balanced performance] # slowest to fastest
const PPD = [
    org.freedesktop.UPower.PowerProfiles
    /org/freedesktop/UPower/PowerProfiles
    org.freedesktop.UPower.PowerProfiles
    ActiveProfile
]

# STATE_DIRECTORY is set and created by systemd (StateDirectory=)
def state-file [] {
    $env.STATE_DIRECTORY | path join state.json
}

# ---------------------------------------------------------------------------
# Power profile
# ---------------------------------------------------------------------------

# The selected profile, or null if the daemon can't be reached.
def get-profile [] {
    let res = (busctl --json=short get-property ...$PPD | complete)
    if $res.exit_code != 0 {
        log warning $"Failed to read the power profile: ($res.stderr | str trim)"
        return null
    }
    $res.stdout | from json | get data
}

# Returns whether it worked.
def set-profile [profile: string] {
    let res = (busctl set-property ...$PPD s $profile | complete)
    if $res.exit_code != 0 {
        log warning $"Failed to select the ($profile) profile, will retry: ($res.stderr | str trim)"
    }
    $res.exit_code == 0
}

# {previous, selected} while this script is in charge of the profile, else null.
def read-state [] {
    try { open (state-file) } catch { null }
}

# Put the previous profile back, unless it was changed by hand in the meantime.
def restore-profile [] {
    if not (state-file | path exists) { return }
    let state = (read-state)
    if $state != null {
        let current = (get-profile)
        if $current == null { return }
        if $current == $state.selected and $current != $state.previous {
            if not (set-profile $state.previous) { return }
            log info $"Restored the ($state.previous) profile"
        }
    }
    rm (state-file)
}

# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------

# Annotated NodePort services as {name, profile, min_rate, min_sessions, quiet_for, forwarders}, or null if the
# cluster can't be reached.
def get-targets [] {
    let res = (kubectl --context $env.KUBE_CONTEXT --request-timeout=10s get svc -A -o json | complete)
    if $res.exit_code != 0 { return null }

    $res.stdout | from json | get items | each { |svc|
        let annotations = ($svc.metadata.annotations? | default {})
        let profile = ($annotations | get -o $ANNOTATION)
        if $profile == null or $svc.spec.type? != "NodePort" { return null }

        let id = $"($svc.metadata.namespace)-($svc.metadata.name)"
        {
            name: $"($svc.metadata.namespace)/($svc.metadata.name)"
            profile: $profile
            min_rate: (try { $annotations | get -o $"($ANNOTATION)-min-packets-per-second" | default "2" | into float } catch { null })
            min_sessions: (try { $annotations | get -o $"($ANNOTATION)-min-sessions" | default "1" | into int } catch { null })
            quiet_for: (try { $annotations | get -o $"($ANNOTATION)-quiet-for" | default "5min" | into duration } catch { null })
            forwarders: ($svc.spec.ports | each { |p| $"($FORWARDER_PREFIX)($id)-($p.nodePort)-($p.protocol? | default TCP | str lowercase)" })
        }
    } | compact
}

# Whether a target's annotations make sense.
def is-valid [target: record] {
    $target.profile in $PROFILES and $target.min_rate != null and $target.min_sessions != null and $target.quiet_for != null
}

# Traffic from clients so far, summed over a target's forwarders, or null if none can be read:
# {sessions: open now, packets: UDP only, bytes: TCP only}
def usage [target: record] {
    let pids = (
        podman inspect --format "{{.State.Pid}}" ...$target.forwarders | complete
        | get stdout | lines | where { |pid| $pid =~ '^[1-9][0-9]*$' }
    )
    let stats = ($pids | each { |pid|
        # Envoy's statistics are only served inside the forwarder's network namespace
        let res = (nsenter --target $pid --user --net --preserve-credentials curl -sfg --max-time 3 $STATS_URL | complete)
        if $res.exit_code == 0 { $res.stdout | from json | get stats } else { [] }
    } | flatten)
    if ($stats | is-empty) { return null }

    let total = { |names| $stats | where { |s| $s.name? in $names } | get value | append 0 | math sum }
    {
        sessions: (do $total [udp.node.downstream_sess_active cluster.node.upstream_cx_active])
        packets: (do $total [udp.node.downstream_sess_rx_datagrams])
        bytes: (do $total [tcp.node.downstream_cx_rx_bytes_total])
    }
}

# Whether clients were active between two samples of a target.
def is-active [target: record, last: record, current: record] {
    if $current.sessions < ([$target.min_sessions 1] | math max) { return false }
    let rate = ($current.packets - $last.packets) / (($current.time - $last.time) / 1sec)
    $rate >= $target.min_rate or $current.bytes > $last.bytes
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# Make the selected profile match what the busy services want. Returns whether it was changed by hand.
def apply-profile [wanted: string, busy: list<string>] {
    let current = (get-profile)
    if $current == null { return false }
    let state = (read-state)

    if $state != null and $current != $state.selected {
        log info $"($current) was selected by hand, leaving it alone until everything is quiet"
        rm (state-file)
        return true
    }
    if $state != null and $state.selected == $wanted { return false }

    # Written first: a crash in between must not lose the previous profile
    let previous = ($state.previous? | default $current)
    {previous: $previous, selected: $wanted} | save -f (state-file)
    if $current == $wanted or (set-profile $wanted) {
        log info $"($busy | str join ', ') busy, switched from ($current) to ($wanted)"
    } else if $state == null {
        rm (state-file)
    } else {
        $state | save -f (state-file)
    }
    false
}

def "main restore" [] {
    restore-profile
}

def main [--poll: duration = 15sec] {
    restore-profile

    mut targets: any = []
    mut samples: any = {}  # name -> {time, sessions, packets, bytes}
    mut active: any = {}   # name -> when it was last busy
    mut overridden = false

    log info $"Watching services annotated with ($ANNOTATION)"
    loop {
        # Keep using the last known services while the cluster is unreachable
        let found = (get-targets)
        if $found != null and $found != $targets {
            $targets = $found
            for t in $targets {
                if (is-valid $t) {
                    log info $"Watching ($t.name): ($t.profile) from ($t.min_sessions) sessions and ($t.min_rate) packets/s, for ($t.quiet_for) after"
                } else {
                    log warning $"Ignoring ($t.name): invalid ($ANNOTATION) annotations"
                }
            }
        }
        let valid = ($targets | where { |t| is-valid $t })

        for t in $valid {
            let now = (date now)
            let usage = (usage $t)
            if $usage == null {
                $samples = ($samples | reject -o $t.name)
                continue
            }
            let current = ($usage | insert time $now)
            let last = ($samples | get -o $t.name)
            if $last != null and (is-active $t $last $current) {
                $active = ($active | upsert $t.name $now)
            }
            $samples = ($samples | upsert $t.name $current)
        }

        let now = (date now)
        let last_busy = $active
        let busy = ($valid | where { |t|
            let since = ($last_busy | get -o $t.name)
            $since != null and ($now - $since) < $t.quiet_for
        })

        if ($busy | is-empty) {
            $overridden = false
            restore-profile
        } else if not $overridden {
            let wanted = ($PROFILES | where { |p| $p in $busy.profile } | last)
            let counts = $samples
            $overridden = (apply-profile $wanted ($busy | each { |t|
                $"($t.name) \(($counts | get -o $t.name | get -o sessions | default 0) sessions\)"
            }))
        }
        sleep $poll
    }
}
