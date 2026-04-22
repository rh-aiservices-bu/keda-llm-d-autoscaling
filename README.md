# llm-d autoscaling with KEDA on OpenShift AI (4× L40S)

Demos KServe **LLMInferenceService** + **KEDA** autoscaling on 4× L40S,
driving the decode Deployment off an EPP or vLLM Prometheus metric
surfaced through OpenShift's in-cluster Thanos.

```
llm-d-keda/
├── gateway/
│   └── gateway.yaml                     # GatewayClass + Gateway in openshift-ingress
├── llm-inferenceservice/
│   └── model.yaml                       # Namespace + LLMInferenceService (oci:// modelcar)
├── image-prepull/
│   └── daemonset.yaml                   # Pre-pull modelcar + vLLM images onto GPU nodes
├── keda/
│   ├── 00-rbac.yaml                     # SA + cluster-monitoring-view + SA token Secret
│   ├── 10-trigger-auth.yaml             # KEDA TriggerAuthentication
│   ├── 20-scaledobject.yaml             # ScaledObject — two trigger options
│   └── kustomization.yaml
└── load/hey.sh                          # load generator
```

## Prerequisites

- **NFD Operator** and **NVIDIA GPU Operator** installed, 4× L40S nodes Ready.
- **OpenShift AI / ODH** installed. The default v2 DSC
  (`datasciencecluster.opendatahub.io/v2`) is fine as-is — `kserve: Managed`
  is all we need. **But** check the DSCI:
  ```sh
  oc get dsci default-dsci -o jsonpath='{.spec.serviceMesh.managementState}{"\n"}'
  ```
  If it reports `Managed`, the ODH operator installs its own Service Mesh,
  which collides with the Gateway that LLMInferenceService brings up. Patch:
  ```sh
  oc patch dsci default-dsci --type=merge \
    -p '{"spec":{"serviceMesh":{"managementState":"Unmanaged"}}}'
  ```
