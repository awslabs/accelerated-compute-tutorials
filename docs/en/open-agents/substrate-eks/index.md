---
title: Agent Substrate on EKS (Stateful Sandboxed Actors)
description: Install Agent Substrate v1.0.1 on Amazon EKS 1.37 with Graviton nodes, gVisor sandboxes, S3 snapshot storage, and EKS Pod Identity, then suspend and resume a stateful actor
---

# Agent Substrate on Amazon EKS: Stateful Sandboxed Actors

[Agent Substrate](https://github.com/agent-substrate/substrate) is a runtime for sandboxed, mostly idle agents. It maps a large set of stateful **actors** onto a small pool of warm **workers**. Each actor runs in its own gVisor (`runsc`) sandbox. When an actor goes idle, Substrate snapshots its memory and filesystem to object storage and frees the worker. The next request restores the actor, with state intact, onto any free worker.

This guide installs Substrate on an existing EKS cluster, wires its snapshot storage to **Amazon S3** with **EKS Pod Identity**, and runs the bundled counter demo to show that state survives suspend and resume.

!!! warning "Not an upstream-documented target"
    Substrate's documented install paths are kind and GKE. The manifests and `ate-setup` installer contain GKE assumptions, so this guide applies a small patch (four files) and passes placeholder GCP settings. It was validated on **Substrate v1.0.1, EKS 1.37, Graviton (arm64) nodes, gVisor only**. microVM sandboxes (Kata and Cloud Hypervisor) were not tested.

## What you build

```
┌──────────────────────────────── Amazon EKS 1.37 ─────────────────────────────────┐
│                                                                                    │
│  ate-system                                                                        │
│   ate-api-server ──── Postgres (bundled, gp3 EBS)     podcertificate-controller   │
│   ate-controller      atenet-router (ingress)         atenet-egress (egress PEP)  │
│   atelet (DaemonSet, every node) ◀── objectstore-plugin sidecar                   │
│          │                                    │                                    │
│          │ Pod Identity                       │ Pod Identity                       │
│          ▼                                    ▼                                    │
│   ┌────────────────────────────  S3 bucket  (actor snapshots)  ───────────────┐  │
│   └─────────────────────────────────────────────────────────────────────────────┘  │
│                                                                                    │
│  ate-demo-counter:  WorkerPool "counter" (3 gVisor worker pods)                    │
│   actor my-counter-1  ⇄  suspend → snapshot to S3 → resume on any free worker     │
└────────────────────────────────────────────────────────────────────────────────────┘
```

## Why EKS 1.37

Substrate's certificate controller issues the per-actor identity certificates and the internal mTLS certificates. It needs the `PodCertificateRequest` and `ClusterTrustBundle` APIs. Both graduated to stable (`certificates.k8s.io/v1`, on by default) in **Kubernetes 1.37**. On 1.36 they are beta and disabled, and EKS does not let you change feature gates or `runtime-config`. If `kubectl api-resources --api-group=certificates.k8s.io` does not list `podcertificaterequests`, Substrate cannot run on that cluster.

---

## Prerequisites

- An AWS account with permissions to create EKS clusters, IAM roles, S3 buckets, and public ECR repositories
- AWS CLI v2 configured with credentials
- `eksctl` v0.221.0+ (needed for Kubernetes 1.37 and Karpenter 1.15), `kubectl`, and Helm 3
- Go 1.27+ (`ate-setup` runs from source), `git`, and `docker` (only to log in to ECR for the demo)
- Outbound internet access from the worker nodes to `storage.googleapis.com` (the public `gs://gvisor` bucket that holds the `runsc` binaries) and to `ghcr.io` (the release images). The default VPC with public subnets and an internet gateway, which eksctl creates, satisfies this.

You create the cluster in Module 1, following the same eksctl and Karpenter pattern as the [OpenClaw on EKS](../openclaw-eks-lab-guide/index.md#module-1-cluster-setup-with-karpenter) lab. The differences are Kubernetes 1.37, Karpenter 1.15.x, and no Agent Sandbox controller.

```bash
export CLUSTER_NAME=substrate-lab
export AWS_REGION=ap-southeast-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
```

## How this relates to the other Open Agents guides

| Guide | Isolation and lifecycle |
|-------|-------------------------|
| [OpenClaw on EKS](../openclaw-eks-lab-guide/index.md), [Crypto Trading Agent](../crypto-trading-agent/index.md), [Claude Managed Agents on EKS](../claude-managed-agents-eks/index.md) | The [Agent Sandbox](https://github.com/kubernetes-sigs/agent-sandbox) controller runs one gVisor or Kata pod per sandbox, usually bound from a warm pool. A sandbox stays a pod for its whole life. |
| **This guide** | Substrate runs many actors on a small pool of worker pods. It snapshots an idle actor (memory and filesystem) to S3 and restores it onto any free worker on the next request. |

The two approaches use different CRDs and different installers, and they can share a cluster. If you reuse the cluster from one of those guides, the Substrate install adds its own `ate-system` namespace and `ate.dev` CRDs and does not touch the Agent Sandbox resources.

## Lab modules

| Module | Topic | Time estimate |
|--------|-------|---------------|
| 1 | [Create the EKS 1.37 cluster](#module-1-create-the-eks-137-cluster) | 20 min |
| 2 | [Create the AWS resources](#module-2-create-the-aws-resources) | 3 min |
| 3 | [Install Substrate](#module-3-install-substrate) | 10 min |
| 4 | [Run the counter demo](#module-4-run-the-counter-demo) | 10 min |
| 5 | [Suspend and resume an actor](#module-5-suspend-and-resume-an-actor) | 5 min |
| 6 | [Fork actors from a tag](#module-6-fork-actors-from-a-tag) | 10 min |

---

## Module 1: Create the EKS 1.37 cluster

### 1.1 Create the cluster with Karpenter

eksctl creates the cluster, the OIDC provider, the Karpenter IAM roles and interruption queue, and installs Karpenter. Pin Kubernetes **1.37** and Karpenter **1.15.3**.

```bash
cat > cluster-config.yaml <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig

metadata:
  name: ${CLUSTER_NAME}
  region: ${AWS_REGION}
  version: "1.37"
  tags:
    karpenter.sh/discovery: ${CLUSTER_NAME}

iam:
  withOIDC: true

karpenter:
  version: "1.15.3"
  withSpotInterruptionQueue: true

managedNodeGroups:
  - name: system
    instanceType: m7g.large
    amiFamily: AmazonLinux2023
    minSize: 1
    maxSize: 3
    desiredCapacity: 2

addons:
  - name: vpc-cni
    configurationValues: '{"enableNetworkPolicy":"true"}'
  - name: coredns
  - name: kube-proxy
  - name: eks-pod-identity-agent
  - name: aws-ebs-csi-driver
    wellKnownPolicies:
      ebsCSIController: true
EOF

eksctl create cluster -f cluster-config.yaml
```

This creates:

- An EKS 1.37 control plane with an OIDC provider
- A two-node Graviton managed nodegroup (`system`) for Karpenter, CoreDNS, and other system pods
- Karpenter 1.15.3, its controller and node IAM roles, and an SQS queue for Spot interruptions
- The VPC CNI with network policy enforcement, plus CoreDNS, kube-proxy, the Pod Identity Agent, and the EBS CSI driver

### 1.2 Create a general-purpose NodePool

Substrate worker pods are ordinary pods. They run `runsc` themselves, so they need no runtime class, taint, or custom user data. A plain Graviton NodePool is enough. `WhenEmpty` consolidation keeps Karpenter from evicting a node that is running worker pods.

```bash
cat <<EOF | kubectl apply -f -
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: general
spec:
  template:
    spec:
      nodeClassRef:
        group: karpenter.k8s.aws
        kind: EC2NodeClass
        name: general
      requirements:
        - key: kubernetes.io/arch
          operator: In
          values: ["arm64"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand", "spot"]
        - key: karpenter.k8s.aws/instance-category
          operator: In
          values: ["c", "m", "r"]
  limits:
    cpu: "100"
    memory: 200Gi
  disruption:
    consolidationPolicy: WhenEmpty
    consolidateAfter: 60s
---
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata:
  name: general
spec:
  role: "eksctl-KarpenterNodeRole-${CLUSTER_NAME}"
  amiSelectorTerms:
    - alias: al2023@latest
  subnetSelectorTerms:
    - tags:
        karpenter.sh/discovery: "${CLUSTER_NAME}"
  securityGroupSelectorTerms:
    - tags:
        karpenter.sh/discovery: "${CLUSTER_NAME}"
EOF
```

!!! note "Architecture"
    The release images and the demo build in this guide target arm64. If you change the NodePool to include `amd64`, also set `KO_DEFAULTPLATFORMS=linux/arm64,linux/amd64` in Module 4.

### 1.3 Make gp3 the default StorageClass

The bundled PostgreSQL volume uses the default StorageClass. eksctl leaves `gp2` as the default, so switch to `gp3` and avoid having two defaults:

```bash
kubectl annotate storageclass gp2 storageclass.kubernetes.io/is-default-class- --overwrite

cat <<'EOF' | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
parameters:
  type: gp3
  encrypted: "true"
EOF
```

### 1.4 Verify the cluster and the certificate APIs

```bash
kubectl get nodes
kubectl get pods -n kube-system
kubectl get pods -A | grep karpenter
kubectl get nodepool,ec2nodeclass
kubectl api-resources --api-group=certificates.k8s.io
```

**Checkpoint:** the nodes report `v1.37.x`, the `general` NodePool is `Ready`, and the last command lists `clustertrustbundles` and `podcertificaterequests` at `certificates.k8s.io/v1`. If those two are missing, the cluster is older than 1.37 and Substrate cannot run on it.

!!! tip "Using an existing cluster"
    Any EKS Standard cluster works if it meets four conditions: Kubernetes 1.37, Karpenter 1.15.x, the Pod Identity Agent add-on, and a default StorageClass. An EKS control plane upgrade cannot be rolled back, so check `aws eks list-insights --filter kubernetesVersions=1.37` first. Upgrade in this order: Karpenter (apply the `karpenter-crd` chart's CRDs before `helm upgrade`), the control plane, the add-ons, then the nodegroups. When you update an add-on that uses IRSA, such as `vpc-cni`, pass `--service-account-role-arn` with its existing role. Otherwise the update can drop the service account's role annotation and the new `aws-node` pods crash-loop (see [Troubleshooting](#troubleshooting)).

---

## Module 2: Create the AWS resources

Substrate stores snapshots through an **object-store plugin** sidecar. Its S3 backend uses the pod's own AWS credentials, which EKS Pod Identity provides. The script creates the bucket, a bucket-scoped IAM role, and Pod Identity associations for the two service accounts that run the plugin (`atelet` and `ate-api-server` in `ate-system`).

```bash
bash docs/en/open-agents/substrate-eks/src/setup-aws.sh --with-ecr
```

The script prints `BUCKET=...`, `ROLE_ARN=...`, and `KO_DOCKER_REPO=...` (with `--with-ecr`). Export them:

```bash
export BUCKET=ate-snapshots-${ACCOUNT_ID}-${AWS_REGION}
export KO_DOCKER_REPO=public.ecr.aws/<alias>/substrate   # from the script output
```

!!! note "Retry on a fresh role"
    `create-pod-identity-association` can fail with `Cross-account pass role is not allowed` for a few seconds after the role is created. The script retries.

**Checkpoint:**

```bash
aws eks list-pod-identity-associations --cluster-name $CLUSTER_NAME --region $AWS_REGION --namespace ate-system \
  --query 'associations[].serviceAccount' --output text      # ate-api-server  atelet
```

---

## Module 3: Install Substrate

### 3.1 Get the source and apply the EKS patch

```bash
git clone --branch v1.0.1 https://github.com/agent-substrate/substrate.git
cd substrate
git apply ../docs/en/open-agents/substrate-eks/src/eks-s3.patch
sed -i.bak "s/ap-southeast-1/${AWS_REGION}/" manifests/ate-install/atelet.yaml manifests/ate-install/ate-api-server.yaml
rm manifests/ate-install/*.bak
```

The patch makes four changes:

| File | Change |
|------|--------|
| `atelet.yaml` | Object-store plugin uses `ATE_STORAGE_BACKEND=s3` with `AWS_REGION`. Removes the GKE kubelet credential-provider arguments and host mounts. |
| `ate-api-server.yaml` | Object-store plugin sidecar uses `ATE_STORAGE_BACKEND=s3` with `AWS_REGION`. |
| `ate-otel-config.yaml` | Sets `OTEL_TRACES_EXPORTER` and `OTEL_METRICS_EXPORTER` to `none`. The default endpoint is a GKE managed collector that does not exist on EKS. |
| `base/kustomization.yaml` | Drops `atenet-router-monitoring.yaml`, a Google Managed Prometheus `PodMonitoring` that fails to apply without that CRD. |

The patch hard-codes the region `ap-southeast-1`; the `sed` above replaces it with yours.

### 3.2 Write the install configuration

```bash
OIDC_ISSUER=$(aws eks describe-cluster --name $CLUSTER_NAME --region $AWS_REGION --query 'cluster.identity.oidc.issuer' --output text)

cat > install.yaml <<EOF
apiVersion: install.ate.dev/v1alpha1
kind: SubstrateInstall
namespace: ate-system
context: $(kubectl config current-context)
rolloutTimeout: 8m0s
atenet:
  dataplane: envoy
  egress:
    credentialProvider: '{"name":"k8s.io"}'
ingressAllowedSPIFFEIDs: spiffe://cluster.local/ns/ate-system/sa/atenet-client
sandboxClasses: gvisor
images:
  repo: ghcr.io/agent-substrate/substrate
  tag: v1.0.1
storage:
  bucketName: ${BUCKET}
  snapshotLocation: s3://${BUCKET}/snapshots/
  # Unused on S3. ate-setup requires these on any non-kind cluster.
  transferGSAName: unused-on-s3
gcp:
  projectID: unused-on-s3
ateapi:
  expectedJWTIssuer: ${OIDC_ISSUER}
  postgres:
    storageClass: gp3
EOF
```

Why these settings:

- `images.repo` and `images.tag` install the published release images, which are multi-arch (amd64 and arm64) and public. Nothing is built for the control plane.
- `sandboxClasses: gvisor` skips the microVM asset staging, which targets GCS.
- `expectedJWTIssuer` pins the EKS OIDC issuer that ate-api-server trusts, instead of relying on discovery.
- `transferGSAName` and `gcp.projectID` are GCS-only. `ate-setup` still refuses a non-kind install without them.
- `credentialProvider: {"name":"k8s.io"}` deploys the bundled Kubernetes Secrets provider for egress credential injection, with an empty default-deny policy.

### 3.3 Run the installer

```bash
go run ./cmd/ate-setup deploy ate-system --config install.yaml
```

It takes about six minutes. It installs the CRDs, the podcertificate controller, PostgreSQL, ate-api-server, ate-idp-server, ate-controller, atenet, and the `atelet` DaemonSet, then waits for each rollout. It prints a warning that `ate-client` is a bootstrap owner. That is the default and is what the demos use.

**Checkpoint:**

```bash
kubectl -n ate-system get pods
kubectl get sandboxconfigs                       # gvisor-default
kubectl -n ate-system logs ds/atelet -c objectstore-plugin | grep "storage backend"
kubectl -n ate-system logs deploy/ate-api-server -c objectstore-plugin | grep "storage backend"
```

You should see `atelet` on every node and both plugins logging `Using S3 storage backend`.

---

## Module 4: Run the counter demo

The demo builds two images that releases do not publish, the counter actor and the gVisor worker. Push them to a public registry so that nodes pull them anonymously. This guide uses a public ECR repository, so the `atelet` DaemonSet needs no image credentials.

```bash
aws ecr-public get-login-password --region us-east-1 | docker login --username AWS --password-stdin public.ecr.aws

# Match your worker nodes' architecture (the example cluster's NodePool is arm64).
export KO_DEFAULTPLATFORMS=linux/arm64

# Drop the images block: the demo builds from source with ko instead of using prebuilt images.
sed '/^images:/,/^  tag:.*/d' install.yaml > demo.yaml

go run ./cmd/ate-setup deploy demo counter --config demo.yaml
```

The command builds and pushes `counter` and `ateworker-gvisor`, creates the `ate-demo-counter` namespace and a three-worker `WorkerPool`, creates the actor template through the Substrate API, and waits for its golden snapshot.

!!! tip "Slow or blocked Go proxy"
    `ate-setup` finds `ko` with `go tool -n ko`, which compiles ko and its dependencies from source. If `proxy.golang.org` is unreachable or slow, download the matching `ko` release binary and put a `go` shim ahead of the real one on `PATH`. The shim must print the path to the binary for `go tool -n ko` and pass every other call through:

    ```bash
    mkdir -p /tmp/shim && curl -fsSL https://github.com/ko-build/ko/releases/download/v0.19.1/ko_0.19.1_Darwin_arm64.tar.gz | tar -xz -C /tmp/shim ko
    printf '#!/bin/sh\n[ "$1 $2 $3" = "tool -n ko" ] && { echo /tmp/shim/ko; exit 0; }\nexec %s "$@"\n' "$(command -v go)" > /tmp/shim/go
    chmod +x /tmp/shim/go && export PATH=/tmp/shim:$PATH
    ```

    Use the release for your OS and architecture. The version must match `hack/tools/ko/go.mod`.

**Checkpoint:**

```bash
kubectl -n ate-demo-counter get pods,workerpool         # 3/3 workers ready
aws s3 ls s3://$BUCKET/snapshots/ --recursive | head    # golden snapshot objects
```

One worker restarts and logs `no children to pick from` while it registers. It becomes Ready within a few minutes.

---

## Module 5: Suspend and resume an actor

Install the CLI plugin and create an actor from the `counter` template:

```bash
go install ./cmd/kubectl-ate
kubectl ate create actor my-counter-1 -a ate-demo-counter --template counter
```

Open a proxy in a second terminal. It forwards local port 8000 through the Substrate router and resumes the actor on demand:

```bash
kubectl ate proxy actor my-counter-1 -a ate-demo-counter
```

To use a different local port, pass `18080:80`. The proxy fails with `address already in use` if something already listens on the port, and anything that answers there is not Substrate.

Send requests. Each request increments three counters: one in process memory, one in a file on a durable volume, and one in the root filesystem.

```bash
for i in 1 2 3; do curl -s -X POST http://localhost:8000/; done
# preserved memory count: 3 | preserved file counter: 3 | preserved rootfs counter: 3
```

Suspend the actor, confirm that it has no worker, and send another request:

```bash
kubectl ate suspend actor my-counter-1 -a ate-demo-counter
kubectl ate get actor my-counter-1 -a ate-demo-counter     # ACTOR_STATE_SUSPENDED, no worker pod
curl -s -X POST http://localhost:8000/
# preserved memory count: 4 | preserved file counter: 4 | preserved rootfs counter: 4
```

**Checkpoint:** all three counters continue from where they stopped. In testing, the first request after creation took about 2.7 s, and requests after a suspend took 0.14 to 0.26 s.

---

## Module 6: Fork actors from a tag

A **tag** is a durable snapshot of a suspended actor that you name. You can create new actors from a tag. Each new actor starts from the tagged state, and the tagged snapshot is not changed by what the forks do afterward.

### 6.1 Suspend the source actor and create a tag

The tag can only be taken from a suspended actor. Use `--mode=sync` so the snapshot is in object storage before the command returns:

```bash
kubectl ate suspend actor my-counter-1 -a ate-demo-counter --mode=sync
kubectl ate create tag counter-base --actor my-counter-1 -a ate-demo-counter
kubectl ate get tags -a ate-demo-counter
```

**Checkpoint:** `counter-base` has `STATE` `Ready` and a `SNAPSHOT` under `s3://$BUCKET/snapshots/atespaces/ate-demo-counter/tags/`.

The tag gets its own copy of the snapshot, so suspending or deleting the source actor later does not affect it.

### 6.2 Create actors from the tag

```bash
kubectl ate create actor fork-1 --tag counter-base -a ate-demo-counter --template counter
kubectl ate create actor fork-2 --tag counter-base -a ate-demo-counter --template counter
kubectl ate get actors -a ate-demo-counter
```

The new actors start `ACTOR_STATE_SUSPENDED` with no worker. Nothing is copied at creation. Each actor's first suspend writes its own snapshot.

The tag must come from the same ActorTemplate. It must be in the actor's atespace, or `PUBLISHED`.

### 6.3 Resume the forks

Each fork needs its own local port. Open one proxy per actor in separate terminals:

```bash
kubectl ate proxy actor fork-1 18081:80 -a ate-demo-counter
kubectl ate proxy actor fork-2 18082:80 -a ate-demo-counter
```

Then send requests:

```bash
curl -s -X POST http://localhost:18081/
curl -s -X POST http://localhost:18082/
```

**Checkpoint:** both forks report the same file and rootfs counters as the tagged actor. Their memory counters are where the tag left them only when the restore stays at `MEMORY` fidelity. See the note below.

### 6.4 Check the restore fidelity

Every restore is logged with the fidelity it actually used. Check that it matches the tag:

```bash
kubectl -n ate-system logs ds/atelet -c atelet | grep -o '"ate.snapshot.fidelity":"[a-z]*"' | sort | uniq -c
```

A restore at `memory` keeps process memory. A restore at `rootfs` boots the process again. Its memory counter starts from 1, while its file and rootfs counters keep their values.

!!! warning "A fork can lose its memory state"
    In testing, the first fork restored at `memory` and kept its memory counter. The second fork, created from the same tag and resumed right after, restored at `rootfs`, so its memory counter started from 1 while its file and rootfs counters kept their values.

    The docs say a durable snapshot falls back to `rootfs` when no compatible worker has room, and then boots on any free worker. The worker's `cpu_features` bitmask must also be a superset of the snapshot's. We did not confirm which condition caused the fallback in this run.

    Treat process memory as **not guaranteed** for forks. Check `ate.snapshot.fidelity` in the atelet logs after each restore. If you need a fork's memory state, make sure there is free capacity on a worker with compatible CPU features before you resume it.

### 6.5 Delete the tag when you no longer need it

A tag keeps its snapshot in S3 until you delete it. Delete the forks first, if they use the tag:

```bash
kubectl ate delete actor fork-1 -a ate-demo-counter
kubectl ate delete actor fork-2 -a ate-demo-counter
kubectl ate delete tag counter-base -a ate-demo-counter
```

**Checkpoint:** `kubectl ate get tags -a ate-demo-counter` no longer lists `counter-base`.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `podcertificaterequests` is missing from `kubectl api-resources` | Cluster is on 1.36 or older, where the API is a disabled beta | Create the cluster on 1.37 (Module 1), or upgrade an existing one. EKS does not allow enabling the gate. |
| New `aws-node` pods crash-loop with `MissingIAMPermissions` after a vpc-cni update | The update dropped the IRSA annotation from the `aws-node` service account | Re-run `update-addon` with `--service-account-role-arn <role>`, then delete the crash-looping pod. |
| `no matches for kind "PodMonitoring"` during `ate-setup deploy ate-system` | The EKS patch is missing, so the GKE monitoring manifest is applied | Apply `eks-s3.patch`, then re-run. The install is idempotent. |
| `ate-setup` demands `storage.transferGSAName` or `gcp.projectID` | GKE-only requirement for non-kind installs | Set the placeholder values shown in `install.yaml`. |
| `create-pod-identity-association` returns `Cross-account pass role is not allowed` | IAM role propagation delay | Retry after 15 seconds. |
| `ate-setup deploy demo` hangs on `while locating the ko tool` or times out on `proxy.golang.org` | `go tool -n ko` compiles ko and downloads many modules | Use the prebuilt `ko` plus the `go` shim above. |
| `kubectl ate proxy` fails with `address already in use` | Another process owns port 8000 | Stop it, or pass `18080:80`. |
| Worker logs show `OpenTelemetry SDK error ... produced zero addresses` | Workers still try to export to the GKE collector address | Harmless. Point `ate-otel-config` at a real collector to silence it. |
| Karpenter logs `AccessDenied` for `iam:ListInstanceProfiles` | Older controller role | Add the permission, or ignore it. It does not affect provisioning. |

## Security notes

- **No per-actor storage credentials on S3.** On GCS, Substrate exchanges an actor JWT for a token limited to that actor's snapshot prefixes. The S3 backend ignores the JWT and uses the pod's own credentials. The `atelet` role can read and write every snapshot in the bucket, so use a dedicated bucket and keep the role scoped to it.
- **`ate-client` is a bootstrap owner.** Anyone who can mint a token for `system:serviceaccount:ate-system:ate-client` owns the install. Set `--ateapi-authz-bootstrap-owners` for anything shared.
- **Public demo images.** The ECR repositories are public so that nodes pull without credentials. Do not put secrets in the demo images.
- **Egress credential injection is default-deny.** Before an actor can have a Secret injected, grant its atespace the namespaces its Secrets may come from. See the upstream [Egress Credential Injection](https://github.com/agent-substrate/substrate/blob/v1.0.1/docs/guides/egress-credential-injection.md) guide.

## Cleanup

Delete the Substrate resources and the AWS resources from Module 2 first, then the cluster.

```bash
kubectl ate delete actor my-counter-1 -a ate-demo-counter
kubectl ate delete tag counter-base -a ate-demo-counter 2>/dev/null || true
go run ./cmd/ate-setup delete all --config install.yaml
kubectl -n ate-system delete pvc --all      # releases the PostgreSQL EBS volume

aws iam delete-role-policy --role-name substrate-objectstore-$CLUSTER_NAME --policy-name s3-snapshots
aws iam delete-role --role-name substrate-objectstore-$CLUSTER_NAME
aws s3 rm s3://$BUCKET --recursive && aws s3api delete-bucket --bucket $BUCKET --region $AWS_REGION
for repo in substrate/counter substrate/ateworker-gvisor; do
  aws ecr-public delete-repository --region us-east-1 --repository-name $repo --force
done

eksctl delete cluster --name $CLUSTER_NAME --region $AWS_REGION
```

`eksctl delete cluster` also removes the Pod Identity associations, Karpenter roles, and nodes. Karpenter-launched EC2 instances are terminated with the cluster, so confirm in the EC2 console that none remain.

## Next steps

- Run a coding agent or MCP server as an actor instead of the counter, with per-actor egress policy and credential injection.
- Try microVM sandboxes. They need nodes that expose `/dev/kvm` (for example `.metal` instances on EKS).
- Replace the public ECR repositories with private ones and give `atelet` an image credential provider.

## Source

- [`src/eks-s3.patch`](src/eks-s3.patch): the four-file patch against Substrate v1.0.1.
- [`src/setup-aws.sh`](src/setup-aws.sh): S3 bucket, IAM role, Pod Identity associations, and optional public ECR repositories.
- Upstream: [agent-substrate/substrate](https://github.com/agent-substrate/substrate), including the [architecture](https://github.com/agent-substrate/substrate/blob/v1.0.1/docs/concepts/architecture.md) and [operator install](https://github.com/agent-substrate/substrate/blob/v1.0.1/docs/guides/operator-install.md) guides.
