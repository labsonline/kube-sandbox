# kubebox

kubebox is a template (a treasure map) for multi-cluster Kubernetes with KCM (k0rdent-enterprise 1.4.1): one
management cluster that delivers templates and services, and separate child clusters that each play a role.
The service values follow the samples of [anselmes/charts](https://github.com/anselmes/charts/tree/main/hack/samples).

## Table of contents

- [Features](#features)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
- [Usage](#usage)
- [Development](#development)
- [License](#license)

## Features

### Cluster roles

Every cluster in the table is a separate cluster. A service reaches a child cluster when the cluster carries the
matching label, `app.kubernetes.io/<name>: enabled`. The `core` services reach every child cluster.

| Cluster   | Runs on                     | Purpose                    | Labels                                                                                                |
| --------- | --------------------------- | -------------------------- | ----------------------------------------------------------------------------------------------------- |
| kcm       | existing cluster            | Management only            | none                                                                                                  |
| harbor    | bare metal or KubeVirt VM   | Shared services            | `ca-issuer`, `gateway`, `harbor`, `registry`, `temporal`; optional `minio`, `clickstack`, `codecloud` |
| carrier   | bare metal with KubeVirt    | Hypervisor, object storage | `ca-issuer`, `gateway`, `secret`, `minio`, `carrier`                                                  |
| cruiser   | KubeVirt VM                 | Workloads                  | `secret`, `cruiser`                                                                                   |
| codecloud | a cruiser cluster or harbor | Development platform       | `ca-issuer`, `gateway`, `secret`, `codecloud` (on harbor: only `codecloud`)                           |

`dns`, `monitoring`, `netbird`, `netbird-peer`, `netbird-proxy` and `cloudflare` are opt-in on any cluster.

> [!IMPORTANT]
> Do not label harbor with `secret`. The `harbor` services already create the `external-secrets-store-vault`
> store that the `secret` label creates for other clusters.

### Services

| Label           | Manifest                                                                    | Delivers                                                                                 |
| --------------- | --------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| (all)           | [core.yaml](deployment/service/core.yaml)                                   | cert-manager, trust-manager, External Secrets, generators, data operators               |
| `ca-issuer`     | [profile/issuer.yaml](deployment/service/profile/issuer.yaml)               | Cluster CA and trust bundle                                                              |
| `gateway`       | [profile/gateway.yaml](deployment/service/profile/gateway.yaml)             | `default-gateway`, listeners, HTTPS redirect                                             |
| `dns`           | [profile/dns.yaml](deployment/service/profile/dns.yaml)                     | external-dns with RFC 2136                                                               |
| `secret`        | [profile/secret.yaml](deployment/service/profile/secret.yaml)               | Vault `ClusterSecretStore` with AppRole                                                  |
| `monitoring`    | [profile/monitoring.yaml](deployment/service/profile/monitoring.yaml)       | Node and cluster telemetry agents                                                        |
| `minio`         | [profile/minio.yaml](deployment/service/profile/minio.yaml)                 | MinIO AIStor, KES, buckets and users                                                     |
| `registry`      | [profile/registry.yaml](deployment/service/profile/registry.yaml)           | MSR container registry                                                                   |
| `temporal`      | [profile/temporal.yaml](deployment/service/profile/temporal.yaml)           | Temporal server and Web UI                                                               |
| `harbor`        | [stack/harbor.yaml](deployment/service/stack/harbor.yaml)                   | Keycloak, SSO clients, Vault (OpenBao), NetBox                                           |
| `codecloud`     | [stack/codecloud.yaml](deployment/service/stack/codecloud.yaml)             | Coder, Gitea and runner, SonarQube                                                       |
| `clickstack`    | [stack/clickstack.yaml](deployment/service/stack/clickstack.yaml)           | ClickHouse operator and ClickStack                                                       |
| `carrier`       | [stack/carrier.yaml](deployment/service/stack/carrier.yaml)                 | KubeVirt and the Temporal proxy; test VM commented out                                   |
| `cruiser`       | [stack/cruiser.yaml](deployment/service/stack/cruiser.yaml)                 | Temporal worker operator and connection; sample worker commented out                     |
| `netbird`       | [stack/netbird/netbird.yaml](deployment/service/stack/netbird/netbird.yaml) | NetBird operator                                                                         |
| `netbird-peer`  | [stack/netbird/peer.yaml](deployment/service/stack/netbird/peer.yaml)       | NetBird routing peer                                                                     |
| `netbird-proxy` | [stack/netbird/proxy.yaml](deployment/service/stack/netbird/proxy.yaml)     | NetBird cluster proxy                                                                    |
| `cloudflare`    | [stack/cloudflare.yaml](deployment/service/stack/cloudflare.yaml)           | Cloudflare tunnel gateway `public-gateway`, ACME issuer, DNS                             |

The management cluster has its own set in [deployment/kcm/mgmt](deployment/kcm/mgmt).

## Prerequisites

- A management cluster (Kubernetes 1.32 or later) with admin access, built outside this repository. Its API
  server must allow NodePorts 80 and 443 (`--service-node-port-range=1-32767`).
- [kubectl](https://kubernetes.io/docs/tasks/tools/), [Helm](https://helm.sh/), `make`, `envsubst` and the
  [OpenBao CLI](https://openbao.org/docs/install/) (`bao`). [kind](https://kind.sigs.k8s.io/) for the adopted example.
- Network access to `registry.mirantis.com` and `ghcr.io`.
- A DNS domain. A child cluster serves `<service>.<cluster name>.<domain>`; kcm serves `console.<domain>`.
- For `harbor`: a NetHSM 5.0 or later holding the RSA key `bao-root-rsa`, labelled `bao-root-rsa`.
- For `minio`: an AIStor license.
- For `carrier`: hardware virtualization, and a LoadBalancer implementation for KubeVirt control planes.

## Installation

Copy [example.env](example.env) to `.env`, fill it in and load it. `.env` is ignored by git.

```shell
cp example.env .env
source .env
```

### 1. Install KCM

```shell
helm install kcm oci://registry.mirantis.com/k0rdent-enterprise/charts/k0rdent-enterprise \
  --version 1.4.1 --namespace kcm-system --create-namespace \
  --values deployment/kcm/values.yaml

kubectl apply -f deployment/cluster/namespace.yaml
kubectl apply -f deployment/kcm/repository.yaml -f deployment/kcm/release.yaml
kubectl apply -f deployment/kcm/management.yaml -f deployment/kcm/accessmanagement.yaml
kubectl wait management/kcm --for=condition=Ready --timeout=900s
```

The KCM UI stays pending until step 3 creates its password.

### 2. Install the templates

`make templates` installs a `ServiceTemplate` through [kgst](https://github.com/labsonline) for every
`chart:version` line of [config/service-templates.txt](config/service-templates.txt). Dots become dashes in
template names (`gwapi:1.0.10` is `gwapi-1-0-10`). The chains control which templates the `clusters`
namespace may use.

```shell
make templates
kubectl apply -f deployment/template/service
kubectl apply -f deployment/template/cluster/adopted.yaml \
  -f deployment/template/cluster/kubevirt.yaml \
  -f deployment/template/cluster/remote.yaml

kubectl get servicetemplate,clustertemplate -n kcm-system
```

### 3. Configure the management cluster

```shell
kubectl annotate sveltoscluster mgmt -n mgmt "domain=${DOMAIN}"
kubectl apply -f deployment/kcm/mgmt
```

This creates the CA, the gateway, the console route, the UI password and monitoring. The CA is published to
the `clusters` namespace as `root-ca`. [edns.yaml](deployment/kcm/mgmt/edns.yaml) is commented out; kcm does
not depend on any Vault.

### 4. Register the services

Selectors decide what each cluster receives, so every `MultiClusterService` can be applied at once:

```shell
kubectl apply -R -f deployment/service
```

## Usage

### Create a child cluster

Every cluster object lives in the `clusters` namespace. Each manifest starts with the Secret to create first.

| Manifest                                            | Template                        | Cluster                                   |
| --------------------------------------------------- | ------------------------------- | ----------------------------------------- |
| [adopted.yaml](deployment/cluster/adopted.yaml)     | `adopted-cluster-1-0-2`         | Existing cluster, for example kind        |
| [remote.yaml](deployment/cluster/remote.yaml)       | `remote-cluster-1-0-30`         | Existing machines over SSH                |
| [kubevirt.yaml](deployment/cluster/kubevirt.yaml)   | `kubevirt-standalone-cp-1-0-12` | A `cruiser` in VMs on `carrier`           |
| [maas/mscp.yaml](deployment/cluster/maas/mscp.yaml) | `maas-standalone-cp-0-1-4`      | MaaS, standalone control plane (disabled) |
| [maas/mhcp.yaml](deployment/cluster/maas/mhcp.yaml) | `maas-hosted-cp-0-1-4`          | MaaS, hosted control plane (disabled)     |

```shell
envsubst < deployment/cluster/remote.yaml | kubectl apply -f -
kubectl -n clusters get clusterdeployment
kubectl -n clusters get secret remote-kubeconfig -o jsonpath='{.data.value}' | base64 -d > remote.kubeconfig
```

Envoy Gateway is not a `MultiClusterService`: each example installs it from `spec.serviceSpec`, so copy that
entry into any `ClusterDeployment` you write.

The examples are generic. To give a cluster a role, set the labels of [Cluster roles](#cluster-roles) in
`spec.config.clusterLabels` and the annotations below in `spec.config.clusterAnnotations`.

> [!NOTE]
> MaaS is disabled. To enable it, uncomment the provider in
> [management.yaml](deployment/kcm/management.yaml) and the `maas` chain in
> [accessmanagement.yaml](deployment/kcm/accessmanagement.yaml), then apply
> `deployment/template/provider`, `deployment/template/cluster` and
> [maas/userdata.yaml](deployment/cluster/maas/userdata.yaml).

### Cluster metadata

Service values are Sveltos templates that read the annotations of the cluster. Annotations never hold secrets.

| Annotation                                      | Set on                          | Default                                |
| ----------------------------------------------- | ------------------------------- | -------------------------------------- |
| `domain`                                        | every cluster                   | required                               |
| `public-domain`                                 | `cloudflare`                    | `<name>.<domain>`                      |
| `nameserver`                                    | `dns`                           | required                               |
| `iam-url`                                       | consumers of Keycloak           | `https://iam.<own domain>`             |
| `vault-url`                                     | every cluster except harbor     | in-cluster Vault; required by `secret` |
| `vault-approle-id`                              | `secret`                        | required                               |
| `s3-url`                                        | consumers of MinIO              | `https://s3.<own domain>`              |
| `otlp-endpoint`                                 | `monitoring`                    | `otlp.<own domain>:443`                |
| `temporal-grpc-host`                            | `carrier`, `cruiser`            | `temporal-grpc.<own domain>`           |
| `minio-domain`                                  | harbor, for a remote MinIO      | own domain                             |
| `codecloud-domain`                              | harbor, for a remote codecloud  | own domain                             |
| `temporal-proxy-host`                           | harbor, for a remote proxy      | `temporal-proxy.<own domain>`          |
| `peer-ca`                                       | callers of a private CA         | `"false"`                              |
| `minio-kes-approle-id`                          | `minio` apart from harbor       | required there                         |
| `minio-site-name`, `minio-site-region`          | `minio`                         | cluster name, `us-east-1`              |
| `keycloak-realm`, `keycloak-realm-display-name` | harbor and consumers            | `kubebox`, `Kubebox`                   |
| `cloudflare-account-id`, `cloudflare-tunnel-id` | `cloudflare`                    | required                               |
| `cloudflare-zone`                               | `cloudflare`                    | `public-domain`                        |
| `netbird-cluster-name`                          | `netbird-peer`, `netbird-proxy` | cluster name                           |

With harbor at `harbor.example.org` and MinIO on `carrier`, harbor needs
`s3-url: https://s3.carrier.example.org`, `minio-domain: carrier.example.org`,
`temporal-proxy-host: temporal-proxy.carrier.example.org` and `peer-ca: "true"`. `carrier` needs `iam-url`,
`vault-url`, `vault-approle-id`, `minio-kes-approle-id`, `temporal-grpc-host` and `peer-ca: "true"`.

### Apply order

`MultiClusterService.dependsOn` only orders releases on one cluster. Across clusters, releases retry until the
data exists, so bring clusters up in this order:

1. `harbor`: Keycloak, Vault and the SSO client secrets, then Temporal and its certificates.
2. The Vault roles of [Prepare Vault](#prepare-vault).
3. `carrier` with `minio`: buckets and users, whose passwords are pushed to Vault.
4. Consumers: `registry`, `codecloud`, `cruiser`.

| Credential                                         | Provider   | Consumers                                    |
| -------------------------------------------------- | ---------- | -------------------------------------------- |
| `secret/oidc/<app>` (SSO client secrets)           | `harbor`   | `minio`, `codecloud`, `registry`, `temporal` |
| `secret/s3/<app>` (bucket user passwords)          | `minio`    | `registry`, `temporal`, `codecloud`          |
| `secret/temporal/certs/<name>` (mTLS certificates) | `temporal` | `carrier`, `cruiser`                         |

### Trust a private CA

A cluster that calls another one over HTTPS or mTLS needs the other cluster's CA. Skip this with publicly
trusted certificates. Export the CA of the server and create `peer-ca` on the caller (concatenate several
certificates into one `ca.crt`), then set `peer-ca: "true"` on the caller.

```shell
kubectl --kubeconfig harbor.kubeconfig -n cert-manager get secret ca-issuer-tls \
  -o jsonpath='{.data.ca\.crt}' | base64 -d > ca.crt
kubectl --kubeconfig carrier.kubeconfig -n cert-manager create secret generic peer-ca --from-file=ca.crt
```

### Prepare harbor

Vault unseals with the NetHSM. Create its configuration and passphrase before the services reconcile. The
namespace may not exist yet.

```shell
cat > p11nethsm.conf <<EOF
slots:
  - label: NetHSM
    description: NetHSM
    operator:
      username: "<operator user>"
    instances:
      - url: "https://<nethsm host:port>/api/v1"
EOF

kubectl create namespace ucp
kubectl -n ucp create configmap p11nethsm --from-file=p11nethsm.conf
read -rs NETHSM_PASSPHRASE
kubectl -n ucp create secret generic nethsm-operator --from-literal=passphrase="${NETHSM_PASSPHRASE}"
rm p11nethsm.conf
```

Passwords are generated in the cluster:

```shell
kubectl -n ucp get secret vault-initial-admin-password -o jsonpath='{.data.password}' | base64 -d
kubectl -n iam get secret keycloak-admin-password -o jsonpath='{.data.password}' | base64 -d
```

MinIO reads its policies from a `policy` claim that the `KeycloakOIDCClient` resource cannot declare. Add the
mapper once by hand: see "MinIO policy mapping" in the
[samples README](https://github.com/anselmes/charts/blob/main/hack/samples/README.md).

### Prepare Vault

```shell
export BAO_ADDR="https://vault.harbor.${DOMAIN}"
export BAO_CACERT=ca.crt # harbor's CA, see "Trust a private CA"
bao login -method=userpass username=admin
```

Other clusters log in with the `external-secrets` AppRole. Put its role ID in `vault-approle-id`, and its
secret ID in a Secret on each cluster labelled `secret`:

```shell
bao read auth/approle/role/external-secrets/role-id
bao write -f -field=secret_id auth/approle/role/external-secrets/secret-id

kubectl --kubeconfig cruiser.kubeconfig create namespace sre
kubectl --kubeconfig cruiser.kubeconfig -n sre create secret generic external-secrets-vault-credential \
  --from-literal=secret-id="${VAULT_KCM_SECRET_ID}"
```

KES, which encrypts MinIO, needs its own policy:

```shell
bao policy write minio-kes - <<EOF
path "secret/data/minio/kes/*" { capabilities = ["create","read","update","delete","list"] }
path "secret/metadata/minio/kes/*" { capabilities = ["create","read","update","delete","list"] }
EOF
```

With MinIO on harbor, bind the policy to the KES service account:

```shell
bao write auth/kubernetes/role/minio-kes bound_service_account_names=minio-sa \
  bound_service_account_namespaces=minio policies=minio-kes ttl=1h
```

With MinIO on another cluster, use an AppRole, put its role ID in `minio-kes-approle-id` and create the Secret:

```shell
bao write auth/approle/role/minio-kes token_policies=minio-kes token_ttl=1h
bao read auth/approle/role/minio-kes/role-id

kubectl --kubeconfig carrier.kubeconfig create namespace minio
kubectl --kubeconfig carrier.kubeconfig -n minio create secret generic minio-kes-approle \
  --from-literal=secret-id="$(bao write -f -field=secret_id auth/approle/role/minio-kes/secret-id)"
```

### Store the external secrets

Add only the entries of the services you use.

| Vault path (property)                    | Used by        | Content                                        |
| ---------------------------------------- | -------------- | ---------------------------------------------- |
| `secret/minio/license` (`key`)           | `minio`        | AIStor license                                 |
| `secret/gitea/gpg` (`key`)               | `codecloud`    | Passphrase-less GPG private key, ASCII armored |
| `secret/sonarqube/saml` (`certificate`)  | `codecloud`    | Keycloak realm certificate without PEM markers |
| `secret/netbird/api` (`token`)           | `netbird`      | NetBird API token                              |
| `secret/netbird/setup/<cluster>` (`key`) | `netbird-peer` | NetBird setup key                              |
| `secret/cloudflare/api` (`token`)        | `cloudflare`   | Cloudflare API token                           |
| `secret/cloudflare/tunnel` (`token`)     | `cloudflare`   | Cloudflare tunnel token                        |

```shell
bao kv put secret/minio/license key=@minio.license
```

A cluster needs the Vault store (`secret` or `harbor`) to read them. The `dns` service also needs the TSIG key
of your name server:

```shell
kubectl -n kube-system create secret generic tsig-secret --from-literal=secret="<tsig key>"
```

### Run KubeVirt without `/dev/kvm`

Software emulation is slow and for testing only. Add this under `kubevirt:` in
[stack/carrier.yaml](deployment/service/stack/carrier.yaml):

```yaml
annotations:
  kubevirt.kubevirt.io/jsonpatch: '[{"op":"add","path":"/spec/configuration/developerConfiguration/useEmulation","value":true}]'
```

### Clean up

> [!CAUTION]
> Deleting a `ClusterDeployment` deprovisions its machines and destroys their data.

```shell
kubectl delete clusterdeployment --all -n clusters
kubectl wait --for=delete clusterdeployment --all -n clusters --timeout=1800s
kubectl delete -R -f deployment/service
kubectl delete -f deployment/kcm/mgmt
kubectl delete -f deployment/template/service
make uninstall-templates
helm uninstall kcm -n kcm-system
```

### Troubleshooting

- `Management/kcm` is not ready: check `kubectl -n kcm-system logs deploy/kcm-controller-manager`.
- A service is not delivered: compare the cluster labels with the selector, then check
  `kubectl get multiclusterservice` and `kubectl get clustersummary -A`.
- A template error such as `map has no entry for key "domain"`: a required annotation is missing.
- A release retries on a missing secret: the provider cluster has not pushed it yet, or the store is not
  `Valid` (`kubectl get clustersecretstore`, `kubectl get externalsecret -A`).
- TLS errors between clusters: see [Trust a private CA](#trust-a-private-ca).
- Vault was initialized before the AppRole stanza existed: enable `approle` and create the
  `external-secrets` role by hand; self-initialization runs only once.

## Development

Keep [config/service-templates.txt](config/service-templates.txt), the chains in
[deployment/template/service](deployment/template/service) and the `template:` fields of the services in step.
`make help` lists the repository tasks. Validate manifests with `kubectl apply --dry-run=server` before
applying them. Commits follow the conventional format and must be signed.

| Document                                           | Description                                                       |
| -------------------------------------------------- | ----------------------------------------------------------------- |
| [docs/aws.md](docs/aws.md)                         | Preparing AWS credentials for the Cluster API AWS provider        |
| [docs/cilium.md](docs/cilium.md)                   | Kubernetes zero-trust networking with Cilium                      |
| [docs/gatekeeper.md](docs/gatekeeper.md)           | Gatekeeper and Cilium: admission control plus network enforcement |
| [docs/kubernetes.md](docs/kubernetes.md)           | Restricting `kubectl debug node` and host access                  |
| [.devcontainer/README.md](.devcontainer/README.md) | Development container environment for working with K0rdent        |

## License

Copyright (c) 2025 Schubert Anselme <schubert@anselm.es>

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program. If not, see <https://www.gnu.org/licenses/>.
