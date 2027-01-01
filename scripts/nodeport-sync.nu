#!/usr/bin/env nu

# Keeps one Envoy forwarder container (podman) per Kubernetes NodePort service
# port, so NodePorts on the kind node are reachable from the host.
#
# Each forwarder is named: k8s-np-<namespace>-<service>-<nodePort>-<protocol>
# and logs the clients that used it (podman logs <name>).
#
# The service itself sees the forwarder's address instead of the client's. If it understands the PROXY
# protocol, annotate it to have the client's address passed on (TCP ports only):
#
#   veranda.vjftw.github.io/proxy-protocol: "true"
#
# The host listens on the NodePort's own number, on every address. A service with one port can choose
# another, optionally on one address. 0.0.0.0 leaves out IPv6, which the router may not keep private:
#
#   veranda.vjftw.github.io/host-port: "8096"   # or "0.0.0.0:8096"

use std/log

const NAME_PREFIX = "k8s-np-"
# Same version as the gateway's Envoy (see envoy-gateway in platform/helmfile.yaml)
const ENVOY_IMAGE = "docker.io/envoyproxy/envoy:distroless-v1.40.2"
const PROXY_PROTOCOL_ANNOTATION = "veranda.vjftw.github.io/proxy-protocol"
const HOST_PORT_ANNOTATION = "veranda.vjftw.github.io/host-port"
# Fingerprint of a forwarder's settings, so that it's replaced when they change
const CONFIG_LABEL = "veranda.vjftw.github.io/config"
const PODMAN_NETWORK = "kind"
const CONTROL_PLANE_LABEL = "node-role.kubernetes.io/control-plane"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Run `cmd` (a closure returning an external command) and log if it fails.
# Returns the `complete` record so callers can still inspect the result.
def attempt [description: string, cmd: closure] {
    let res = (do $cmd | complete)
    if $res.exit_code != 0 {
        log error $"Failed to ($description): ($res.stderr | str trim)"
    }
    $res
}

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------

# Name of the node to forward to: the first worker, or the first node on a
# single-node cluster. Returns null on failure.
def get-target-node [] {
    let res = (attempt "query Kubernetes nodes" { kubectl get nodes -o json })
    if $res.exit_code != 0 { return null }

    let nodes = ($res.stdout | from json | get items)
    if ($nodes | is-empty) {
        log error "No Kubernetes nodes found in cluster"
        return null
    }

    let workers = (
        $nodes
        | where { |n| $CONTROL_PLANE_LABEL not-in ($n.metadata.labels? | default {} | columns) }
    )

    ($workers | append $nodes | first).metadata.name
}

# Forwarder containers that currently exist in podman (any state).
# Returns a table of {name, state, config}, or an empty list on failure.
def get-existing-forwarders [] {
    let res = (attempt "list Podman containers" { podman ps -a --format $"{{.Names}}\t{{.State}}\t{{.Label \"($CONFIG_LABEL)\"}}" })
    if $res.exit_code != 0 { return [] }

    $res.stdout
    | lines
    | where { |line| ($line | str trim) != "" }
    | split column "\t" name state config
    | where { |c| $c.name starts-with $NAME_PREFIX }
}

