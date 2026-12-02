---
title: GPU 모니터링 아키텍처
description: EC2에 직접 구성한 GPU 노드의 모니터링 항목과, 수집·저장·시각화 단계별로 직접 구축과 관리형 중에서 고를 수 있는 참조 아키텍처
tags:
  - 운영
  - 모니터링
  - DCGM
  - CloudWatch
  - Prometheus
  - Grafana
---

# GPU 모니터링 아키텍처

EC2에 직접 구성한 GPU 노드(쿠버네티스 미사용)의 **GPU 하드웨어 상태와 사용률** 을 지속적으로 모니터링하기 위한 참조 아키텍처입니다. 어떤 도구를 쓰든 공통인 **모니터링 항목** 을 먼저 정리하고, 아키텍처는 **수집 → 저장 → 시각화·알림** 단계별로 직접 구축과 관리형 중에서 골라 조합할 수 있도록 구성했습니다.

서빙 지표(TTFT, 큐 길이 등)와 오토스케일링은 [vLLM 모니터링](monitoring-scaling.md)을 참고하세요.


## 1. 왜 필요한가

CloudWatch 기본 지표는 CPU, 네트워크, 디스크, 인스턴스 상태 검사까지만 보여 줍니다. **GPU 사용률, GPU 메모리, 온도·스로틀링, ECC 오류, XID, NVLink 대역폭은 별도 구성 없이는 보이지 않습니다.** GPU 지표는 NVIDIA NVML·DCGM API로 노출되므로, DCGM을 읽는 수집기가 필요합니다.

| 상황 | 기본 지표로 보이는 것 | 실제로 필요한 것 |
| --- | --- | --- |
| 추론 지연 급증 | CPU·메모리 | GPU 사용률, GPU 메모리, 스로틀링 여부 |
| 특정 노드만 간헐적으로 느림 | 인스턴스 상태 정상 | ECC 오류, XID, NVLink·EFA 오류 |
| 멀티노드 작업 중단 | 종료 코드 | 노드별 XID·ECC 발생 시점 |
| GPU 낭비 | 과금은 동일 | 할당 대비 실제 GPU 활동 시간 |

!!! note "DCGM 진단과의 차이"
    `dcgmi diag`는 **실행한 시점의 상태만 확인하는 점검** 입니다. 운영 중 상태 변화는 상시 모니터링으로 감지하고, 이상이 보일 때 진단을 실행합니다.


## 2. 모니터링 항목 (공통)

아래 항목은 3장에서 어떤 조합을 고르든 동일합니다. 모든 지표는 각 GPU 노드의 **DCGM Exporter(`:9400`)** 가 노출합니다.

### 사용률

| 지표 | 의미 |
| --- | --- |
| `DCGM_FI_PROF_SM_ACTIVE` | SM 활동 비율 — 실제 GPU 사용률에 가까운 지표 |
| `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE` | Tensor Core 활동 비율 |
| `DCGM_FI_PROF_DRAM_ACTIVE` | 메모리 대역폭 사용률 |
| `DCGM_FI_DEV_GPU_UTIL` | `nvidia-smi` 수준의 대략적 사용률 |

### 메모리

| 지표 | 의미 |
| --- | --- |
| `DCGM_FI_DEV_FB_USED` / `DCGM_FI_DEV_FB_FREE` | GPU 메모리 사용·잔여 |

### 상태 (하드웨어 이상 감지)

| 지표 | 의미 |
| --- | --- |
| `DCGM_FI_DEV_XID_ERRORS` | 마지막으로 발생한 XID 코드 |
| `DCGM_FI_DEV_ECC_SBE_VOL_TOTAL` | 정정 가능(single-bit) ECC 오류 |
| `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL` | 정정 불가(double-bit) ECC 오류 |
| `DCGM_FI_DEV_GPU_TEMP` | GPU 온도 |
| `DCGM_FI_DEV_CLOCK_THROTTLE_REASONS` | 클럭 저하 원인 (온도, 전력 등) |

### NVLink

| 지표 | 의미 |
| --- | --- |
| `DCGM_FI_DEV_NVLINK_BANDWIDTH_TOTAL` | NVLink 전체 대역폭 |
| `DCGM_FI_PROF_NVLINK_TX_BYTES` / `RX_BYTES` | 링크별 송수신량 |

