#!/usr/bin/env nu
# Kill aardvark-dns processes left behind in an old rootless network namespace.
#
# When every rootless container stops, podman tears down its rootless netns. aardvark-dns can
# survive that, still bound to the old netns. Its pidfile still points at it, so the next
# `podman start` only signals it to reload instead of starting a new one, and containers end up
# with no DNS on the network gateway (kind's worker then can't resolve the control plane).
# Killing it makes netavark start a fresh aardvark-dns in the current netns.

def log [level: string, msg: string] {
    print $"(date now | format date '%Y-%m-%dT%H:%M:%S%.3f')|($level)|($msg)"
}

def main [] {
    # Running a command in the rootless netns also creates it if it doesn't exist yet.
    let current = try { ^podman unshare --rootless-netns readlink /proc/self/ns/net | str trim } catch { "" }
    if ($current | is-empty) {
        log WRN "Could not determine the rootless network namespace; leaving aardvark-dns alone"
        return
    }

    let pids = try { ^pgrep -u (^id -u | str trim) -x aardvark-dns | lines } catch { [] }
    for pid in $pids {
        let ns = try { ^readlink $"/proc/($pid)/ns/net" | str trim } catch { "" }
        if ($ns | is-empty) or $ns == $current { continue }
        log INF $"Killing stale aardvark-dns ($pid) in ($ns) \(current netns is ($current))"
        try { ^kill $pid } catch { log WRN $"Failed to kill ($pid)" }
    }
}
