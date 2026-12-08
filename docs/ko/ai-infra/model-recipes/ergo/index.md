---
title: Amazon Ergo 개요
description: Amazon Ergo(1.1T MoE 오픈 웨이트 모델)의 아키텍처, 체크포인트, KV 캐시 사이징, 인스턴스별 적재 가능 여부와 하드웨어별 서빙 레시피
draft: true
tags:
  - inference
  - open-weight-models
---

# Amazon Ergo 개요

[Amazon Ergo](https://aws.amazon.com/ko/products/ergo/)는 소프트웨어 엔지니어링과 에이전트 워크플로를 위한 1.1T 파라미터 MoE 오픈 웨이트 모델입니다. 이 페이지는 하드웨어와 상관없이 공통으로 필요한 모델 정보와 메모리 사이징을 다룹니다. 실행 명령과 실측 결과는 하드웨어별 레시피를 보세요.

## 셀프호스팅 관점의 특징

- **큰 모델이지만 1노드에 올라갑니다.** 총 1.1T 파라미터지만 기본 체크포인트가 MXFP4(626 GB)라 GPU 8개 1노드로 서빙할 수 있습니다. 토큰당 활성 파라미터는 55B입니다.
- **긴 컨텍스트에 비해 KV 캐시가 작습니다.** 64개 레이어 중 48개가 최근 512 토큰만 보는 슬라이딩 윈도우 어텐션이라, 1M 토큰 시퀀스의 KV가 FP8 기준 약 32 GiB입니다(2장).
- **코딩과 에이전트 작업용입니다.** 항상 reasoning을 수행하고, 전용 reasoning·tool-call 파서가 vLLM과 SGLang에 들어 있습니다.
- **투기적 디코딩 모델(DSpark)이 함께 공개됐습니다.** 코딩 과제에서 1명 기준 디코드 속도가 약 3.5배가 됩니다.
- **상업 사용, 파인튜닝, 재배포가 가능한 라이선스입니다.** 조건은 [라이선스 원문](https://huggingface.co/Amazon-FMR/Ergo/blob/main/LICENSE.md)을 확인하세요.

## 하드웨어별 레시피

<div class="grid cards" markdown>

-   :material-expansion-card:{ .lg .middle } **P6-B200**

    ---

    vLLM·SGLang 1노드 서빙. MXFP4 + DSpark 기준 KV 1,504만 토큰. 성능·정확도와 함께 4시간 soak, 프리픽스 캐시, 긴 요청 혼합 부하까지 측정했습니다.

    [:octicons-arrow-right-24: 레시피 보기](p6-b200.md)

-   :material-expansion-card-variant:{ .lg .middle } **P6-B300**

    ---

    vLLM·SGLang 1노드 서빙. KV 3,640만 토큰으로 P6-B200의 약 2.4배이고, MXFP8도 기본 설정으로 운영할 수 있습니다. MXFP4·MXFP8 비교와 P6-B200 대비 성능을 정리했습니다.

    [:octicons-arrow-right-24: 레시피 보기](p6-b300.md)

</div>

---

## 1. 모델 요약

| 항목 | 내용 |
|---|---|
| 아키텍처 | MoE Transformer, 총 1.1T 파라미터, 토큰당 55B 활성 |
| 전문가 구성 | 라우팅 전문가 256개 중 토큰당 8개 활성 + 공유 전문가 1개 |
| 레이어 / Hidden | 64개 레이어 / 8192 |
| 어텐션 | GQA(Q 헤드 64개, KV 헤드 8개, head_dim 128). **4개 레이어 중 3개는 512 토큰 슬라이딩 윈도우, 1개는 글로벌** |
| 컨텍스트 | 입력 최대 1,048,576 토큰, 출력 최대 131,072 토큰 |
| 추론 모드 | 항상 reasoning을 수행. API 응답에서 `reasoning_content`와 `content`가 분리됨 |
| 샘플링 (모델 카드) | `temperature=1.0`, `top_p=0.99` |
| 라이선스 | Amazon Ergo Open-Weights License (상업 사용, 파인튜닝, 재배포 가능. 조건은 [라이선스 원문](https://huggingface.co/Amazon-FMR/Ergo/blob/main/LICENSE.md) 확인) |

### 체크포인트

| 리포지토리 | 전문가 가중치 정밀도 | 크기 | 용도 |
|---|---|---|---|
| `Amazon-FMR/Ergo` | MXFP4 (기본) | 626 GB | **서빙 기본** |
| `Amazon-FMR/Ergo-mxfp8` | MXFP8 | 1.17 TB | 더 높은 정밀도 |
| `Amazon-FMR/Ergo-bf16` | BF16 | 2.22 TB | 파인튜닝 (1노드에 들어가지 않음) |
| `Amazon-FMR/Ergo-dspark` | BF16 (드래프트 모델) | 6 GB | DSpark 투기적 디코딩용 |

!!! note "DSpark란?"
    Ergo와 함께 공개된 투기적 디코딩(speculative decoding) 방식입니다.

    - 작은 드래프트 모델이 다음 토큰 여러 개(기본 8개)를 미리 추측합니다.
    - 본 모델이 그 토큰들을 한 번에 검증하고, 맞는 것까지만 채택합니다.
    - 검증 단계가 있어서 출력 분포는 본 모델 단독과 같도록 설계돼 있고, 속도만 빨라집니다.

    P6-B200 측정에서도 정확도 차이는 없었습니다([P6-B200 레시피](p6-b200.md) 7.2절).

---

## 2. KV 캐시 사이징

64개 레이어 중 전체 토큰을 보는 글로벌 어텐션 레이어는 16개뿐입니다. 나머지 48개는 최근 512 토큰만 유지하므로, 토큰당 KV 캐시가 작습니다.

| 항목 | 계산 | BF16 KV | FP8 KV |
|---|---|---|---|
| 토큰당 KV (노드 전체) | 16 레이어 × 2(K,V) × 8 헤드 × 128 × 바이트 | 64 KiB | 32 KiB |
| 1M 토큰 시퀀스 1개 (노드 전체) | | 약 64 GiB | 약 32 GiB |
| 슬라이딩 윈도우 레이어 (시퀀스당 고정) | 48 × 512 × 4 KiB | 약 96 MiB | 약 48 MiB |

vLLM과 SGLang 모두 슬라이딩 윈도우 레이어를 따로 관리하는 하이브리드 KV 할당을 지원하므로, 위 계산대로 KV를 잡습니다.

---

## 3. 인스턴스별 적재 가능 여부 (1노드, 8 GPU)

| 인스턴스 | GPU HBM | MXFP4 (626 GB) | MXFP8 (1.17 TB) | BF16 (2.22 TB) |
|---|---|---|---|---|
| **[p6-b200.48xlarge](p6-b200.md)** | 1,440 GB | ✅ 기본 설정으로 기동, KV 1,504만 토큰 | ⚠️ 배치를 줄여야 기동, KV 153만 토큰 | ❌ |
| **[p6-b300.48xlarge](p6-b300.md)** | 2,304 GB | ✅ 기본 설정으로 기동, KV 3,640만 토큰 | ✅ 기본 설정으로 기동, KV 2,138만 토큰 | ❌ |
| p5en.48xlarge (H200) | 1,128 GB | vLLM 레시피에 프리셋 있음 (미검증). SGLang은 MXFP4/MXFP8에 Blackwell 이상 필요 | ❌ | ❌ |

KV 토큰 수는 vLLM + DSpark + FP8 KV 기준입니다. 구성별 실측 메모리와 성능은 하드웨어별 레시피를 참고하세요.