노드 CPU·메모리·디스크는 **Node Exporter(`:9100`)** 로 함께 수집합니다.

!!! warning "추론 워크로드의 GPU 사용률 해석"
    LLM 추론은 메모리 대역폭 중심 워크로드라 GPU 사용률이 낮아 보여도 정상일 수 있습니다. 사용률만으로 이상 여부를 판단하지 마세요.

### 권장 알림

| 조건 | 심각도 | 대응 |
| --- | --- | --- |
| `DCGM_FI_DEV_XID_ERRORS > 0` | Critical | 노드 점검 (5장) |
| `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL > 0` | Critical | 노드 드레인 후 점검 |
| Pending row remap 또는 Remapping Failure 발생 | Critical | 노드 드레인 후 점검 |
| GPU 온도 85°C 이상 5분 지속 | Warning | 냉각·부하 분산 확인 |
| 온도 원인 스로틀링 10분 이상 | Warning | 성능 저하 노드 확인 |

알림 임계값은 보수적으로 시작하고, 오탐을 보며 조정합니다.


## 3. 아키텍처: 단계별 선택

![GPU Monitoring Architecture](../../../images/ko/operations/gpu-monitoring-architecture.svg)

GPU 노드의 Exporter(DCGM, Node)는 모든 조합에서 공통입니다. 그 뒤 세 단계에서 각각 옵션을 고릅니다. 단계별 옵션을 자유롭게 섞을 수는 없으므로, 각 옵션의 **연결 가능한 저장소** 를 함께 확인하세요.

### 3-1. 수집

| 옵션 | 구성 | 연결 저장소 | 운영 부담 |
| --- | --- | --- | --- |
| **관리형 수집기** | `aws amp create-scraper`로 VPC에 연결. AWS가 수집기를 운영하며 GPU 노드의 `/metrics`를 수집 | CloudWatch 또는 AMP (목적지만 다름) | 없음 |
| **CloudWatch Agent** | 노드마다 설치. OpenTelemetry 설정을 추가해 로컬 DCGM Exporter를 수집 | CloudWatch | 에이전트 설치·설정 |
| **Prometheus agent** | 별도 EC2에서 agent 모드로 수집 후 `remote_write` | AMP 또는 직접 운영 Prometheus | EC2 운영 |

!!! info "관리형 수집기"
    "CloudWatch managed Prometheus collector"와 "AMP managed scraper"는 같은 기능이며, 같은 `create-scraper` API에서 목적지 블록만 다릅니다. CloudWatch 목적지는 2026년 7월 31일부터 지원됩니다. 요건: DNS가 켜진 VPC, **서로 다른 AZ의 서브넷 2개 이상**, 수집기가 Exporter 포트에 접근할 수 있는 보안그룹.

!!! tip "CloudWatch Agent를 이미 쓰는 경우"
    4장 로그 수집 때문에 CloudWatch Agent를 어차피 설치한다면, 같은 에이전트로 DCGM 지표까지 보내는 구성이 간단합니다. 기존 Classic `nvidia_gpu` 설정을 쓰고 있었다면 중복 수집되지 않도록 제거합니다.

### 3-2. 저장

| 옵션 | 특징 | 보관 기간 | 알림 |
| --- | --- | --- | --- |
| **Amazon CloudWatch (OTel 메트릭)** | OpenTelemetry 메트릭을 받아 PromQL로 조회 (2026년 6월 GA) | 15개월 포함 | PromQL 알람 (CloudWatch 알람 액션 사용), recording rule 없음 |
| **Amazon Managed Service for Prometheus (AMP)** | Prometheus 호환 시계열 저장소 | 기본 150일, 최대 1,095일 | Recording·알림 규칙 + Alertmanager (수신처는 SNS) |
| **Prometheus (직접 운영)** | EC2 + EBS에 설치 | 디스크 용량에 따라 제한 | Alertmanager 직접 운영 |

!!! warning "CloudWatch PromQL 조회 한도"
    한 쿼리에서 반환하는 시계열은 최대 500개, 조회 범위는 요청당 최대 7일입니다. 노드 수십 대 규모의 상태 모니터링에는 충분하지만, 대규모·장기 분석이 주목적이면 AMP가 적합합니다. 이스라엘(텔아비브), 중동(UAE·바레인) 리전은 지원하지 않습니다.