- **Custom Metrics Autoscaler** (KEDA) operator installed, `KedaController`
  created cluster-wide in `openshift-keda`. See
  [Install the Custom Metrics Autoscaler](#install-the-custom-metrics-autoscaler-keda)
  below.
- **User Workload Monitoring** enabled:
  ```sh
  oc -n openshift-monitoring edit configmap cluster-monitoring-config
  # set  enableUserWorkload: true
  ```
- **Gateway API** enabled on the cluster (OpenShift 4.19+ ships the
  `openshift.io/gateway-controller/v1` controller with the Ingress Operator).
  `gateway/gateway.yaml` provisions the `GatewayClass` + `Gateway` the LIS
  references — see [Step 1](#step-1--deploy-the-gateway).

### Install the Custom Metrics Autoscaler (KEDA)

CMA is Red Hat's distribution of KEDA. Two gotchas from the operator's
install docs:

- The `KedaController` must be named **exactly** `keda` and live in the
  same namespace as the operator. Other names are ignored.
- Only one `KedaController` per cluster.

Easiest path is the OperatorHub UI. CLI equivalent:

```sh
# 1. Namespace
oc create namespace openshift-keda

# 2. OperatorGroup + Subscription
cat <<'EOF' | oc apply -f -
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-keda
  namespace: openshift-keda
spec: {}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-custom-metrics-autoscaler-operator
  namespace: openshift-keda
spec:
  channel: stable
  name: openshift-custom-metrics-autoscaler-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

# 3. Wait for the CSV to reach Succeeded
oc get csv -n openshift-keda -w

# 4. Create the one KedaController (name MUST be `keda`)
cat <<'EOF' | oc apply -f -
apiVersion: keda.sh/v1alpha1
kind: KedaController
metadata:
  name: keda
  namespace: openshift-keda
spec:
  watchNamespace: ""        # "" = cluster-wide; required so it picks up demo-llm
  operator:
    logLevel: info
  metricsServer:
    logLevel: "0"
EOF

# 5. Wait for the controller + metrics-apiserver pods
oc get pods -n openshift-keda
```

If `watchNamespace` is ever narrowed to a single namespace, KEDA will stop
seeing the `ScaledObject` in `demo-llm`.

## Step 0 — Pre-pull model + runtime images on GPU nodes (optional but recommended)

Skipping this step just means the **first** decode pod on each GPU node waits
for image pulls (model + vLLM runtime). Pre-pulling amortizes that cost up
front so KEDA-driven scale-out is essentially instant.

```sh
oc new-project demo-llm                     # if not yet created
oc apply -f image-prepull/daemonset.yaml
oc -n demo-llm rollout status ds/gpu-image-prepull
```

When the rollout reports Ready, the modelcar + vLLM images are cached on
every GPU node. The DaemonSet pods themselves cost a few MB of memory and
hold references so the kubelet won't GC the images.

**Keep image tags in sync.** `image-prepull/daemonset.yaml` must reference
the same modelcar URI as `llm-inferenceservice/model.yaml` (minus `oci://`)
and the same vLLM image your LIS spawns. If you update one, update both.

## Step 1 — Deploy the Gateway

```sh
oc new-project demo-llm
oc apply -f gateway/gateway.yaml
oc get gatewayclass openshift-default
oc get gateway -n openshift-ingress openshift-ai-inference
```

Wait until the Gateway reports `PROGRAMMED=True`. The OCP Ingress Operator
provisions a backing LoadBalancer / Route for it automatically.

## Step 2 — Deploy the LLMInferenceService

The repo defaults to the Granite 3.1 8B Lab modelcar from
`registry.redhat.io`. Swap in a different model in
`llm-inferenceservice/model.yaml` if desired (and keep
`image-prepull/daemonset.yaml` in sync), then:

```sh
oc apply -f llm-inferenceservice/model.yaml
```

Wait for the LIS to reconcile (pulling + loading the model takes a few
minutes the first time):

```sh
oc get llminferenceservice -n demo-llm model -o yaml | yq '.status.conditions'
# Expect Ready=True, MainWorkloadReady=True, SchedulerWorkloadReady=True
```

Smoke-test through the Gateway's external URL (or port-forward a service
in the namespace):

```sh
URL=$(oc get llminferenceservice -n demo-llm model -o jsonpath='{.status.url}')
curl -s ${URL}/v1/models | jq
```

## Step 3 — Verify the workload & metrics

### 3a. Confirm the decode Deployment name matches the ScaledObject

The LIS controller creates a decode Deployment, a router/scheduler
Deployment, and supporting Services. KEDA must target the **decode** one
(the Deployment requesting a GPU):

```sh
oc get deploy -n demo-llm \
  -l app.kubernetes.io/component=llminferenceservice-workload,app.kubernetes.io/name=model
```

The default name on RHOAI 3.3+ is `model-kserve` — already wired into
`keda/20-scaledobject.yaml`. If you see a different name, update
`scaleTargetRef.name` before Step 4.

The `...-router-scheduler` Deployment is the EPP — do **not** point KEDA at
it.

### 3b. Confirm vLLM metrics reach Thanos

The LIS controller creates a PodMonitor so vLLM metrics flow into UWM →
Thanos after ~60s:

```sh
TOKEN=$(oc whoami -t)

oc -n openshift-monitoring exec -c thanos-query deploy/thanos-querier -- \
  curl -sk -H "Authorization: Bearer ${TOKEN}" \
  --data-urlencode 'query=sum(kserve_vllm:num_requests_waiting{namespace="demo-llm"})' \
  https://localhost:9091/api/v1/query | jq
```

Expect a scalar back (`0` when idle). If `"result": []`, confirm UWM is on
and a PodMonitor exists in the namespace:

```sh
oc get podmonitor,servicemonitor -n demo-llm
```

> **Note on EPP metrics.** The LLMInferenceService router ships the upstream
> Gateway API Inference Extension EPP, which does **not** support the
> `flowControl` feature gate and therefore does not emit
> `inference_extension_flow_control_queue_size`. We scale on
> `kserve_vllm:num_requests_waiting` instead — same semantics, sourced
> per-pod from vLLM and aggregated in PromQL.
>
> **Note on the `kserve_` prefix.** The PodMonitor the LIS controller
> installs rewrites every metric name with a `kserve_` prefix via
> `metricRelabelings`. That's why the series in Thanos is
> `kserve_vllm:num_requests_waiting`, not the raw `vllm:...` name you'll
> see if you curl a pod's `/metrics` directly.

## Step 4 — Apply KEDA

```sh
oc apply -k keda/
oc get scaledobject,hpa -n demo-llm
```

You should see an HPA `keda-hpa-llm-d-decode` with REPLICAS=1 and the
external metric showing `0/5`.

## Step 5 — Drive load and watch it scale

Terminal A:
```sh
watch -n 2 'oc get pods,hpa,scaledobject -n demo-llm'
```

Terminal B:
```sh
NAMESPACE=demo-llm MODEL=granite-3.1-8b-instruct ./load/hey.sh
```

Expected: queue/waiting metric climbs → HPA bumps replicas → Deployment
scales 1 → 2 → 3 → 4 (one pod per L40S) → load stops → 5-minute cooldown
→ scale back to 1.

## Notes / gotchas

- **Modelcar vs HF pull.** `spec.model.uri: oci://...` uses a container
  image whose filesystem holds the model artifacts. The kubelet pulls the
  image once per node (cached thereafter). Compare to `hf://...` which
  re-downloads per pod unless you share a PVC. Build your own modelcar
  with a Dockerfile like:
  ```dockerfile
  FROM registry.access.redhat.com/ubi9-minimal:latest AS copier
  RUN microdnf install -y python3-pip && pip3 install huggingface_hub
  RUN huggingface-cli download Qwen/Qwen3-8B --local-dir /models
  FROM scratch
  COPY --from=copier /models /models
  ```
  Or use a prebuilt one from https://github.com/rh-aiservices-bu/modelcar-catalog.
- **Leave `spec.replicas` unset on the LIS.** Per [kserve/kserve#4996](https://github.com/kserve/kserve/pull/4996)
  the LIS controller preserves externally-managed replicas **only when the
  user doesn't declare them**. Setting any value (even `1`) flips the
  controller back to overwrite mode and resurrects the HPA-vs-LIS race.
  Requires KServe with the PR merged (v1alpha2 API).
- **Metric labels.** The PromQL `kserve_vllm:num_requests_waiting{namespace="demo-llm"}`
  filters by namespace. If you rename the namespace, update
  `keda/20-scaledobject.yaml` to match.
- **TLS to Thanos.** `unsafeSsl: "true"` keeps the demo short. Swap to a
  CA-bundle Secret (`openshift-service-ca.crt` ConfigMap → Secret) +
  `parameter: ca` on the TriggerAuthentication for a production setup.
- **Scale to zero.** Set `minReplicaCount: 0`. Because this EPP has no
  flow-control buffering layer, the first request after cold-start will
  hit the Gateway while no pods exist — you'll get connection resets until
  one becomes Ready. If that's a showstopper for the demo, keep
  `minReplicaCount: 1`.

## References

- [KServe LLMInferenceService overview](https://kserve.github.io/website/docs/model-serving/generative-inference/llmisvc/llmisvc-overview)
- [llm-d HPA + EPP autoscaling guide](https://github.com/llm-d/llm-d/blob/main/guides/workload-autoscaling/README.hpa-epp.md)
- [Gateway API Inference Extension — flow control](https://gateway-api-inference-extension.sigs.k8s.io/guides/flow-control/)
- [KEDA Prometheus scaler](https://keda.sh/docs/scalers/prometheus/)
- [pierDipi/rhoai kserve-keda-prometheus (v1 InferenceService inspiration)](https://github.com/pierDipi/rhoai/tree/main/kserve-keda-prometheus/demo)
