---
title: GPU Monitoring Architecture
description: Monitoring metrics for self-managed EC2 GPU nodes, and a reference architecture where you choose self-managed or managed options at each stage (collect, store, visualize)
tags:
  - Operations
  - Monitoring
  - DCGM
  - CloudWatch
  - Prometheus
  - Grafana
---

# GPU Monitoring Architecture

A reference architecture for continuously monitoring **GPU hardware health and utilization** on self-managed EC2 GPU nodes (no Kubernetes). It first defines the **monitoring metrics**, which stay the same regardless of tooling, and then lets you pick self-managed or managed options at each stage: **collect → store → visualize & alert**.

For serving metrics (TTFT, queue depth, etc.) and autoscaling, see [vLLM Monitoring](monitoring-scaling.md).


## 1. Why it matters

CloudWatch default metrics cover CPU, network, disk, and instance status checks only. **GPU utilization, GPU memory, temperature/throttling, ECC errors, XID, and NVLink bandwidth are not visible without additional setup.** GPU metrics are exposed through NVIDIA NVML/DCGM APIs, so you need a collector that reads DCGM.

| Situation | What default metrics show | What you actually need |
| --- | --- | --- |
| Inference latency spike | CPU, memory | GPU utilization, GPU memory, throttling |
| One node is intermittently slow | Instance status OK | ECC errors, XID, NVLink/EFA errors |
| Multi-node job failure | Exit code | Per-node XID/ECC timestamps |
| GPU waste | Same bill | Actual GPU activity vs. allocated time |

!!! note "Difference from DCGM diagnostics"
    `dcgmi diag` is a **point-in-time check**. Detect changes during operation with continuous monitoring, and run diagnostics when something looks wrong.


## 2. Monitoring metrics (common)

These metrics are the same whichever option you choose in Section 3. All are exposed by the **DCGM Exporter (`:9400`)** on each GPU node.

### Utilization

| Metric | Meaning |
| --- | --- |
| `DCGM_FI_PROF_SM_ACTIVE` | SM activity ratio — closest to true GPU utilization |
| `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE` | Tensor Core activity ratio |
| `DCGM_FI_PROF_DRAM_ACTIVE` | Memory bandwidth utilization |
| `DCGM_FI_DEV_GPU_UTIL` | Coarse utilization, similar to `nvidia-smi` |

### Memory

| Metric | Meaning |
| --- | --- |
| `DCGM_FI_DEV_FB_USED` / `DCGM_FI_DEV_FB_FREE` | GPU memory used/free |

### Health (hardware anomaly detection)

| Metric | Meaning |
| --- | --- |
| `DCGM_FI_DEV_XID_ERRORS` | Most recent XID code |
| `DCGM_FI_DEV_ECC_SBE_VOL_TOTAL` | Correctable (single-bit) ECC errors |
| `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL` | Uncorrectable (double-bit) ECC errors |
| `DCGM_FI_DEV_GPU_TEMP` | GPU temperature |
| `DCGM_FI_DEV_CLOCK_THROTTLE_REASONS` | Reason for clock reduction (thermal, power, etc.) |

### NVLink

| Metric | Meaning |
| --- | --- |
| `DCGM_FI_DEV_NVLINK_BANDWIDTH_TOTAL` | Total NVLink bandwidth |
| `DCGM_FI_PROF_NVLINK_TX_BYTES` / `RX_BYTES` | Per-link transmit/receive |

Collect node CPU, memory, and disk with **Node Exporter (`:9100`)**.

!!! warning "Interpreting GPU utilization for inference"
    LLM inference is largely memory-bandwidth bound, so low GPU utilization can be normal. Do not judge health from utilization alone.

### Recommended alerts

| Condition | Severity | Action |
| --- | --- | --- |
| `DCGM_FI_DEV_XID_ERRORS > 0` | Critical | Inspect the node (Section 5) |
| `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL > 0` | Critical | Drain the node, then inspect |
| Pending row remap or Remapping Failure | Critical | Drain the node, then inspect |
| GPU temperature ≥ 85°C for 5 min | Warning | Check cooling / load distribution |
| Thermal throttling for > 10 min | Warning | Check for underperforming nodes |

Start with conservative thresholds and tune them based on false positives.


## 3. Architecture: choose per stage

![GPU Monitoring Architecture](../../../images/en/operations/gpu-monitoring-architecture.svg)

The Exporters on GPU nodes (DCGM, Node) are common to every option. You then choose one option per stage. Options cannot be mixed freely, so check the **compatible storage** for each option.

### 3-1. Collect