### 3-3. 시각화·알림

| 옵션 | 연결 저장소 | 특징 |
| --- | --- | --- |
| **CloudWatch 대시보드 + PromQL 알람** | CloudWatch | 메트릭·로그·알람을 콘솔 하나에서 관리. 콘솔 조회(Query Studio, 대시보드) 무료 |
| **Amazon Managed Grafana (AMG)** | AMP | Grafana 대시보드(예: NVIDIA DCGM 대시보드 `12239`) 그대로 사용. 사용자 수 기준 과금 |
| **Grafana + Alertmanager (직접 운영)** | Prometheus, AMP | 자유도 높음, 서버 운영 필요 |

### 3-4. 로그 (공통)

XID 같은 커널 로그는 메트릭 저장소가 아니라 **CloudWatch Agent → CloudWatch Logs** 로 보냅니다. 노드가 재부팅된 뒤에도 이력을 확인할 수 있습니다.


## 4. 추천 조합

| 조합 | 수집 | 저장 | 시각화·알림 | 적합한 환경 |
| --- | --- | --- | --- | --- |
| **A. CloudWatch 네이티브** | 관리형 수집기 또는 CloudWatch Agent | CloudWatch | CloudWatch 대시보드 + PromQL 알람 | 운영 부담 최소화, AWS 콘솔 중심 운영, 노드 수십 대 규모 |
| **B. AMP + AMG** | 관리형 수집기 | AMP | AMG + AMP 알림 → SNS | Grafana 대시보드 활용, Prometheus 생태계 호환, 대규모·장기 분석 |
| **C. 직접 구축** | Prometheus agent | Prometheus | Grafana + Alertmanager | 외부 관리형 서비스 사용이 어려운 경우, 기존 모니터링 스택 재사용 |

A·B 모두 GPU 노드의 Exporter 외에는 직접 운영할 서버가 없습니다. 고객이 이미 Grafana를 쓰고 있다면 B, 새로 시작한다면 A를 먼저 검토합니다.


## 5. 대응 절차와 진단 레벨

### 대응 절차

```
알림 발생
  → 해당 노드를 스케줄링 대상에서 제외 (드레인)
  → 자료 수집: nvidia-smi -q -d ECC,ROW_REMAPPER / XID 이력 / nvidia-bug-report.sh
  → dcgmi diag 실행 (아래 진단 레벨 기준)
  → 이상 지속 시 AWS 지원 케이스 오픈 (인스턴스 ID + 수집 자료 첨부)
```

| 자료 | 명령 | 확인할 것 |
| --- | --- | --- |
| ECC·Row remap | `nvidia-smi -q -d ECC,ROW_REMAPPER` | Volatile/Aggregate, Uncorrectable 수, Pending, Remapping Failure |
| XID 이력 | `journalctl -k -b <부팅 번호>` 후 `xid` 검색 | 이전 부팅 포함 이력 (`journalctl -k --list-boots`로 부팅 목록 확인) |
| 버전 | `nvidia-smi -q` 에서 VBIOS·InfoROM 항목 | 정상 노드와 버전 비교 |
| 종합 로그 | `sudo nvidia-bug-report.sh` | 지원 케이스 첨부용 `nvidia-bug-report.log.gz` |

!!! note "누적(Aggregate) ECC 해석"
    누적 ECC 카운터는 GPU 사용 기간 동안 계속 쌓이는 이력입니다. 숫자만으로 불량을 판단하기보다 **row remap이 정상 완료되었는지(Pending·Failure = 0)** 와 **새 오류가 발생하는지** 를 함께 봅니다. 누적 건수가 높은 GPU는 서비스 투입 전에 지원 케이스로 점검을 요청하는 것이 안전합니다.

### 진단 레벨