# Forwarders that should exist, one per NodePort service port.
# Returns a table of {name, node_port, host_port, protocol, envoy, config}, or null on failure.
def get-desired-forwarders [target_node: string] {
    let res = (attempt "query Kubernetes services" { kubectl get svc -A -o json })
    if $res.exit_code != 0 { return null }

    $res.stdout
    | from json
    | get items
    | where { |svc| ($svc.spec.type? | default "") == "NodePort" }
    | each { |svc|
        let proxy_protocol = ($svc.metadata.annotations? | default {} | get -o $PROXY_PROTOCOL_ANNOTATION) == "true"
        let annotated = ($svc.metadata.annotations? | default {} | get -o $HOST_PORT_ANNOTATION | default "")
        let host_port = if ($annotated | is-empty) {
            null
        } else if ($svc.spec.ports | length) == 1 and $annotated =~ '^(\d+(\.\d+){3}:)?\d+$' {
            $annotated
        } else {
            log warning $"Ignoring ($HOST_PORT_ANNOTATION) on ($svc.metadata.namespace)/($svc.metadata.name): needs a single-port service and a value like 8096 or 0.0.0.0:8096"
            null
        }
        $svc.spec.ports | each { |p|
            let node_port = ($p.nodePort | into string)
            let protocol = ($p.protocol? | default "TCP" | str lowercase)
            let envoy = (envoy-config $p.nodePort $protocol $target_node $proxy_protocol | to json --raw)
            {
                name: $"($NAME_PREFIX)($svc.metadata.namespace)-($svc.metadata.name)-($node_port)-($protocol)"
                node_port: $node_port
                host_port: ($host_port | default $node_port)
                protocol: $protocol
                envoy: $envoy
                config: ($"($ENVOY_IMAGE) ($envoy)(if $host_port != null { $' ($host_port)' })" | hash sha256 | str substring 0..15)
            }
        }
    }
    | flatten
}

# ---------------------------------------------------------------------------
# Envoy
# ---------------------------------------------------------------------------