| Option | Setup | Compatible storage | Operational burden |
| --- | --- | --- | --- |
| **Managed collector** | Connect to your VPC with `aws amp create-scraper`. AWS runs the collector and scrapes `/metrics` on GPU nodes | CloudWatch or AMP (only the destination differs) | None |
| **CloudWatch Agent** | Installed on each node. Append an OpenTelemetry config to scrape the local DCGM Exporter | CloudWatch | Agent install and config |
| **Prometheus agent** | Runs in agent mode on a separate EC2 instance and `remote_write`s | AMP or self-managed Prometheus | EC2 operations |

!!! info "Managed collector"
    The "CloudWatch managed Prometheus collector" and the "AMP managed scraper" are the same feature: the same `create-scraper` API with a different destination block. The CloudWatch destination has been available since July 31, 2026. Requirements: a VPC with DNS enabled, **at least two subnets in different AZs**, and a security group that lets the collector reach the Exporter ports.

!!! tip "If you already use the CloudWatch Agent"
    If you install the CloudWatch Agent anyway for log collection (Section 3-4), sending DCGM metrics through the same agent is simplest. If you previously used the Classic `nvidia_gpu` configuration, remove it to avoid collecting the same metrics twice.

### 3-2. Store

| Option | Characteristics | Retention | Alerting |
| --- | --- | --- | --- |
| **Amazon CloudWatch (OTel metrics)** | Ingests OpenTelemetry metrics and queries them with PromQL (GA June 2026) | 15 months included | PromQL alarms (any CloudWatch alarm action); no recording rules |
| **Amazon Managed Service for Prometheus (AMP)** | Prometheus-compatible time-series store | 150 days default, up to 1,095 days | Recording and alert rules + Alertmanager (SNS as receiver) |
| **Prometheus (self-managed)** | Installed on EC2 + EBS | Limited by disk size | Self-managed Alertmanager |

!!! warning "CloudWatch PromQL query limits"
    Up to 500 series returned per query and a 7-day maximum range per request. This is enough for health monitoring of tens of nodes; for large-scale or long-range analysis, AMP is a better fit. Not available in Israel (Tel Aviv), Middle East (UAE), or Middle East (Bahrain).

### 3-3. Visualize & alert

| Option | Compatible storage | Characteristics |
| --- | --- | --- |
| **CloudWatch dashboards + PromQL alarms** | CloudWatch | Metrics, logs, and alarms in one console. Console queries (Query Studio, dashboards) are free |
| **Amazon Managed Grafana (AMG)** | AMP | Use Grafana dashboards as is (e.g., NVIDIA DCGM dashboard `12239`). Billed per user |
| **Grafana + Alertmanager (self-managed)** | Prometheus, AMP | Most flexible; requires running servers |

### 3-4. Logs (common)

Send kernel logs such as XID to **CloudWatch Logs via the CloudWatch Agent**, not to the metrics store. This keeps the history available after a node reboots.


## 4. Recommended combinations

| Combination | Collect | Store | Visualize & alert | Best for |
| --- | --- | --- | --- | --- |
| **A. CloudWatch native** | Managed collector or CloudWatch Agent | CloudWatch | CloudWatch dashboards + PromQL alarms | Minimal operations, AWS console-centric teams, tens of nodes |
| **B. AMP + AMG** | Managed collector | AMP | AMG + AMP alerts → SNS | Grafana dashboards, Prometheus ecosystem compatibility, large-scale or long-range analysis |
| **C. Self-managed** | Prometheus agent | Prometheus | Grafana + Alertmanager | When managed services cannot be used, or to reuse an existing monitoring stack |

With A or B, there are no servers to run besides the Exporters on GPU nodes. If the customer already uses Grafana, consider B; if starting fresh, consider A first.


## 5. Response procedure and diagnostic levels

### Response procedure

```
Alert fires
  → Remove the node from scheduling (drain)
  → Collect data: nvidia-smi -q -d ECC,ROW_REMAPPER / XID history / nvidia-bug-report.sh
  → Run dcgmi diag (see diagnostic levels below)
  → If the issue persists, open an AWS Support case (instance ID + collected data)
```

| Data | Command | What to check |
| --- | --- | --- |
| ECC & row remap | `nvidia-smi -q -d ECC,ROW_REMAPPER` | Volatile/Aggregate, uncorrectable count, Pending, Remapping Failure |
| XID history | `journalctl -k -b <boot>`, then search for `xid` | Including previous boots (list boots with `journalctl -k --list-boots`) |
| Versions | VBIOS and InfoROM entries in `nvidia-smi -q` | Compare with healthy nodes |
| Full log bundle | `sudo nvidia-bug-report.sh` | `nvidia-bug-report.log.gz` to attach to the support case |

!!! note "Interpreting aggregate ECC"
    Aggregate ECC counters accumulate over the GPU's lifetime. Rather than judging by the number alone, check whether **row remapping completed successfully (Pending and Failure = 0)** and whether **new errors are occurring**. For GPUs with a high aggregate count, request an inspection through a support case before putting them into service.

