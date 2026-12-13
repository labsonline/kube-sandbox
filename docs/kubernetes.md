# Restricting `kubectl debug node/…` and host chroot access on Kubernetes (1.31–1.35+), including against admin-kubeconfig holders

**Bottom line:** `kubectl debug node/<node> --profile=sysadmin -- chroot /host` is a documented, supported way to get root on a node through the Kubernetes API. Against anyone holding a `system:masters` kubeconfig, which is what `k0s kubeconfig admin` and most bootstrap kubeconfigs give you, no API-side control holds up on its own. Everything an admin can create, they can also delete. The one exception is admission policy loaded from disk on the API server: manifest-based admission control, KEP-5793. It arrived as alpha in 1.36 (Kubernetes blog, 4 May 2026, "Admission Policies That Can't Be Deleted"). It graduated to beta, on by default, in the v1.37 release of 26 August 2026. The only robust approach is to remove standing `system:masters` credentials, then layer admission policy, reconciliation and detection on top.

## TL;DR

- **What it is:** a node debug pod is a normal Pod. kubectl builds it on the client, pins it to the node with `nodeName`, gives it host PID/network/IPC namespaces and mounts the host `/` at `/host`. With `--profile=sysadmin` the container is also `privileged: true`. From there you can reach kubelet credentials, every service-account token on the node, the containerd socket, and on control-plane nodes the CA key and etcd. That makes it a cluster-admin-equivalent escalation path. The API audit log records the pod creation and the attach, but not what is typed inside the chroot.
- **What actually stops whom:** RBAC and Pod Security Admission (PSA) stop non-admins. ValidatingAdmissionPolicy (VAP), Kyverno and Gatekeeper do run for `system:masters`, because that group bypasses authorization, not admission. But a cluster-admin can delete those policies, and API-created VAPs cannot protect themselves. Only static, on-disk admission policies (1.36+) or out-of-band reconciliation such as KCM/Sveltos drift correction raise the bar for a full admin. Node SSH, BMC consoles and `nodes/proxy` bypass admission entirely.
- **What to do:** (1) Stop distributing `k0s kubeconfig admin` and CAPI/k0rdent `*-kubeconfig` secrets; move humans to OIDC plus just-in-time access, and keep `system:masters` only as a sealed break-glass credential. (2) Ship a VAP set (or Kyverno policies) through KCM ServiceTemplates that denies host-namespace, privileged, hostPath and `nodeName`-pinned interactive pods and privileged ephemeral containers outside a hard-coded infrastructure allowlist. (3) Move those policies to on-disk manifests when you reach 1.36/1.37. (4) Log `pods`, `pods/ephemeralcontainers`, `pods/exec|attach` and admission-object changes at Request/RequestResponse, and run Falco or Tetragon for `chroot`/`nsenter`.

## Key Findings