| 레벨 | 내용 | 소요 시간 (대략) | 용도 |
| --- | --- | --- | --- |
| `dcgmi diag -r 1` | 드라이버·환경 기본 점검 | 수십 초 | 부팅 직후, 상시 점검 |
| `dcgmi diag -r 2` | PCIe·NVLink·짧은 부하 | 수 분 | 배포 전 빠른 점검 |
| `dcgmi diag -r 3` | 메모리·연산 스트레스 | 약 30분 | 신규 투입, 교체 노드 검증 |
| `dcgmi diag -r 4` | `-r 3` + 장시간 메모리 테스트 | 1~2시간 이상 | 오류 이력이 있는 GPU 정밀 점검 |

소요 시간은 GPU 종류와 DCGM 버전에 따라 달라집니다.

### 신규·대체 노드 투입 기준

1. **GPU 상태:** Uncorrectable ECC 누적 0, Pending remap 0, Remapping Failure 0, XID 이력 없음, `dcgmi diag -r 3` Pass
2. **버전 일치:** 드라이버·VBIOS·Fabric Manager 버전이 다른 노드와 동일
3. **노드 내 통신:** `nvidia-smi nvlink -s`로 링크 활성 확인, 1노드 nccl-tests 결과가 다른 노드와 비슷
4. **노드 간 통신 (멀티노드 사용 시):** `fi_info -p efa`로 EFA 인터페이스 수 확인, 2노드 nccl-tests 대역폭이 다른 노드 쌍과 비슷

"비슷하다"의 공식 기준은 없으므로, 정상 노드 몇 대로 기준값을 먼저 측정해 두고 비교합니다.


## 6. 구축 절차

### 공통 — GPU 노드에 DCGM Exporter 설치 (systemd)

NVIDIA 드라이버와 DCGM이 포함된 AMI(예: AWS Deep Learning AMI)를 기준으로 합니다. AMI에 미리 포함하거나 부팅 스크립트로 설치합니다.

```bash
#!/bin/bash
command -v nvidia-smi &>/dev/null || exit 0

DCGM_EXPORTER_VERSION="<버전>"   # github.com/NVIDIA/dcgm-exporter/releases 확인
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

확인: `curl -s http://localhost:9400/metrics | head`

### 조합 A — CloudWatch 네이티브

**방법 1: 관리형 수집기 → CloudWatch**

1. 수집 대상 설정 파일을 작성합니다. 공식 예시는 GPU 노드의 사설 IP를 `static_configs`로 지정합니다.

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

2. 수집기를 만듭니다. 목적지는 계정·리전마다 기본으로 있는 CloudWatch dataset입니다.

    ```bash
    aws amp create-scraper \
      --alias gpu-metrics-scraper \
      --source '{"vpcConfiguration":{"subnetIds":["<subnet-az1>","<subnet-az2>"],"securityGroupIds":["<sg-id>"]}}' \
      --scrape-configuration configurationBlob=$(base64 -w 0 scrape-config.yaml) \
      --destination '{"cloudWatchConfiguration":{"datasetArn":"arn:aws:cloudwatch:<REGION>:<ACCOUNT_ID>:dataset/default"}}'
    ```

3. GPU 노드 보안그룹에서 수집기 보안그룹의 `9400`, `9100` 인바운드를 허용합니다.

**방법 2: CloudWatch Agent → CloudWatch**

각 GPU 노드의 CloudWatch Agent에 OpenTelemetry 설정을 추가(append)합니다. 기존 Classic 설정(CPU, 메모리, 디스크)은 그대로 유지됩니다.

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

인스턴스 역할에 `cloudwatch:PutMetricData` 권한(`CloudWatchAgentServerPolicy`)이 필요합니다.

**조회와 알림**

- CloudWatch 콘솔 **Query Studio** 에서 PromQL로 조회합니다. 예: `DCGM_FI_DEV_XID_ERRORS > 0`
- 같은 PromQL 쿼리로 알람을 만들고, 알람 액션을 SNS에 연결합니다. 2장의 권장 알림을 기준으로 등록합니다.

### 조합 B — AMP + AMG

1. AMP 워크스페이스를 만듭니다.
2. 조합 A 방법 1과 같은 `scrape-config.yaml`로 관리형 수집기를 만들고, 목적지만 AMP로 지정합니다.

    ```bash
    aws amp create-scraper \
      --alias gpu-metrics-scraper \
      --source '{"vpcConfiguration":{"subnetIds":["<subnet-az1>","<subnet-az2>"],"securityGroupIds":["<sg-id>"]}}' \
      --scrape-configuration configurationBlob=$(base64 -w 0 scrape-config.yaml) \
      --destination '{"ampConfiguration":{"workspaceArn":"arn:aws:aps:<REGION>:<ACCOUNT_ID>:workspace/<WORKSPACE_ID>"}}'
    ```