### Diagnostic levels

| Level | What it does | Approx. duration | Use |
| --- | --- | --- | --- |
| `dcgmi diag -r 1` | Driver and environment checks | Tens of seconds | After boot, routine checks |
| `dcgmi diag -r 2` | PCIe, NVLink, short load | A few minutes | Quick pre-deployment check |
| `dcgmi diag -r 3` | Memory and compute stress | ~30 minutes | New nodes, replacement validation |
| `dcgmi diag -r 4` | `-r 3` + extended memory test | 1–2+ hours | Deep check on GPUs with error history |

Duration varies by GPU type and DCGM version.

### Criteria for new or replacement nodes

1. **GPU health:** aggregate uncorrectable ECC 0, Pending remap 0, Remapping Failure 0, no XID history, `dcgmi diag -r 3` Pass
2. **Version match:** driver, VBIOS, and Fabric Manager versions match other nodes
3. **Intra-node communication:** all links active in `nvidia-smi nvlink -s`; single-node nccl-tests results similar to other nodes
4. **Inter-node communication (for multi-node use):** expected EFA interface count in `fi_info -p efa`; 2-node nccl-tests bandwidth similar to other node pairs

There is no official threshold for "similar," so measure a baseline on a few healthy nodes first and compare against it.


## 6. Setup

### Common — Install DCGM Exporter on GPU nodes (systemd)

Assumes an AMI with the NVIDIA driver and DCGM included (e.g., AWS Deep Learning AMI). Bake it into the AMI or install via a boot script.

```bash
#!/bin/bash
command -v nvidia-smi &>/dev/null || exit 0

DCGM_EXPORTER_VERSION="<version>"   # see github.com/NVIDIA/dcgm-exporter/releases
curl -fsSLo /tmp/dcgm-exporter.tar.gz \
  "https://github.com/NVIDIA/dcgm-exporter/releases/download/${DCGM_EXPORTER_VERSION}/dcgm-exporter-${DCGM_EXPORTER_VERSION}-linux-amd64.tar.gz"
mkdir -p /usr/local/dcgm-exporter
tar -xzf /tmp/dcgm-exporter.tar.gz -C /usr/local/dcgm-exporter --strip-components=1

cat > /etc/systemd/system/dcgm-exporter.service <<'EOF'
[Unit]
Description=NVIDIA DCGM Exporter
After=network-online.target
[Service]
ExecStart=/usr/local/dcgm-exporter/dcgm-exporter \
    --address=:9400 \
    --collectors=/usr/local/dcgm-exporter/etc/dcp-metrics-included.csv \
    --kubernetes=false
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now dcgm-exporter.service
```

Verify: `curl -s http://localhost:9400/metrics | head`

### Combination A — CloudWatch native

**Method 1: Managed collector → CloudWatch**

1. Write the scrape configuration. The official example lists GPU node private IPs in `static_configs`.

    ```yaml
    # scrape-config.yaml
    global:
      scrape_interval: 60s
    scrape_configs:
      - job_name: ec2-dcgm-exporter
        static_configs:
          - targets: ['10.0.1.10:9400', '10.0.1.11:9400']
      - job_name: ec2-node-exporter
        static_configs:
          - targets: ['10.0.1.10:9100', '10.0.1.11:9100']
    ```

2. Create the collector. The destination is the default CloudWatch dataset that exists in every account and Region.

    ```bash
    aws amp create-scraper \
      --alias gpu-metrics-scraper \
      --source '{"vpcConfiguration":{"subnetIds":["<subnet-az1>","<subnet-az2>"],"securityGroupIds":["<sg-id>"]}}' \
      --scrape-configuration configurationBlob=$(base64 -w 0 scrape-config.yaml) \
      --destination '{"cloudWatchConfiguration":{"datasetArn":"arn:aws:cloudwatch:<REGION>:<ACCOUNT_ID>:dataset/default"}}'
    ```

3. In the GPU node security group, allow inbound `9400` and `9100` from the collector security group.

**Method 2: CloudWatch Agent → CloudWatch**

Append an OpenTelemetry configuration to the CloudWatch Agent on each GPU node. Existing Classic settings (CPU, memory, disk) are unaffected.

```yaml
# /tmp/otel.yaml
extensions:
  sigv4auth/gpu:
    service: monitoring
    region: <REGION>
receivers:
  prometheus/gpu:
    config:
      scrape_configs:
        - job_name: dcgm
          scrape_interval: 60s
          static_configs:
            - targets: [localhost:9400]
processors:
  resourcedetection/gpu: {}
  batch/gpu: {}
exporters:
  otlphttp/gpu:
    metrics_endpoint: https://monitoring.<REGION>.amazonaws.com/v1/metrics
    compression: gzip
    auth:
      authenticator: sigv4auth/gpu
service:
  extensions: [sigv4auth/gpu]
  pipelines:
    metrics/gpu:
      receivers: [prometheus/gpu]
      processors: [resourcedetection/gpu, batch/gpu]
      exporters: [otlphttp/gpu]
```

