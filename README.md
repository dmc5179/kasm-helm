# Kasm Workspaces on Kubernetes

![Version: 1.1200.0-develop](https://img.shields.io/badge/Version-1.1200.0--develop-informational?style=flat-square) ![AppVersion: develop](https://img.shields.io/badge/AppVersion-develop-informational?style=flat-square) ![Type: Application](https://img.shields.io/badge/Type-application-informational?style=flat-square)

Kasm Workspaces core services can be deployed to Kubernetes using the [open-source Kasm Helm chart](https://github.com/kasmtech/kasm-helm), which will be Generally Available as of Kasm version 1.19.0 (the developer preview is available using chart version 1.1200.0-develop).

## Live Demo

Try Kasm Workspaces in your browser: [kasm.com](https://kasm.com/solutions/platform)

## Get Started

[Kasm Workspaces Community Edition](https://kasm.com/community-edition) is free for personal and small-team use. The chart works with both Community and commercial editions.

## About This Chart

Kasm Workspaces is a container streaming platform that delivers browsers, desktops, and applications as disposable, isolated sessions in any modern browser. This chart deploys the Kasm **core control-plane services** — `api`, `manager`, `guac`, `rdp-gateway`, and `rdp-https-gateway` — into a Kubernetes cluster, along with an optional bundled PostgreSQL database and a built-in observability stack (an OpenTelemetry Collector plus a bundled ClickHouse store) that powers logs, traces, metrics, and the Admin UI's reporting views.

A few things to know up front:

- **Sessions do not run in the cluster.** Containerized desktop, browser, and app sessions are hosted on external Docker Agent servers that you provision separately (statically or via auto scaling).
- **RDP target hosts are external.** RDP sessions are routed by the in-cluster gateways to Windows or Linux hosts running outside the cluster.
- **Ingress fronts the deployment.** Browser and HTTPS-based client traffic enters through your Ingress controller, typically backed by a cloud load balancer.
- **Observability is on by default.** The chart deploys an OpenTelemetry Collector (a per-zone forwarder plus a single cluster-wide gateway) and a ClickHouse StatefulSet; see [charts/kasm-helm/docs/observability.md](charts/kasm-helm/docs/observability.md) for what gets deployed, sizing guidance, and how to opt out (`observability.enabled: false`).

## Prerequisites

- **Kubernetes 1.24+**
- **Helm 3.18.x+** ([install Helm](https://helm.sh/docs/intro/install/))
- `kubectl` configured against your target cluster
- A **default StorageClass** (or explicit `storageClassName` in your values) for the built-in PostgreSQL PVC — not required if you point the chart at an external database
- A **domain name** you control, used as the `publicAddr` for Kasm
- A **TLS certificate** (or cert-manager installed in the cluster)

## Quick Start

Create a minimal `my-values.yaml`:

```yaml
publicAddr: kasm.example.com
certificate:
  secretName: my-tls-secret
```

Install from the OCI registry (recommended):

```bash
helm install kasm oci://registry-1.docker.io/kasmweb/kasm-helm \
  --version 1.1200.0-develop \
  --namespace kasm --create-namespace \
  -f my-values.yaml
```

Or from the classic Helm repository:

```bash
helm repo add kasmweb https://helm.kasm.com
helm repo update
helm install kasm kasmweb/kasm-helm \
  --version 1.1200.0-develop \
  --namespace kasm --create-namespace \
  -f my-values.yaml
```

After the pods are healthy, retrieve generated credentials and post-install notes:

```bash
helm get notes kasm -n kasm
```

For step-by-step instructions — including TLS, DNS, secret pre-seeding, and verification — see the Documentation section below.

For OpenShift Container Platform installation, Route, trust, NetworkPolicy, and troubleshooting guidance, see the [OpenShift section in the chart README](charts/kasm-helm/README.md#openshift).

## Configuration

The chart is configured through `values.yaml`. Two values are required to install — `publicAddr` (the public DNS name for the deployment) and `certificate.secretName` (the TLS secret to terminate ingress with) — both shown in the Quick Start above.

For the full values reference (cert-manager, external database, ingress, per-component overrides, multi-zone topology, and more), see the chart documentation in the [Helm chart repository](https://github.com/kasmtech/kasm-helm). The repo also includes example manifests for pre-seeding secrets and managing database backups.

### DB preseed

The chart can seed Kasm's database at initialization time — users, groups, images, autoscale providers, SSO connectors, and more — declared as Helm values rather than post-install API calls. See [charts/kasm-helm/docs/preseed.md](charts/kasm-helm/docs/preseed.md) for the full preseed reference, including:

- [Default user accounts and group permissions](charts/kasm-helm/docs/default-users.md) (`defaultUsers: true`)
- [Default API credentials and permissions](charts/kasm-helm/docs/default-api-users.md) (`defaultApiUsers: true`)

## Versioning

Chart versions track Kasm Workspaces versions. The middle component of the chart version corresponds to the Kasm release — for example, chart **1.1181.0** matches Kasm Workspaces **1.18.1**. This branch (`1.1200.0-develop` / app `develop`) is the developer preview for the upcoming **1.20** release.

| Branch | Purpose |
| --- | --- |
| `release/<version>` | Stable chart for a specific Kasm Workspaces release |
| `develop` | Developer previews — no guaranteed migration path; not for production |

Always use the chart version that matches the Kasm Workspaces version you are deploying.

## Runtime testing

The runtime harness has separate paths for local UID simulation and a real OpenShift cluster:

```bash
# Requires Docker and creates/uses the repository's kind cluster.
make e2e-arbitrary-uid

# Requires oc, helm, curl, jq, openssl, and a current KUBECONFIG for OpenShift.
make e2e-openshift E2E_NAMESPACE=kasm-e2e
```

`e2e-arbitrary-uid` installs `tests/values/e2e-openshift-uid.yaml` on kind. The chart keeps its
OpenShift rendering path while a testing-only value adds the high UID, GID 0, and namespace-range
fsGroup that restricted-v2 would inject. The test checks every release pod and container, pod
readiness, and the HTTPS login page. Failure diagnostics, including current and previous container
logs, are written beneath `tests/e2e/artifacts` by default.

`e2e-openshift` uses the cluster selected by `KUBECONFIG`. It creates a fresh project, runs the full,
trusted-CA, and NetworkPolicy scenarios in turn, and writes a summary plus per-check artifacts under
`artifacts/e2e-openshift`. Existing projects are never reused. The project is removed on exit; set
`KEEP_NAMESPACE=1` to retain it. Set `OCP_APPS_DOMAIN` to override the domain discovered from
`ingresses.config/cluster`. The optional `E2E_WS_HOLD_SECONDS` probe is disabled by default. It sends
a generic unauthenticated WebSocket upgrade to the proxy's static websockify path; because a real
Kasm session ID and authentication are not available to this harness, a non-101 response is reported
as a limitation/failure rather than proving long-session behavior.

On remote hosts, run either long test in a named detached tmux session so an SSH disconnect does not
terminate it. For example:

```bash
tmux new-session -d -s kasm-e2e-openshift \
  "cd /path/to/kasm-helm && make e2e-openshift 2>&1 | tee /tmp/kasm-e2e-openshift.log"
```

## Resources

- [Kasm Workspaces website](https://kasm.com/)
- [Kasm documentation](https://docs.kasm.com/) — installation, upgrade, configuration, multi-region, VM-to-Kubernetes migration, and troubleshooting
- [Helm chart repository](https://github.com/kasmtech/kasm-helm) — chart source, values reference, and examples
- [Kasm on GitHub](https://github.com/kasmtech) — KasmVNC and the open-source workspace image library
- [Helm chart issues and discussion](https://github.com/kasmtech/kasm-helm/issues)

## License

This chart is published by Kasm Technologies. Kasm Workspaces itself is licensed separately — see [kasm.com](https://kasm.com/) for license terms.