3. AMG 워크스페이스에서 AMP를 데이터 소스로 추가하고, **Dashboards → Import → `12239`**(NVIDIA DCGM Exporter 대시보드)를 가져옵니다.
4. 2장의 권장 알림을 AMP 알림 규칙으로 등록하고, Alertmanager 수신처로 SNS를 연결합니다.

### 공통 — 로그 수집

CloudWatch Agent 설정에 커널 로그(`/var/log/kern.log` 등)를 CloudWatch Logs로 보내는 항목을 추가합니다. 로그 그룹에서 `xid`로 검색하거나 지표 필터로 알람을 만들 수 있습니다.


## 7. 비용

각 서비스는 과금 기준이 다릅니다. 최신 단가는 공식 요금 페이지에서 확인하고, 실제 규모로 하루 정도 수집해 본 뒤 사용량으로 산정하는 것을 권장합니다.

| 구성 요소 | 과금 기준 |
| --- | --- |
| CloudWatch OTel 메트릭 | 수집한 OTLP 데이터 크기(압축 전). 15개월 저장 포함, 콘솔 조회 무료, PromQL API 조회는 스캔한 샘플 수 기준 |
| AMP | 수집 샘플 수(구간별 단가), 조회 샘플 수, 저장량 |
| 관리형 수집기 | 시간당 요금 + 목적지(CloudWatch 또는 AMP)의 수집 요금 |
| AMG | 워크스페이스당 활성 사용자 수 (Editor·Admin \$9, Viewer \$5 / 월) |
| 직접 구축 | EC2·EBS 비용 + 운영 인력 |

비용을 줄이려면 필요한 DCGM 지표만 수집 목록(`--collectors` CSV)에 남기고, 수집 주기를 늘립니다.


## 관련 가이드

| 가이드 | 내용 |
| --- | --- |
| [vLLM 모니터링](monitoring-scaling.md) | 서빙 지표(TTFT, TPOT, 큐 길이)와 오토스케일링 |
| [Capacity 모니터링](cb-monitoring-system.md) | Capacity Block 가용량 자동 모니터링 |


## 참고 링크

| 자료 | URL |
| --- | --- |
| re:Post: GPU Observability with DCGM Exporter | [Article](https://repost.aws/articles/ARV25G3sFNRVKZLSq8h5fHCA/beyond-cloudwatch-gpu-observability-for-training-and-inference-workloads-with-nvidia-dcgm-exporter) |
| re:Post: CloudWatch Now Speaks PromQL | [Article](https://repost.aws/articles/AR3qH9zynbTNCE9yY2IKTmdQ/cloudwatch-now-speaks-promql-do-you-still-need-prometheus) |
| CloudWatch Agent: DCGM 지표를 OpenTelemetry로 전송 | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-Agent-appending-OpenTelemetry-config-dcgm.html) |
| CloudWatch: VPC 연결 관리형 수집기 | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/managed-prometheus-collectors-vpc-setup.html) |
| CloudWatch: PromQL로 지표 조회 | [User Guide](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-PromQL.html) |
| AMP 관리형 수집기 (블로그) | [Blog](https://aws.amazon.com/blogs/mt/simplifying-prometheus-metrics-collection-across-your-aws-infrastructure/) |
| NVIDIA DCGM Exporter | [GitHub](https://github.com/NVIDIA/dcgm-exporter) |
| NVIDIA DCGM Grafana 대시보드 | [12239](https://grafana.com/grafana/dashboards/12239) |
| AMP 요금 | [Pricing](https://aws.amazon.com/prometheus/pricing/) |
| AMG 요금 | [Pricing](https://aws.amazon.com/grafana/pricing/) |
| CloudWatch 요금 | [Pricing](https://aws.amazon.com/cloudwatch/pricing/) |

---

*Author: Suji Lee · Accelerated Compute GTM SSA, AWS Korea*
