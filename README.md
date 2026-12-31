# veranda

My home server: a rootless [kind](https://kind.sigs.k8s.io/) cluster on an immutable desktop.

Nothing here needs root or changes the operating system: the cluster is a pair of rootless Podman containers, run by systemd user units.

## What's running

| | |
| --- | --- |
| [Jellyfin](https://jellyfin.org/) | Films and TV, transcoded on the GPU |
| Game Server(s) | Various Game server(s) over UDP |
| [tinyauth](https://tinyauth.app/) | Sign-in for everything that needs it |
| [Headlamp](https://headlamp.dev/) | Read-only view of the cluster |
| [VictoriaLogs](https://docs.victoriametrics.com/victorialogs/) | Logs from every pod |
| [Envoy Gateway](https://gateway.envoyproxy.io/), [cert-manager](https://cert-manager.io/) | HTTPS |

## The interesting parts

```mermaid
flowchart LR
  visitor([Visitor]) -->|HTTPS| fw
  player([Player]) -->|UDP| fw
  subgraph PC
    fw[Envoy forwarders]
    power[Power profile]
    subgraph kind [kind cluster]
      gw[Envoy Gateway] --> apps[Apps ...]
      gw -.->|signed in?| auth[tinyauth]
      game["Game server (UDP)"]
    end
    fw -->|PROXY protocol| gw
    fw --> game
    fw -.->|who is playing?| power
  end
```

- **Ports open themselves.** kind can only map ports when a cluster is created. [`nodeport-sync.nu`](scripts/nodeport-sync.nu) watches for NodePort Services and runs a small Envoy container for each port, TCP or UDP. Web traffic carries the visitor's real address through to the logs, which rootless containers usually lose.
- **The PC speeds up for players.** [`power-profile.nu`](scripts/power-profile.nu) reads the forwarders' statistics and switches the power profile while a Service is busy. The game server asks for full speed once two people are playing.
- **Game updates wait for everyone to leave.** [`steam-auto-update`](charts/steam-auto-update) restarts a server for a new Steam release only after it has been empty for a while and the world has been saved.
- **One chart puts an app online.** [`exposed-app`](charts/exposed-app) gives a Service an address, a certificate and a sign-in page:

  ```yaml
  - name: headlamp
    service: {name: headlamp, port: 80}
  ```

- **Backups cover what git can't.** [`backup.nu`](scripts/backup.nu) saves certificates and any volume labelled for backup every day, and can restore them.
- **Updates arrive as pull requests.** [Renovate](renovate.json) proposes new versions, and small ones merge by themselves once they are a few days old and [everything still renders](.github/workflows/check.yaml).

Services and volumes opt in to these with annotations and labels, described at the top of each script.

## Layout

| Path | Purpose |
| --- | --- |
| `setup.nu` | Writes the cluster config and systemd units |
| `settings.example.yaml` | Every private value the setup needs |
| `scripts/` | What the systemd units run |
| `platform/` | Gateway, certificates, sign-in, logs and DNS |
| `apps/` | What runs on it |
| `charts/` | Charts written for this repo |

## Setting it up

This is built for one PC, so expect to change things. It needs Podman, systemd and [mise](https://mise.jdx.dev/), a domain in Route 53, and a router that forwards TCP 80 to port 30080, TCP 443 to 30443 and UDP 30777 to 30777.

```sh
mise trust && mise install
helmfile init                                # installs the Helm plugins helmfile needs
cp settings.example.yaml settings.yaml       # git-ignored; then fill it in
chmod 600 settings.yaml
./setup.nu                                   # starts nothing; prints the commands that do
helmfile apply                               # once the cluster is running
```

`setup.nu` changes Podman's port forwarder, so run it the first time with no containers running.