```bash
sudo /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -c file:/tmp/agent.json -s
sudo /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a append-config -m ec2 -c file:/tmp/otel.yaml -s
```

The instance role needs `cloudwatch:PutMetricData` (`CloudWatchAgentServerPolicy`).

**Query and alert**

- Query with PromQL in **Query Studio** in the CloudWatch console. Example: `DCGM_FI_DEV_XID_ERRORS > 0`
- Create alarms from the same PromQL queries and connect the alarm action to SNS. Use the recommended alerts in Section 2.

### Combination B — AMP + AMG

1. Create an AMP workspace.
2. Create a managed collector with the same `scrape-config.yaml` as Combination A Method 1, changing only the destination to AMP.

    ```bash
    aws amp create-scraper \
      --alias gpu-metrics-scraper \
      --source '{"vpcConfiguration":{"subnetIds":["<subnet-az1>","<subnet-az2>"],"securityGroupIds":["<sg-id>"]}}' \
      --scrape-configuration configurationBlob=$(base64 -w 0 scrape-config.yaml) \
      --destination '{"ampConfiguration":{"workspaceArn":"arn:aws:aps:<REGION>:<ACCOUNT_ID>:workspace/<WORKSPACE_ID>"}}'
    ```

3. In the AMG workspace, add AMP as a data source, then **Dashboards → Import → `12239`** (NVIDIA DCGM Exporter dashboard).
4. Register the Section 2 alerts as AMP alert rules and connect SNS as the Alertmanager receiver.

### Common — Log collection

Add kernel logs (e.g., `/var/log/kern.log`) to the CloudWatch Agent configuration to send them to CloudWatch Logs. Search the log group for `xid`, or create a metric filter to alarm on it.


## 7. Cost

Each service is billed differently. Check the official pricing pages for current rates, and estimate from actual usage after collecting at your real scale for about a day.

| Component | Billing basis |
| --- | --- |
| CloudWatch OTel metrics | Uncompressed OTLP data ingested. 15-month storage included, console queries free, PromQL API queries billed per samples scanned |
| AMP | Samples ingested (tiered), query samples processed, storage |
| Managed collector | Hourly charge + ingestion charge at the destination (CloudWatch or AMP) |
| AMG | Active users per workspace (Editor/Admin \$9, Viewer \$5 per month) |
| Self-managed | EC2/EBS + operations effort |

To reduce cost, keep only the DCGM metrics you need in the collectors list (`--collectors` CSV) and increase the scrape interval.


## Related guides

| Guide | Description |
| --- | --- |
| [vLLM Monitoring](monitoring-scaling.md) | Serving metrics (TTFT, TPOT, queue depth) and autoscaling |
| [Capacity Monitoring](cb-monitoring-system.md) | Automated Capacity Block availability monitoring |


## References

| Resource | URL |
| --- | --- |
| re:Post: GPU Observability with DCGM Exporter | [Article](https://repost.aws/articles/ARV25G3sFNRVKZLSq8h5fHCA/beyond-cloudwatch-gpu-observability-for-training-and-inference-workloads-with-nvidia-dcgm-exporter) |
| re:Post: CloudWatch Now Speaks PromQL | [Article](https://repost.aws/articles/AR3qH9zynbTNCE9yY2IKTmdQ/cloudwatch-now-speaks-promql-do-you-still-need-prometheus) |
| CloudWatch Agent: Send DCGM metrics to OpenTelemetry | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-Agent-appending-OpenTelemetry-config-dcgm.html) |
| CloudWatch: VPC-connected managed collector | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/managed-prometheus-collectors-vpc-setup.html) |
| CloudWatch: Query metrics with PromQL | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-PromQL.html) |
| AMP managed collectors (blog) | [Blog](https://aws.amazon.com/blogs/mt/simplifying-prometheus-metrics-collection-across-your-aws-infrastructure/) |
| NVIDIA DCGM Exporter | [GitHub](https://github.com/NVIDIA/dcgm-exporter) |
| NVIDIA DCGM Grafana dashboard | [12239](https://grafana.com/grafana/dashboards/12239) |
| AMP pricing | [Pricing](https://aws.amazon.com/prometheus/pricing/) |
| AMG pricing | [Pricing](https://aws.amazon.com/grafana/pricing/) |
| CloudWatch pricing | [Pricing](https://aws.amazon.com/cloudwatch/pricing/) |

---

*Author: Suji Lee · Accelerated Compute GTM SSA, AWS Korea*