# Envoy config that forwards one port to the same port on the node.
def envoy-config [port: int, protocol: string, target_node: string, proxy_protocol: bool] {
    let access_log = [{
        name: stdout
        typed_config: {
            "@type": "type.googleapis.com/envoy.extensions.access_loggers.stream.v3.StdoutAccessLog"
            log_format: {text_format_source: {inline_string: (
                "%START_TIME% client=%DOWNSTREAM_REMOTE_ADDRESS% duration=%DURATION%ms received=%BYTES_RECEIVED% sent=%BYTES_SENT% flags=%RESPONSE_FLAGS%\n"
            )}}
        }
    }]

    let listener = if $protocol == "udp" {
        {
            address: {socket_address: {protocol: UDP, address: "0.0.0.0", port_value: $port}}
            udp_listener_config: {downstream_socket_config: {max_rx_datagram_size: 9000}}
            listener_filters: [{
                name: udp_proxy
                typed_config: {
                    "@type": "type.googleapis.com/envoy.extensions.filters.udp.udp_proxy.v3.UdpProxyConfig"
                    stat_prefix: node
                    # A client that's silent for longer looks like a new one to the service
                    idle_timeout: "120s"
                    upstream_socket_config: {max_rx_datagram_size: 9000}
                    matcher: {on_no_match: {action: {
                        name: route
                        typed_config: {
                            "@type": "type.googleapis.com/envoy.extensions.filters.udp.udp_proxy.v3.Route"
                            cluster: node
                        }
                    }}}
                    access_log: $access_log
                }
            }]
        }
    } else {
        {
            address: {socket_address: {address: "0.0.0.0", port_value: $port}}
            filter_chains: [{filters: [{
                name: tcp_proxy
                typed_config: {
                    "@type": "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy"
                    stat_prefix: node
                    cluster: node
                    access_log: $access_log
                }
            }]}]
        }
    }

    let transport_socket = if $proxy_protocol and $protocol == "tcp" {
        {transport_socket: {
            name: proxy_protocol
            typed_config: {
                "@type": "type.googleapis.com/envoy.extensions.transport_sockets.proxy_protocol.v3.ProxyProtocolUpstreamTransport"
                config: {version: V2}
                transport_socket: {
                    name: raw
                    typed_config: {"@type": "type.googleapis.com/envoy.extensions.transport_sockets.raw_buffer.v3.RawBuffer"}
                }
            }
        }}
    } else { {} }

    # The admin page can also change settings, so it's only on the container's own loopback address.
    # power-profile.nu reads its statistics from there.
    let admin = {address: {socket_address: {address: "127.0.0.1", port_value: 9901}}}

    {admin: $admin, static_resources: {
        listeners: [({name: nodeport} | merge $listener)]
        clusters: [({
            name: node
            # Looked up again regularly, as the node's address can change when the cluster restarts.
            # NodePorts only listen on its IPv4 address.
            type: STRICT_DNS
            dns_lookup_family: V4_ONLY
            connect_timeout: "5s"
            load_assignment: {
                cluster_name: node
                endpoints: [{lb_endpoints: [{endpoint: {address: {socket_address: {address: $target_node, port_value: $port}}}}]}]
            }
        } | merge $transport_socket)]
    }}
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

def remove-forwarder [c: record] {
    log info $"Removing stale forwarder: ($c.name) \(state: ($c.state)\)"
    attempt $"remove ($c.name)" { podman rm -f $c.name } | ignore
}

# Restart a stopped forwarder; if that fails, remove it so it gets recreated.
def restart-forwarder [c: record] {
    log info $"Starting stopped forwarder: ($c.name) \(was: ($c.state)\)"
    let res = (do { podman start $c.name } | complete)
    if $res.exit_code == 0 {
        log info $"Restarted ($c.name) successfully"
    } else {
        log warning $"Failed to start ($c.name) \(($res.stderr | str trim)\); removing so it can be recreated"
        do { podman rm -f $c.name } | complete | ignore
    }
}

def create-forwarder [item: record, target_node: string] {
    let port = $item.node_port
    let proto = $item.protocol

    log info $"Creating forwarder: ($item.name) \(($item.host_port)/($proto) -> ($target_node):($port)\)"

    let res = (attempt $"create ($item.name)" {
        (podman run -d --name $item.name --network $PODMAN_NETWORK -p $"($item.host_port):($port)/($proto)"
            --label $"($CONFIG_LABEL)=($item.config)"
            $ENVOY_IMAGE --concurrency 1 --log-level warn --config-yaml $item.envoy)
    })
    if $res.exit_code == 0 {
        log info $"Started ($item.name) successfully"
    }
}

# ---------------------------------------------------------------------------
# Reconciliation
# ---------------------------------------------------------------------------

# Make the set of podman forwarders match the NodePort services in the cluster.
def reconcile [trigger: string] {
    log info $"Running reconciliation \(trigger: ($trigger)\)"

    let target_node = (get-target-node)
    if $target_node == null {
        log error "Cannot resolve target node; exiting so systemd can restart"
        exit 1
    }

    let desired = (get-desired-forwarders $target_node)
    if $desired == null {
        log error "kubectl service query failed; exiting so systemd can restart"
        exit 1
    }

    let existing = (get-existing-forwarders)
    let wanted = ($desired | each { |d| [$d.name $d.config] })

    # No longer wanted, or running with other settings
    let stale = ($existing | where { |c| [$c.name $c.config] not-in $wanted })
    let stopped = ($existing | where { |c| [$c.name $c.config] in $wanted and $c.state != "running" })

    log info $"Target node: ($target_node) | existing: ($existing | length), desired: ($desired | length), stopped: ($stopped | length), stale: ($stale | length)"

    $stale | each { |c| remove-forwarder $c } | ignore
    $stopped | each { |c| restart-forwarder $c } | ignore

    # Re-list so forwarders removed after a failed restart get recreated too.
    let current_names = (get-existing-forwarders | get name)
    $desired
    | where { |item| $item.name not-in $current_names }
    | each { |item| create-forwarder $item $target_node }
    | ignore
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

log info "Starting kind-nodeport-sync watcher"
reconcile "startup"

# The API server closes watches every 30-60 minutes, so reopen it here rather than exiting.
# Reconcile after each reopen to remove forwarders whose service went away while it was closed.
loop {
    log info "Watching Kubernetes services across all namespaces..."
    try {
        # --watch lists the current services first and carries on from there, so none can be missed in between
        kubectl get svc -A --field-selector spec.type=NodePort --watch -o name
        | lines
        | each { |event|
            log info $"Watch event received: ($event)"
            reconcile $event
        }
        | ignore
    } catch { |e|
        log warning $"kubectl watch failed: ($e.msg)"
    }
    sleep 2sec
    reconcile "watch reopened"
}