1. **Node debugging is client-side sugar, not a server feature.** No feature gate or API-server flag disables "kubectl debug node mode", because the server only ever sees a Pod create, then `pods/attach`. Blocking it means blocking the pod shape, which also blocks a hand-written equivalent manifest.
2. **The default profile changed in kubectl 1.36, and the client version decides.** Up to and including kubectl 1.35 the default is `legacy`. From kubectl 1.36 it is `general`; CHANGELOG-1.36 (PR #135874) states "The legacy profile is planned to be removed in v1.39." Both still give host namespaces and `/host`; neither sets `privileged`. Only `sysadmin` does.\[1\]
3. **Ephemeral containers are a separate path.** They arrive as UPDATE/PATCH on the `pods/ephemeralcontainers` subresource. Webhook rules that list only `pods` never see them,\[2\] and several gatekeeper-library templates skip UPDATE operations entirely.\[3\]\[4\] A privileged ephemeral container in an existing pod that already has `hostPID` or a hostPath (CSI node plugins, Ceph OSDs, MOSK libvirt/nova-compute) is node root without any new pod.
4. **API-based VAPs cannot protect VAPs.** The API reference says "ValidatingAdmissionPolicy cannot match ValidatingAdmissionPolicy and ValidatingAdmissionPolicyBinding."\[5\]\[6\] Manifest-based admission (KEP-5793) exists to close exactly that gap.\[7\]\[8\]
5. **k0s specifics help and hurt.** By default k0s controllers run no kubelet, so `kubectl debug node/` cannot target a pure controller, which is a real isolation benefit. But per the k0s User Management docs, client certificates "are valid for one year" (`--certificate-expires-after` defaults to 8760h) and "cannot be revoked (general Kubernetes challenge)". The k0s PSA documentation example also exempts the username `admin`, which is exactly the identity you most want covered.
6. **In k0rdent the management cluster is the crown jewel.** ClusterDeployment kubeconfigs live as `<name>-kubeconfig` Secrets in `kcm-system`.\[9\]\[10\] With k0smotron hosted control planes, child-cluster control planes run as pods in the management cluster.\[11\] Node-root on a management-cluster worker can therefore mean control of every child cluster.

## Threat model

| Actor | Starting position | Path to node root | What they gain next |
|---|---|---|---|
| Stolen admin kubeconfig (laptop, CI artifact, chat paste, k0s `admin.conf` copied off a controller) | `system:masters`: no RBAC, no authorization webhook | `kubectl debug node/X --profile=sysadmin -n kube-system -- chroot /host`; or delete/relax the policy first | Every SA token on the node; kubelet client cert; containerd socket; on controller+worker nodes the CA key and etcd, i.e. persistent, unrevocable cluster ownership |
| Insider with legitimate cluster-admin | Same, plus knowledge of exemptions | Uses an exempt namespace (`kube-system`, `rook-ceph`, `openstack`), or execs into an existing privileged pod | Plausible deniability: audit shows "debugging"; keystrokes are not logged |
| Compromised CI service account | Namespaced `create pods`/`deployments`, sometimes cluster-wide | Privileged/hostPath pod in any namespace without PSA enforcement; `nodeName` pin to a chosen node | Tokens of co-located infra pods (CNI, CSI, Sveltos/KCM controllers), then cluster-admin |
| Developer with "debug" rights | `pods/ephemeralcontainers` + `pods/attach` | `kubectl debug pod/<privileged-infra-pod> --target … --profile=sysadmin` | Node root if the target pod already shares host namespaces or mounts\[12\] |
| Holder of `nodes/proxy` | RBAC on `nodes/proxy` | Kubelet API directly | Exec in any pod on the node; Kubernetes RBAC Good Practices says nodes/proxy access "bypasses audit logging and admission control" and that `get` on it "is not a read-only permission" |
| Node/BMC access (SSH, MaaS/Ironic console) | Outside Kubernetes | Direct | Everything; no Kubernetes control applies |

**What the attacker reaches from `/host`** (paths for k0s defaults; kubeadm equivalents in brackets):
- Kubelet identity and state: `/var/lib/k0s/kubelet` and the kubelet kubeconfig/certs [`/var/lib/kubelet`, `/etc/kubernetes/kubelet.conf`]. The Node authorizer and NodeRestriction limit what a stolen kubelet cert can do directly. They do not limit the next item.
- Every projected service-account token and mounted Secret of every pod on the node, under the kubelet pods directory. If any co-located pod's service account is powerful (CNI, CSI controller, Kyverno, Sveltos agent, KCM/CAPI controllers on the management cluster, MOSK operators), the attacker gets those rights through the API, where NodeRestriction no longer applies.
- The containerd socket (k0s runs its own containerd under `/run/k0s/`): start arbitrary containers outside Kubernetes admission entirely.
- On controller nodes that also run workloads (`--enable-worker`, single-node): `/var/lib/k0s/pki` (CA key, `sa.key`, `admin.conf`, etcd PKI under `/var/lib/k0s/pki/etcd/`) and etcd data. With the CA key the attacker can mint new `system:masters` certificates that outlive any credential rotation short of a CA rotation. They can also edit the API server's admission config on disk, so even static policies fall to root on a controller.
- Bootstrap material: cloud-init user-data and k0s join tokens may persist on hosts provisioned through MaaS/Metal3. SSH host and user keys; on MOSK compute nodes, libvirt and tenant VM disks and memory.

**Logging reality.** At Request level or higher, the API audit log captures the Pod create (including `command: [chroot, /host]` if passed as args), the `pods/attach` or `pods/exec` CONNECT, and the requesting identity. It does not capture an interactive session's keystrokes or output. Only runtime sensors (Falco/Tetragon/auditd on the host) or a session-recording access proxy see what happened inside.

## Details

### 1. Mechanics

**`kubectl debug node/<node>`** creates a Pod named `node-debugger-<node>-<suffix>` in the current namespace, or any namespace given with `-n`, with container name `debugger`.\[13\]\[14\] The pod is pinned via `nodeName`, bypassing the scheduler. It carries a blanket `tolerations: [{operator: Exists}]`, so taints (including control-plane taints) don't keep it off. The documentation requires "permission to create Pods and to assign those new Pods to arbitrary nodes."\[14\] There is no separate RBAC verb for `nodeName`; that is an admission concern. The pod persists after you exit and must be deleted.\[13\]\[14\]

| Profile (`--profile`) | Node-debug pod | Ephemeral container / pod copy |
|---|---|---|
| `legacy` (default ≤ kubectl 1.35; removal planned 1.39) | hostPID/hostNetwork/hostIPC, hostPath `/` → `/host`, not privileged | no special settings |
| `general` (default from kubectl 1.36) | same host namespaces + `/host`, not privileged | adds `SYS_PTRACE` |
| `baseline` | no host namespaces, no `/host` | PSS-baseline compatible |
| `restricted` | no host namespaces, no `/host` | PSS-restricted compatible |
| `netadmin` | host network, `NET_ADMIN` + `NET_RAW` | `NET_ADMIN` + `NET_RAW` |
| `sysadmin` | host namespaces + `/host` + `privileged: true` | `privileged: true` |

The docs warn that without `sysadmin`, "chroot /host may fail".\[15\] In practice, `general` and `legacy` already expose `/host` read access to everything root-readable (for example `/host/var/log/pods`, kubelet PKI), so they are not safe either.\[1\] **`--custom`** (beta since 1.31) takes a partial container spec in JSON/YAML and merges it over the profile. It can only modify container-level fields, not pod-level ones such as `hostPID` or `volumes`.\[16\] Note on KEPs: debugging profiles are part of **KEP-1441 (kubectl debug)**.\[17\] KEP-1287 is in-place Pod resize, not debugging.

**Hand-written equivalent**, which is why "block kubectl debug" must mean "block the pod shape":

```yaml
apiVersion: v1
kind: Pod
metadata: {name: anything, namespace: kube-system}
spec:
  nodeName: worker-3
  hostPID: true
  hostNetwork: true
  hostIPC: true
  tolerations: [{operator: Exists}]
  containers:
  - name: x
    image: registry.example/ubuntu:24.04
    command: ["nsenter","-t","1","-m","-u","-i","-n","-p","--","bash"]   # or: chroot /host
    stdin: true
    tty: true
    securityContext: {privileged: true}
    volumeMounts: [{name: root, mountPath: /host}]
  volumes: [{name: root, hostPath: {path: /}}]
```

`nsenter -t 1` needs only `hostPID` plus privilege; no hostPath is required. The same shape can hide inside a Deployment, DaemonSet or Job. Admission sees the resulting Pod create from the controller's service account, which is why policies should key on pod fields and namespaces rather than on the requesting user for pods.

**Ephemeral containers** (GA in 1.25): `kubectl debug -it pod/<p> --image=… --target=<c>` PATCHes `/pods/<p>/ephemeralcontainers`.\[18\] They "cannot be set on create", cannot add volumes or change pod-level host settings, but inherit the pod's namespaces and can mount the pod's existing volumes (via `--custom`).\[4\]\[19\] RBAC needed: `patch` (typically also `update`) on `pods/ephemeralcontainers`, `get` on `pods`, `create` on `pods/attach`.\[19\]\[20\]

**RBAC actually required for node debug:** `create` on `pods` in some namespace, `create` on `pods/attach` (for `-it`), `get` on `nodes` (kubectl resolves the node), and `get`/`delete` on `pods` for cleanup. `pods/exec` is the alternative interactive path into the same or an existing privileged pod. Any verb that creates pods indirectly (`deployments`, `daemonsets`, `jobs`, `cronjobs`, `statefulsets`, `replicasets`) is equivalent.

### 2. Pod Security Admission: necessary, insufficient against admins

- PSA evaluates `spec.ephemeralContainers` and the `ephemeralcontainers` subresource.\[18\] KEP-2579: "Ephemeral containers will be subject to the same policy restrictions."\[21\] `baseline` already forbids `hostPID/hostNetwork/hostIPC`, `privileged` and hostPath, so a baseline-enforced namespace rejects every dangerous node-debug profile.\[22\]
- **Limits:**
  - (a) Policy is a namespace label. Anyone who can `update`/`patch` namespaces, including every cluster-admin, can relabel to `privileged`.\[22\]
  - (b) Exemptions by username, namespace or RuntimeClass "skip all modes".\[22\]\[23\] `kube-system` is almost always exempt, and an attacker simply uses `-n kube-system`.\[24\]
  - (c) The `default` namespace inherits only the cluster default from the AdmissionConfiguration file. Without a file it is `privileged`.
  - (d) The k0s documentation's sample config exempts `usernames: ["admin"]`.\[25\] Remove that in production: it exempts the very identity `k0s kubeconfig admin` hands out (check your cert subject with `openssl x509 -noout -subject`).
- **Recommendation:** set a cluster default of `enforce: baseline`, `audit/warn: restricted` with pinned `*-version` labels via `spec.api.extraArgs.admission-control-config-file` in `k0s.yaml`. Keep namespace exemptions to the infrastructure namespaces you have actually inventoried, and no usernames.

### 3. ValidatingAdmissionPolicy: does it apply to `system:masters`?

Yes. Kubernetes docs: `system:masters` members bypass "any authorization restrictions imposed by the RBAC or Webhook mechanisms", and "admission control happens after authorization has completed."\[26\]\[27\] Nothing exempts the group from admission. Rancher's webhook documentation illustrates this: bypassing its admission webhook requires impersonating a special service account *and* `system:masters`.\[28\] Membership alone is not enough. Two caveats follow.
- An admin can `delete` the VAP or binding, and REST-created VAPs cannot match VAP/VAPB objects to protect themselves.\[6\] A VAP can match `ValidatingWebhookConfiguration`, so it can protect Kyverno/Gatekeeper webhook configurations, but not itself.
- **Manifest-based admission control (KEP-5793)** loads VAPs and webhooks from `staticManifestsDir` in the AdmissionConfiguration file. Object names must end in `.static.k8s.io`.\[29\] It is alpha in 1.36 behind the `ManifestBasedAdmissionControlConfig` gate\[30\]\[31\] and beta, enabled by default, in 1.37.\[32\] Such policies "are active from API server startup, operate independently of etcd, and can protect API-based admission resources from modification."\[33\] They are not visible via `kubectl get`.\[31\] That makes them the first control that actually holds against `system:masters`, short of root on a controller.

### 4. Kyverno and Gatekeeper

- **Kyverno** has supported ephemeral containers since v1.5.3. Its PSS policies check `spec.ephemeralContainers`, but a rule must match `Pod/ephemeralcontainers` (not just `Pod`) to see `kubectl debug` PATCHes.\[34\]\[35\] In the CEL `ValidatingPolicy` API, naming a subresource in `matchConstraints` silently disabled pod-controller autogen before 1.20 (kyverno issue #17797); write separate rules for workload controllers.\[36\]\[37\] Check the chart's `resourceFilters`/namespace exclusions: if `kube-system` is filtered, the attacker's first move (`-n kube-system`) is unpoliced. Kyverno reconciles its own webhook configurations, but an admin can delete the `kyverno` namespace or ClusterPolicies, or scale the admission controller to zero. Its webhooks then fail closed or open depending on each policy's `failurePolicy`.
- **Gatekeeper:** the Helm chart's default `validatingWebhookSubResources` includes `pods/ephemeralcontainers`, but the default `validatingWebhookFailurePolicy` is `Ignore` (fail-open).\[38\] The gatekeeper-library `K8sPSPPrivilegedContainer` iterates `ephemeralContainers` yet skips `UPDATE` (`variables.isUpdate || …`), and `kubectl debug` *is* an UPDATE.\[39\] A privileged debug container added to a running pod may therefore pass. Test this, and add a dedicated constraint without the UPDATE short-circuit. `K8sPSPHostNamespace` and `K8sPSPHostFilesystem` cover the node-debug pod at CREATE.
- **Name/label matching is weak.** `node-debugger-*` names and the `debugger` container name are kubectl conventions and trivially avoidable. Use them only as a high-signal *alert*, never as the enforcement key. Better structural signals: `spec.nodeName` set at CREATE by a non-system identity, `stdin`/`tty: true` combined with host access, and hostPath `/`.

### 5. RBAC, identities and kubelet/API-server knobs

- **Avoid `system:masters` for humans and automation.** It bypasses RBAC and authorization webhooks, cannot be revoked by deleting bindings, and certificate-based credentials cannot be revoked short of CA rotation.\[6\]\[40\]\[41\] Per KEP-4214, kubeadm since 1.29 separates `admin.conf` (`O = kubeadm:cluster-admins`, bound via a revocable ClusterRoleBinding) from `super-admin.conf` (`O = system:masters`). Before that, the default admin.conf "was bound to system:masters Group, which was undesired." Copy that pattern on k0s: issue `k0s kubeconfig create --groups platform:admins --certificate-expires-after 8h <user>` with a ClusterRoleBinding, and keep the `system:masters` admin.conf sealed.
- **Routine roles** should not contain `pods/exec`, `pods/attach`, `pods/ephemeralcontainers`, `pods/portforward`, `nodes/proxy`, `impersonate` (especially on `groups`, since impersonating `system:masters` is full bypass), `escalate`/`bind`, or create rights on pods/workloads in infrastructure namespaces. Grant debug through a JIT-bound Role in a single `debug` namespace instead.
- **No server switch exists.** There is no feature gate or apiserver flag to disable node debugging. The `EphemeralContainers` gate is gone since GA in 1.25.\[42\] **NodeRestriction** confines a kubelet to its own Node object and pods. It reduces blast radius *after* kubelet-cert theft but does nothing to stop a debug pod or the theft of co-located service-account tokens. Keep it enabled (k0s enables it by default).

### 6. Detection

- **Audit:** record full bodies for `pods` writes (or at least those with host fields) and `pods/ephemeralcontainers`.\[43\] Record exec/attach/portforward and `nodes/proxy` at Request, and admission/RBAC/namespace changes at RequestResponse. Secrets go first in the rule list, at Metadata. Alert on: Pod create with `hostPID|hostNetwork|privileged|hostPath "/"` outside allowlisted service accounts; `spec.nodeName` present on a create by a non-`system:` user; any `pods/ephemeralcontainers` patch in infrastructure namespaces; any delete/update of `validatingadmissionpolicies*`, `*webhookconfigurations`, `clusterpolicies.kyverno.io`; namespace PSA label changes; any request authenticated as a `system:masters` user outside a declared break-glass window.
- **Runtime:** Falco's stock "Launch Privileged Container" (incubating) relies on `container.privileged`. BlackBerry's Falco-bypasses research (Falco v0.28.1) found that field "is only supported on Docker and returns NULL for other container environments" (see also Falco issue #1470). Default rules have historically not alerted on `chroot`.\[44\] Add explicit rules (below), and alert on loss of the Falco/Tetragon DaemonSet heartbeat, because a node-root attacker can kill the sensor. Processes started via `chroot /host` or `nsenter -t 1` still live in the debug container's cgroup, so container attribution generally survives. Tetragon can additionally enforce, for example SIGKILL on `setns` into PID-1 namespaces from non-allowlisted images; test it carefully.
- **Ship logs off-node.** Host auditd and journald, sent to a remote SIEM, are the only place commands typed in the chroot appear if the runtime sensor is evaded.

### 7. Node hardening: what it does and doesn't buy

`privileged: true` disables seccomp, grants all capabilities and device access, and typically runs SELinux as `spc_t` (unconfined) with AppArmor unconfined. Host LSM policy and seccomp therefore do **not** contain a privileged container in practice. Immutable or read-only root OSes limit persistence (no rewritten binaries or systemd units), but not credential theft from `/var/lib`, tmpfs tokens, or the containerd socket. Hardening that does help:
- Keep workloads off controllers (the k0s default).
- Dedicate infra nodes for pods with powerful service accounts so a debugged app node doesn't hold them.
- Use short token TTLs.
- Keep kubelet serving with webhook authn/authz.
- Treat BMC/MaaS/Ironic console access as node root.

### 8. Platform-specific notes

**k0s**
- `k0s kubeconfig admin` prints the controller's `/var/lib/k0s/pki/admin.conf`.\[45\]\[46\] Treat it as break-glass only, restrict file access on controllers, and never paste it into CI. The k0s User Management docs say client certificates "are valid for one year" (`k0s kubeconfig create --certificate-expires-after` defaults to 8760h) and "cannot be revoked (general Kubernetes challenge)".
- Configure PSA, audit and admission via `spec.api.extraArgs` (`admission-control-config-file`, `audit-policy-file`, `audit-log-path`, and on 1.36 `feature-gates: ManifestBasedAdmissionControlConfig=true`). k0s runs kube-apiserver as a host process, so the static manifest directory is a plain host path. Deliver it with k0sctl/Ansible under change control; no static-pod volume mounts are needed.
- For **k0smotron hosted control planes** the API server runs in the management cluster, so the admission file must be mounted into that control-plane pod via the K0smotronControlPlane spec. Validate this per version.

**k0rdent / KCM**
- Package the VAP and binding set (or Kyverno policies) as a pinned-version Helm chart in your OCI registry. Expose it as a `ServiceTemplate` and roll it out with a `MultiClusterService` whose `clusterSelector` matches all managed clusters, at a priority higher than per-ClusterDeployment services.\[47\] KSM/Sveltos drift handling (the `serviceSpec` exposes `driftIgnore`) is what re-creates a policy an admin deletes.\[48\] Confirm the sync/drift mode in your KCM release and alert on every correction, because correction implies tampering.
- Lock down `kcm-system` Secrets on the management cluster.\[40\] `kubectl get secret -n kcm-system <cd>-kubeconfig` is the documented way to get a child cluster's admin kubeconfig, so read access there means admin of every child.\[9\]\[10\] Apply the same node-debug policies to the management cluster first; it is the highest-value target.

**MOSK**
- Mirantis documents that "multiple OpenStack services are running as privileged containers with host PIDs and Host Networking enabled", alongside Rook/Ceph (`rook-ceph`, `ceph-lcm-mirantis`) and the OpenStack operator (`openstack`, `osh-system`, Tungsten Fabric if used).\[49\]\[50\] These namespaces need PSA `privileged` and policy exemptions. Hard-code them by name in CEL rather than by label, so relabelling another namespace doesn't extend the exemption.
- Inside those namespaces, deny `pods/exec`/`attach`/`ephemeralcontainers` for everyone but break-glass, and deny new interactive (`stdin`/`tty`) or `nodeName`-pinned pods. On compute nodes, node root means access to tenant VMs, so treat it as a data-breach-class event.

## YAML: ready-to-adapt examples

Test everything in `validationActions: [Audit]` (VAP) or `Audit` (Kyverno) first. Replace example group and namespace names.

### A. ValidatingAdmissionPolicy + Binding (1.30+ GA)

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: deny-node-access-pods
  labels: {platform.example.com/protected: "true"}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - apiGroups: [""]
      apiVersions: ["v1"]
      operations: ["CREATE", "UPDATE"]
      resources: ["pods", "pods/ephemeralcontainers"]
  matchConditions:
  - name: not-break-glass            # a dedicated group, NOT system:masters
    expression: "!('platform:breakglass-node' in request.userInfo.groups)"
  variables:
  - name: infraNs                    # hard-coded: relabelling cannot extend it
    expression: "['kube-system','rook-ceph','ceph-lcm-mirantis','openstack','osh-system','kyverno','falco']"
  - name: exempt
    expression: "namespaceObject.metadata.name in variables.infraNs"
  - name: ctrs
    expression: >-
      object.spec.containers + object.spec.?initContainers.orValue([]) +
      object.spec.?ephemeralContainers.orValue([])
  - name: hostAccess
    expression: >-
      object.spec.?hostPID.orValue(false) || object.spec.?hostIPC.orValue(false) ||
      object.spec.?hostNetwork.orValue(false) ||
      object.spec.?volumes.orValue([]).exists(v, has(v.hostPath)) ||
      variables.ctrs.exists(c, c.?securityContext.?privileged.orValue(false))
  - name: interactive
    expression: "variables.ctrs.exists(c, c.?stdin.orValue(false) || c.?tty.orValue(false))"
  - name: isHuman
    expression: "!request.userInfo.username.startsWith('system:')"
  validations:
  - expression: "variables.exempt || !variables.hostAccess"
    message: "host namespaces, privileged containers and hostPath are denied outside infrastructure namespaces"
  - expression: "!(variables.hostAccess && variables.interactive)"
    message: "interactive pods with host access (kubectl debug node pattern) are denied in every namespace"
  - expression: "!(request.operation == 'CREATE' && variables.isHuman && has(object.spec.nodeName))"
    message: "direct nodeName pinning by users is denied; use the scheduler"
  - expression: >-
      request.subResource != 'ephemeralcontainers' ||
      (!variables.exempt &&
       object.spec.ephemeralContainers.all(c,
         !c.?securityContext.?privileged.orValue(false) &&
         c.?securityContext.?capabilities.?add.orValue([]).size() == 0))
    message: "ephemeral containers: none in infrastructure namespaces; elsewhere no privilege or added capabilities (use --profile=baseline|restricted)"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: deny-node-access-pods
  labels: {platform.example.com/protected: "true"}
spec:
  policyName: deny-node-access-pods
  validationActions: ["Deny", "Audit"]
```

Notes:
- The `nodeName` rule only targets human (non-`system:`) identities because controllers and the scheduler are `system:` users. Note that service-account usernames also start with `system:`; add a CI-specific rule if needed.
- An exec/attach lock for infrastructure namespaces can be added as a second policy matching `operations: ["CONNECT"]` on `pods/exec`, `pods/attach` with `!(namespaceObject.metadata.name in [...])`. Verify CONNECT behaviour on your exact version before enforcing.

### B. Static protection layer (1.36 alpha with gate; 1.37 beta default-on)

```yaml
# /etc/k0s/admission/admission-config.yaml  -> k0s.yaml: spec.api.extraArgs.admission-control-config-file
apiVersion: apiserver.config.k8s.io/v1
kind: AdmissionConfiguration
plugins:
- name: PodSecurity
  configuration:
    apiVersion: pod-security.admission.config.k8s.io/v1
    kind: PodSecurityConfiguration
    defaults: {enforce: baseline, enforce-version: v1.35, audit: restricted, audit-version: v1.35, warn: restricted, warn-version: v1.35}
    exemptions: {usernames: [], runtimeClasses: [], namespaces: [kube-system, rook-ceph, ceph-lcm-mirantis, openstack, osh-system]}
- name: ValidatingAdmissionPolicy
  configuration:
    apiVersion: apiserver.config.k8s.io/v1
    kind: ValidatingAdmissionPolicyConfiguration
    staticManifestsDir: /etc/k0s/admission/policies/
---
# /etc/k0s/admission/policies/protect.yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: protect-platform-admission.static.k8s.io}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
    - apiGroups: ["admissionregistration.k8s.io"]
      apiVersions: ["*"]
      operations: ["UPDATE", "DELETE"]
      resources: ["validatingadmissionpolicies","validatingadmissionpolicybindings","validatingwebhookconfigurations","mutatingwebhookconfigurations"]
    - apiGroups: [""]
      apiVersions: ["v1"]
      operations: ["UPDATE"]
      resources: ["namespaces"]
  matchConditions:
  - name: not-gitops-agent           # your KCM/Sveltos applier identity
    expression: "request.userInfo.username != 'system:serviceaccount:projectsveltos:sveltos-applier'"
  validations:
  - expression: >-
      request.resource.resource == 'namespaces'
        ? object.metadata.?labels[?'pod-security.kubernetes.io/enforce'].orValue('') ==
          oldObject.metadata.?labels[?'pod-security.kubernetes.io/enforce'].orValue('')
        : oldObject.metadata.?labels[?'platform.example.com/protected'].orValue('') != 'true'
    message: "protected admission objects and PSA enforce labels are change-controlled"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: protect-platform-admission-binding.static.k8s.io}
spec:
  policyName: protect-platform-admission.static.k8s.io
  validationActions: ["Deny"]
```

Put a `.static.k8s.io`-named copy of policy A in the same directory, so the core denial itself is also undeletable via the API. The applier service-account name above is a placeholder; use your actual one.

### C. Kyverno ClusterPolicy (pattern style; `failureAction` per rule needs Kyverno ≥ 1.13, older versions use `spec.validationFailureAction`)

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: deny-node-debug-and-host-access
  annotations:
    policies.kyverno.io/description: Blocks kubectl-debug-node style pods and privileged ephemeral containers.
spec:
  background: false
  rules:
  - name: deny-host-access-pods
    match:
      any:
      - resources: {kinds: ["Pod"], operations: ["CREATE", "UPDATE"]}
    exclude:
      any:
      - resources: {namespaces: [kube-system, rook-ceph, ceph-lcm-mirantis, openstack, osh-system]}
      - subjects: [{kind: Group, name: "platform:breakglass-node"}]
    validate:
      failureAction: Enforce
      message: "hostPID/hostIPC/hostNetwork, hostPath and privileged containers are not allowed here."
      pattern:
        spec:
          =(hostPID): "false"
          =(hostIPC): "false"
          =(hostNetwork): "false"
          =(volumes):
          - X(hostPath): "null"
          =(initContainers):
          - =(securityContext):
              =(privileged): "false"
          containers:
          - =(securityContext):
              =(privileged): "false"
  - name: deny-privileged-ephemeral-containers
    match:
      any:
      - resources: {kinds: ["Pod/ephemeralcontainers"]}
    exclude:
      any:
      - subjects: [{kind: Group, name: "platform:breakglass-node"}]
    validate:
      failureAction: Enforce
      message: "Ephemeral containers may not be privileged or add capabilities; use --profile=baseline or restricted."
      pattern:
        spec:
          ephemeralContainers:
          - =(securityContext):
              =(privileged): "false"
              =(capabilities):
                X(add): "null"
```

Also add a rule denying `Pod/ephemeralcontainers` entirely in the infrastructure namespaces, and confirm Kyverno's `resourceFilters` do not drop those namespaces.

### D. Audit policy snippet (first match wins)

```yaml
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: ["RequestReceived"]
rules:
- level: Metadata                       # never log secret bodies
  resources: [{group: "", resources: ["secrets", "configmaps", "serviceaccounts/token"]}]
- level: RequestResponse
  resources: [{group: "", resources: ["pods/ephemeralcontainers"]}]
- level: RequestResponse
  verbs: ["create", "update", "patch"]
  resources: [{group: "", resources: ["pods"]}]
- level: Request
  resources: [{group: "", resources: ["pods/exec", "pods/attach", "pods/portforward", "nodes/proxy"]}]
- level: RequestResponse
  verbs: ["create", "update", "patch", "delete", "deletecollection"]
  resources:
  - {group: "admissionregistration.k8s.io"}
  - {group: "kyverno.io"}
  - {group: "rbac.authorization.k8s.io"}
  - {group: "", resources: ["namespaces"]}
- level: Metadata
```

On k0s: `spec.api.extraArgs: {audit-policy-file: /etc/k0s/audit/policy.yaml, audit-log-path: /var/log/k0s/audit.log}`, shipped off-node. Full pod bodies are voluminous. If volume is a problem, keep `pods` at Request and rely on alerting for host-field pods.

### E. Falco rules (syscall + k8saudit plugin; validate field names against your plugin version)

```yaml
- list: host_escape_binaries
  items: [chroot, nsenter, unshare]
- rule: Host Namespace or Root Escape From Container
  desc: chroot into a host-root mount or nsenter into PID 1 namespaces from inside a container
  condition: >
    spawned_process and container and proc.name in (host_escape_binaries)
    and (proc.args contains "/host" or proc.args contains "-t 1" or proc.args contains "--target 1"
         or proc.args contains "/proc/1/ns")
  output: >
    Host escape attempt (cmd=%proc.cmdline user=%user.name ns=%k8s.ns.name pod=%k8s.pod.name
    image=%container.image.repository:%container.image.tag container=%container.id)
  priority: CRITICAL
  tags: [container, mitre_privilege_escalation, T1611]
- rule: Node Debug Style Pod Created
  desc: k8s audit - pod with host namespaces or privileged containers created by a non-system user
  condition: >
    kevt and pod and kcreate and not ka.user.name startswith "system:"
    and (ka.req.pod.host_pid intersects (true) or ka.req.pod.host_network intersects (true)
         or ka.req.pod.containers.privileged intersects (true))
  output: "Host-access pod %ka.target.namespace/%ka.target.name created by %ka.user.name (groups=%ka.user.groups)"
  priority: WARNING
  source: k8s_audit
  tags: [k8s, T1611]
```

## Control matrix

| Control | Stops non-admin | Stops RBAC cluster-admin | Stops `system:masters` | Notes |
|---|---|---|---|---|
| RBAC least privilege (no pods/exec/attach/ephemeralcontainers/nodes/proxy/impersonate; no pod create in infra ns) | Yes | No | No | Foundation; irrelevant to admins |
| PSA `baseline` cluster default + namespace labels | Yes (if no namespace update rights) | No (relabel, exempt ns) | No | Remove username exemptions (k0s doc's `admin`) |
| API-created VAP set (A) | Yes | Partial: blocks the attempt, but they can delete it | Partial: admission applies; delete is possible | Deletion is auditable and reconcilable |
| Kyverno / Gatekeeper | Yes | Partial (delete policy/namespace, scale down) | Partial | Gatekeeper fail-open default; Kyverno subresource/autogen gotchas |
| VAP protecting webhook configs (API) | n/a | Partial | Partial | Cannot protect VAPs themselves |
| GitOps/Sveltos drift reconciliation via KCM | n/a | Partial (window until resync) | Partial | Alert on every correction |
| Manifest-based (static) VAPs, 1.36α / 1.37β | Yes | Yes | Yes, unless root on a controller | Strongest API-side control; plan upgrade |
| Removing distributed `system:masters` kubeconfigs, OIDC + JIT, sealed break-glass | n/a | Reduces who is admin and for how long | Removes standing holders | Biggest risk reduction per unit effort |
| Session-recording access proxy (e.g. Teleport) | Detection + approval | Detection + approval | Only if direct API access is closed | Captures keystrokes the audit log misses |
| API audit + SIEM alerts | Detection | Detection | Detection | Pod spec, attach, policy deletes |
| Falco / Tetragon | Detection (Tetragon can enforce) | Detection | Detection | Sensor can be killed; alert on heartbeat |
| SELinux / AppArmor / seccomp on host | Partial (non-privileged) | No | No | Privileged containers are effectively unconfined |
| Immutable / read-only root OS | No | No | No | Limits persistence only |
| No workloads on controllers (k0s default), dedicated infra nodes | Reduces impact | Reduces impact | Reduces impact | Protects CA/etcd from node debug |
| Node SSH / BMC / MaaS-Ironic console control | Out of band | Out of band | Out of band | Bypasses every Kubernetes control |

## Recommendations (ranked by effectiveness against an admin-kubeconfig holder)

1. **Eliminate standing `system:masters` credentials.** Inventory every `admin.conf` copy, every `k0s kubeconfig create --groups system:masters` output, and every `kcm-system/*-kubeconfig` Secret reader. Move humans to OIDC (configure via `spec.api.extraArgs` or structured authentication) bound to a revocable `platform:admins` ClusterRoleBinding, issued just-in-time with 1–8h lifetimes (Teleport or your IdP). Seal the k0s admin.conf in a vault with dual control, and use it only through a break-glass runbook that triggers a page.
2. **Make the denial undeletable where you can.** On 1.36+ (gate) or 1.37+ (default), deploy policy A plus the protection policy B as `.static.k8s.io` manifests via k0sctl/Ansible. On 1.31–1.35, deploy A (or Kyverno C) via a pinned ServiceTemplate and MultiClusterService, with drift correction and alerts on admission-object deletes.
3. **Close the side doors.** Deny exec/attach/ephemeral containers in infrastructure namespaces; deny `nodeName` pinning by humans; remove `nodes/proxy` and `impersonate` from all non-break-glass roles; audit who can read `kcm-system` Secrets.
4. **PSA everywhere** at `baseline` by default with `restricted` warn/audit, pinned versions, namespace-only exemptions, and no usernames.
5. **Detect what you can't prevent.** Apply audit policy D shipped off-node, Falco rules E plus Tetragon, host auditd to the SIEM, and alerts on sensor loss and on any `system:masters` authentication.
6. **Contain blast radius.** Keep controllers workload-free, run powerful-SA pods on dedicated infra nodes, treat the k0rdent management cluster as tier-0, and restrict SSH/BMC access (MaaS/Ironic) with the same rigour as `system:masters`.
7. **Developer debugging stays possible:** a JIT-granted Role with `pods/ephemeralcontainers` in their own namespace, `--profile=baseline|restricted`, and the VAP rejecting anything privileged.

## Caveats

- **Version specifics:** VAP GA 1.30; ephemeral containers GA 1.25; `--custom` beta 1.31; kubectl default profile `legacy` through 1.35, `general` from 1.36, `legacy` removal planned for 1.39; manifest-based admission alpha 1.36 and beta 1.37.\[19\]\[32\]\[51\]\[52\] The profile behaviour follows the *kubectl client* version, not the server.
- The claim that admission applies to `system:masters` is inferred from documented ordering (authorization, then admission) and the scope of the documented bypass. It is not a single explicit kubernetes.io sentence. Verify by testing with your break-glass identity in a lab.
- The gatekeeper-library UPDATE-skip finding comes from reading template code, not from a lab test. Kyverno chart defaults vary by release. CEL expressions above should be validated with `kubectl apply --dry-run=server` and Audit mode before Deny.
- Root on a controller node defeats every control here, including static admission policies, because the files live on that host. So does SSH/BMC access to any node. Kubernetes-level controls raise cost and visibility; they do not create a boundary against someone who already owns the machines.
- MOSK namespace names and privileged components vary by release and SDN choice (OVS/OVN/Tungsten Fabric). Inventory with `kubectl get pods -A -o json | jq` for host fields before hard-coding the allowlist.

## Sources

1. [kubectl debug: Inspect Pods Without a Shell](https://kevinwelter.com/en/blog/kubectl-debug)
2. [webhook: add ephemeralContainer support for GMSA by timmy-wright · Pull Request #187 · kubernetes-sigs/windows-gmsa · GitHub](https://github.com/kubernetes-sigs/windows-gmsa/pull/187)
3. [feat(deploy): Kyverno policy admits only signed allowlisted images by sgtslaughta · Pull Request #243 · JMO-Labs/styx-portal · GitHub](https://github.com/JMO-Labs/styx-portal/pull/243)
4. [Kubernetes Ephemeral Containers and kubectl debug Command](https://iximiuz.com/en/posts/kubernetes-ephemeral-containers/)
5. [ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/kubernetes-api/admissionregistration/validating-admission-policy-v1/)
6. [Kubernetes escalate and bind Verbs: Restrict Them](https://nhimg.org/kubernetes-escalate-and-bind-verbs-guide)
7. [Manifest Based Admission Control Config](https://www.kubernetes.dev/resources/keps/5793/)
8. [Validating Admission Policy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/)
9. [GitHub - k0rdent/kcm · GitHub](https://github.com/k0rdent/kcm)
10. [Creating clusters - Documentation](https://docs.k0rdent.io/latest/user/user-create-cluster/)
11. [Configure and Deploy w/ SSH - Documentation](https://docs.k0rdent.io/latest/quickstarts/quickstart-2-remote/)
12. [OPA Gatekeeper on OKE: Enforcing Admission Control Policies](https://blog.victorsilva.com.uy/gatekeeper-opa-oke-admission-policies/)
13. [kubectl debug node: reading the host when kubectl has no answer - DEV Community](https://dev.to/stebas/kubectl-debug-node-reading-the-host-when-kubectl-has-no-answer-2hp2)
14. [Debugging Kubernetes Nodes With Kubectl](https://kubernetes.io/docs/tasks/debug/debug-cluster/kubectl-node-debug)
15. [Debug Running Pods](https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/)
16. [你正在查看的文档所针对的是 Kubernetes 版本: v1.33](https://v1-33.docs.kubernetes.io/zh-cn/blog/2024/08/22/kubernetes-1-31-custom-profiling-kubectl-debug/)
17. [kubectl debug](https://www.kubernetes.dev/resources/keps/1441/)
18. [kubectl debug: Ephemeral Containers, Pod Copies and Node Debugging](https://alexandre-vazquez.com/kubectl-debug/)
19. [Ephemeral Containers](https://kubernetes.io/docs/concepts/workloads/pods/ephemeral-containers/)
20. [Debugging Distroless Containers: kubectl debug, Ephemeral Containers, and When to Use Each - DEV Community](https://dev.to/alexandrev/debugging-distroless-containers-kubectl-debug-ephemeral-containers-and-when-to-use-each-5enb)
21. [enhancements/keps/sig-auth/2579-psp-replacement/README.md at master · kubernetes/enhancements · GitHub](https://github.com/kubernetes/enhancements/blob/master/keps/sig-auth/2579-psp-replacement/README.md)
22. [Kubernetes Pod Security Standards and Admission Guide](https://nhimg.org/kubernetes-pod-security-standards-guide)
23. [Kubernetes Pod Security Admission \[Baseline and Restricted\]](https://www.golinuxcloud.com/kubernetes-pod-security-standards/)
24. [Container Escape via Misconfigured Kubernetes Admission Controllers](https://aquilax.ai/blog/kubernetes-admission-controller-escape)
25. [Pod Security Standards - Documentation](https://docs.k0sproject.io/head/podsecurity/)
26. [Authorization](https://kubernetes.io/docs/reference/access-authn-authz/authorization)
27. [The Kubernetes Authorization Chain for the KCSA Exam: Authorization Modes, Node & Webhook Authorizers, SubjectAccessReview, AuthorizationConfiguration & CEL matchConditions - Sailor.sh Blog](https://sailor.sh/blog/kcsa-kubernetes-authorization-chain-modes-webhook-subjectaccessreview-authorizationconfiguration/)
28. [Rancher Webhook :: SUSE® Rancher Manager](https://ranchermanager.docs.rancher.com/reference-guides/rancher-webhook)
29. [enhancements/keps/sig-api-machinery/5793-manifest-based-admission-control-config at master · kubernetes/enhancements · GitHub](https://github.com/kubernetes/enhancements/tree/master/keps/sig-api-machinery/5793-manifest-based-admission-control-config)
30. [Kubernetes v1.36: Admission Policies That Can't Be Deleted](https://kubernetes.io/blog/2026/05/04/kubernetes-v1-36-manifest-based-admission-control/)
31. [Kubernetes v1.36 Ships Admission Policies That Can't Be Deleted: Closing the Bootstrap Window in Your Fleet's Guardrails](https://bex.co/blog/2026/08/05/kubernetes-v136-undeletable-admission-policies)
32. [Kubernetes Manifest-Based Admission Control Beta in 1.37](https://www.matthewswong.com/en/blog/kubernetes-manifest-based-admission-control-beta/)
33. [Manifest-Based Admission Control](https://kubernetes.io/docs/reference/access-authn-authz/manifest-admission-control/)
34. [fix(policy): the image guardrails check ephemeral containers too by ldbl · Pull Request #119 · safeops-course/sre · GitHub](https://github.com/safeops-course/sre/pull/119)
35. [kyverno pss](https://github.com/chipzoller/kyverno-pss)
36. [Fix/ivpol ephemeral containers by pmlopes · Pull Request #17427 · kyverno/kyverno · GitHub](https://github.com/kyverno/kyverno/pull/17427)
37. [fix(charts): match pods/ephemeralcontainers in the PSS policies by Akshats-git · Pull Request #18552 · kyverno/kyverno · GitHub](https://github.com/kyverno/kyverno/pull/18552)
38. [gatekeeper/charts/gatekeeper/values.yaml at master · open-policy-agent/gatekeeper](https://github.com/open-policy-agent/gatekeeper/blob/master/charts/gatekeeper/values.yaml)
39. [Privileged Container | Gatekeeper Library](https://open-policy-agent.github.io/gatekeeper-library/website/validation/privileged-containers/)
40. [Role Based Access Control Good Practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)
41. [K0s kubeconfig create - Documentation](https://docs.k0sproject.io/head/cli/k0s_kubeconfig_create/)
42. [Debug Distroless Containers: kubectl debug Step by Step](https://alexandre-vazquez.com/debugging-distroless-containers/)
43. [Shell Access Is a Loaded Gun: Securing Production Debugging on Kubernetes Before You Hand Tenants the Keys](https://bex.co/blog/2026/09/11/securing-production-debugging-kubernetes-ephemeral-containers)
44. [Container Runtime Security Bypasses on Falco · antiTree](https://www.antitree.com/2019/09/container-runtime-security-bypasses-on-falco/)
45. [How to create single-node k0s Kubernetes instance](https://sleeplessbeastie.eu/2026/08/18/how-to-create-single-node-k0s-kubernetes-instance/)
46. [K0s kubeconfig admin - Documentation](https://docs.k0sproject.io/head/cli/k0s_kubeconfig_admin/)
47. [k0rdent 1.0 vs Plain Cluster API: What a Super Control Plane Actually Buys Your Fleet](https://bex.co/blog/2026/08/22/k0rdent-v1-distributed-container-management-vs-plain-capi)
48. [k0rdent CRDs - Documentation](https://docs.k0rdent.io/v1.4.0/reference/crds/)
49. [Verify Ceph Controller and Rook - Mirantis OpenStack for Kubernetes](https://docs.mirantis.com/mosk/25.2/ops/ceph-ops/verify-ceph/verify-ceph-controller-rook.html)
50. [OpenStack cluster - Mirantis OpenStack for Kubernetes](https://docs.mirantis.com/mosk/25.1-and-earlier/ref-arch/openstack/openstack-cluster.html)
51. [Day 51: Admission Controllers](https://mohammadshaker.com/en/courses/kubernetes/day-51-admission-controllers)
52. [Kubernetes Troubleshooting: Guide and Cheat Sheet](https://www.ivinco.com/blog/kubernetes-troubleshooting)
