# Standard 모드 매뉴얼: Auto Mode 없이 Nitro Sandbox 쓰기

기본 데모는 **EKS Auto Mode**를 씁니다. Auto Mode에는 Nitro Sandbox 런타임이 기본으로 들어 있기 때문입니다.
이 문서는 **Standard 모드**(Managed Node Group을 직접 운영하는 일반적인 EKS)에서 같은 샌드박스를 쓰는 방법을 설명합니다.
아래 절차는 실제로 테스트했습니다(맨 아래 [검증 결과](#검증-결과) 참고).

---

## 1. Auto Mode와 무엇이 다른가?

| 항목 | Auto Mode | Standard 모드 |
|---|---|---|
| `isolated-sandbox` RuntimeClass | 기본 제공 | **직접 생성** (`infra/standard/runtimeclass.yaml`) |
| 노드 | 샌드박스 파드를 띄우면 지원 노드가 자동 생성 | **커스텀 AMI + 전용 노드 그룹**을 직접 만듦 |
| 노드 AMI | AWS 관리 | **직접 빌드** (`infra/standard/ami/build-ami.sh`) |
| Nitro Enclaves | 자동 | Launch Template에 **`EnclaveOptions.Enabled=true`** 필수 |
| Pod Identity Agent | 내장 | **애드온 설치** (`eks-pod-identity-agent`) |
| 네트워크 정책 | `ConfigMap`으로 켬 | **VPC CNI 애드온 설정** `enableNetworkPolicy: "true"` |
| DNS 기반 egress (`domainNames`) | **지원** | **적용되지 않음** (CRD는 받아주지만 도메인 허용이 동작하지 않음) → **Bedrock VPC 엔드포인트**로 대체 |
| AMI 업데이트 | AWS가 처리 | 새 런타임/게스트 이미지가 나오면 **직접 재빌드** |
| 비용 | EC2 + Auto Mode 수수료 | EC2만 (대신 운영 부담) |

**결론**: 기능은 같고, Standard 모드는 **노드 이미지를 직접 책임지는 대신** 세밀하게 통제할 수 있습니다.
(예: 사내 표준 AMI, 보안 에이전트 설치, 커널 버전 고정, Auto Mode 수수료 절감)

---

## 2. 샌드박스 노드에 필요한 구성 요소

```
┌──────────────────────── EC2 인스턴스 (Nitro Enclaves 활성화) ─────────────────────────┐
│  호스트 커널 6.18.51+ (nitro_enclaves 드라이버 확장)   부팅 인자 nitro_enclaves.mempool │
│                                                                                      │
│  kubelet ──▶ cri-proxy ──▶ containerd ──▶ containerd-shim-nitro-sandbox-v2           │
│              (샌드박스 슬롯 수를                         │                            │
│               노드 용량으로 광고)                        ▼                            │
│                                         Firecracker + jailer ──▶ ┌── Nitro Sandbox ──┐│
│                                                                   │ 게스트 커널 (EIF) ││
│                                                                   │ nitro-sandbox-agent││
│                                                                   │ 컨테이너들         ││
│                                                                   └───────────────────┘│
└──────────────────────────────────────────────────────────────────────────────────────┘
```

| 구성 요소 | 역할 | 출처 |
|---|---|---|
| **호스트 커널 6.18.51 이상** | Nitro Sandbox용 `nitro_enclaves` 드라이버 확장 | AL2023 `kernel6.18` 패키지 |
| **`nitro_enclaves.mempool=95%-1G`** | 부팅 시 샌드박스용 메모리 풀 예약. 없으면 샌드박스가 시작되지 않음 | `grubby` 부팅 인자 |
| **Firecracker / jailer v1.18.0+** | microVM 모니터(VMM)와 그 격리 도구 | GitHub 릴리스 (sha256 검증) |
| **`containerd-shim-nitro-sandbox-v2`** | containerd 런타임 shim. 같은 바이너리가 `cri-proxy`로도 동작 | AWS 서명 번들 (S3 `amazon-eks`) |
| **게스트 이미지 (EIF + disk)** | 샌드박스 안에서 부팅할 커널과 루트 파일시스템. **반드시 같은 릴리스 쌍** | AWS 서명 번들 |
| **CRI proxy (systemd)** | kubelet과 containerd 사이에서 샌드박스 파드를 분기하고 노드의 샌드박스 슬롯을 광고 | 직접 등록 |
| **nodeadm drop-in** | containerd 런타임 핸들러 등록, `discard_unpacked_layers=false`, kubelet→cri-proxy, 노드 라벨 | `/etc/eks/nodeadm.d/10-pod-isolation.yaml` |
| **erofs-utils** | shim이 컨테이너 rootfs를 erofs 이미지로 만들 때 사용 | dnf |

**왜 nodeadm drop-in인가?** EKS AL2023 노드는 부팅할 때마다 `nodeadm`이 containerd와 kubelet 설정을 **새로 생성**합니다.
그래서 `/etc/containerd/config.toml`을 직접 고치면 사라지고, NodeConfig drop-in으로 넣어야 유지됩니다.

### 버전 맞추기 (중요)
세 가지 버전이 서로 맞아야 합니다.

| 항목 | 예시 | 확인 방법 |
|---|---|---|
| Base AMI | `amazon-eks-node-al2023-x86_64-standard-1.36-v20261210` | SSM 파라미터 |
| Kubernetes 패치 버전 | `1.36.7` | AMI 설명의 `k8s: 1.36.7` |
| 번들 날짜 | `2026-12-10` | AMI 이름의 `v20261210` |

번들 위치: `s3://amazon-eks/<k8s 패치 버전>/<번들 날짜>/nitro-sandboxes-runtime/...`, `.../nitro-sandbox-guest/...`
`build-ami.sh`가 Base AMI에서 이 값을 자동으로 계산합니다.

---

## 3. 절차

### 3-1. 클러스터 생성
```bash
./infra/standard/create-cluster.sh
```
- `infra/standard/cluster.yaml`: K8s 1.36, 애드온(vpc-cni + 네트워크 정책, coredns, kube-proxy, **eks-pod-identity-agent**), 일반 노드 그룹 `system`(m6i.large 1대)
- **Elastic IP 한도(리전당 기본 5개)**에 걸리면 새 VPC의 NAT Gateway를 만들지 못합니다. 그럴 땐 기존 eksctl 클러스터의 VPC를 재사용하세요.
  ```bash
  REUSE_VPC_OF_CLUSTER=agentic-ops ./infra/standard/create-cluster.sh
  ```

### 3-2. 샌드박스 AMI 빌드 (약 10~15분)
```bash
./infra/standard/ami/build-ami.sh
```
자동으로 수행하는 일:
1. EKS 최적화 AL2023 AMI로 빌드 인스턴스(`m6i.xlarge`, **Nitro Enclaves 활성화**)를 실행합니다.
2. **SSM**으로 `install-nitro-sandbox.sh`를 실행합니다. SSH 키와 인바운드 포트가 필요 없습니다.
3. **재부팅 후 검증**: 커널 버전, mempool 부팅 인자, `/dev/nitro_enclaves`, cri-proxy, Firecracker
4. 정리(cloud-init, SSH 호스트 키, machine-id 등) → AMI 생성 → 빌드 인스턴스 종료
5. AMI ID를 `infra/standard/.ami-id`에 저장합니다.

빌드 인스턴스는 인터넷이 되는 퍼블릭 서브넷이 필요합니다. 기본값은 이 데모가 만든 eksctl VPC의 퍼블릭 서브넷이고, `BUILDER_SUBNET_ID`로 직접 지정할 수도 있습니다.

> 공식 대안: [awslabs/amazon-eks-ami](https://github.com/awslabs/amazon-eks-ami)의 Packer 템플릿에 `install-pod-isolation.sh` 프로비저너가 있습니다. 이 데모의 설치 스크립트는 그 프로비저너를 Packer 없이 실행할 수 있게 옮긴 것입니다.

### 3-3. 샌드박스 노드 그룹 + RuntimeClass
```bash
CLUSTER_NAME=agentic-ops-std ./infra/standard/create-sandbox-nodegroup.sh
```
- Launch Template: 커스텀 AMI, `m6i.xlarge`, **`EnclaveOptions.Enabled=true`**, IMDSv2, 클러스터 조인용 **NodeConfig 사용자 데이터**
  - 커스텀 AMI를 쓰면 EKS가 부트스트랩 설정을 자동으로 넣어주지 않으므로, 클러스터 이름·엔드포인트·CA·서비스 CIDR을 직접 넣습니다.
- 노드 그룹 `sandbox`: `system` 노드 그룹의 IAM 역할과 프라이빗 서브넷 재사용
- `runtimeclass.yaml` 적용: `nodeSelector: eks.amazonaws.com/nitro-sandbox=true`(AMI가 붙이는 라벨), 파드당 오버헤드(메모리 256Mi + 샌드박스 슬롯 1)

확인:
```bash
kubectl get nodes -l eks.amazonaws.com/nitro-sandbox=true \
  -o custom-columns='NAME:.metadata.name,SLOTS:.status.allocatable.eks\.amazonaws\.com/nitro-sandbox'
```

### 3-4. Bedrock VPC 엔드포인트 (Standard 모드 전용)
```bash
CLUSTER_NAME=agentic-ops-std ./infra/standard/create-bedrock-endpoint.sh
```
에이전트의 네트워크 정책은 Bedrock을 **도메인 이름**(`bedrock-runtime.<리전>.amazonaws.com`)으로 허용합니다.
그런데 이런 **DNS 기반 egress 필터링은 EKS Auto Mode 기능**이라, Standard 클러스터에서는 IP 규칙만 동작하고 도메인 규칙으로는 Bedrock에 연결되지 않습니다(테스트에서 TCP 타임아웃으로 확인).

해결책은 **인터페이스 VPC 엔드포인트(PrivateLink)**입니다.
- Private DNS를 켜면 `bedrock-runtime` 도메인이 **VPC 안의 사설 IP**로 해석됩니다.
- 네트워크 정책에 이미 있는 "VPC CIDR:443 허용" IP 규칙만으로 Bedrock에 연결됩니다.
- 파드는 여전히 **인터넷으로 나가는 경로가 전혀 없습니다**. 오히려 Auto Mode보다 더 엄격한 구성입니다.
- 비용: 엔드포인트 AZ당 시간 요금 + 데이터 처리 요금

### 3-5. 앱과 에이전트 배포 (Auto Mode와 동일)
```bash
export CLUSTER_NAME=agentic-ops-std
./scripts/03-deploy-app.sh
./scripts/04-deploy-agent.sh
./scripts/05-inject-fault.sh oom
./scripts/06-watch.sh
```
에이전트 매니페스트는 **바꾸지 않습니다**. `runtimeClassName: isolated-sandbox`가 RuntimeClass의 nodeSelector를 통해 자동으로 샌드박스 노드에 배치됩니다.

### 3-6. 정리
```bash
./infra/standard/cleanup-standard.sh    # VPC 엔드포인트, 노드 그룹, Launch Template, 클러스터, AMI+스냅샷, IAM
```
VPC를 재사용했다면 **Standard 클러스터를 먼저** 지우고, 그다음 Auto Mode 클러스터(`scripts/99-cleanup.sh`)를 지우세요.

---

## 4. 문제 해결

| 증상 | 원인 | 해결 |
|---|---|---|
| 샌드박스 파드 `Pending`, `Insufficient eks.amazonaws.com/nitro-sandbox` | 노드가 샌드박스 슬롯을 광고하지 않음 | Launch Template의 `EnclaveOptions.Enabled=true`, 지원 인스턴스 타입(`*.large` 대부분 불가), cri-proxy 상태 확인 |
| `NodeAffinity` 오류 | 노드에 `eks.amazonaws.com/nitro-sandbox=true` 라벨이 없음 | AMI의 nodeadm drop-in 확인 |
| 샌드박스 시작 실패 (mempool) | 부팅 인자 누락 | `cat /proc/cmdline`에서 `nitro_enclaves.mempool` 확인 |
| `failed to create TAP device` | `tun` 모듈 미로드 | `/etc/modules-load.d/nitro-sandbox.conf` |
| 컨테이너 시작 시 ENOENT | `erofs-utils` 없음 | `dnf install erofs-utils` |
| 게스트 부팅 실패 | EIF와 disk 이미지 릴리스 불일치 | 같은 번들에서 두 파일을 함께 받기 |
| 에이전트가 Bedrock에 연결하지 못함 (타임아웃) | Standard 모드에서는 `domainNames` 규칙이 적용되지 않음 | `create-bedrock-endpoint.sh`로 VPC 엔드포인트 생성 |
| `Cross-account pass role is not allowed` | 노드 그룹 생성 시 역할 ARN이 비어 있음 | `system` 노드 그룹 이름과 조회 결과 확인 |
| Pod Identity 자격 증명 없음 | 연결 직후 생성된 파드 | 파드 재시작 (웹훅 반영 지연) |
| 노드가 클러스터에 조인하지 않음 | 커스텀 AMI라 부트스트랩 정보 없음 | Launch Template 사용자 데이터의 NodeConfig 확인 |

노드 디버깅(SSH 없이):
```bash
aws ssm start-session --target <instance-id>
sudo systemctl status cri-proxy kubelet
sudo journalctl -u cri-proxy -n 50
```

---

## 검증 결과

테스트 환경: 2026-12-14, `ap-northeast-2`, 클러스터 `agentic-ops-std` (Kubernetes 1.36.7), Auto Mode 클러스터의 VPC 재사용

### AMI 빌드 (`build-ami.sh`)
| 항목 | 값 |
|---|---|
| Base AMI | `amazon-eks-node-al2023-x86_64-standard-1.36-v20261210` (k8s 1.36.7) |
| 번들 | `s3://amazon-eks/1.36.7/2026-12-10/` |
| 호스트 커널 | `6.18.65-133.194.amzn2023` (6.18.51 이상 조건 충족) |
| 부팅 인자 | `nitro_enclaves.mempool=95%-1G` ✅ |
| `/dev/nitro_enclaves` | ✅ 있음 |
| shim | `containerd-shim-nitro-sandbox-v2 0.1.4682.0` |
| Firecracker | v1.18.0 (sha256 검증) |
| 게스트 이미지 | `latest.eif` + `latest-disk.img` (sha256 검증) |

### 클러스터와 노드
```
$ kubectl get runtimeclass                 # 클러스터 생성 직후
No resources found                         # ← Standard 모드에는 RuntimeClass가 없음 (직접 생성 필요)

$ kubectl get nodes -l eks.amazonaws.com/nitro-sandbox=true ...
NAME                                                 TYPE         SANDBOX_SLOTS
ip-192-168-132-119.ap-northeast-2.compute.internal   m6i.xlarge   20      # ← 4 vCPU x 5
```

### 샌드박스 격리
```
pod:  product_name=m6i.enclave  uptime=20.32s  kernel=6.18.65     # 샌드박스 VM, 파드와 함께 부팅
node: m6i.xlarge  kernel=6.18.65-133.194.amzn2023  containerd 2.3.7
```

### 방어 계층 (VPC 엔드포인트 적용 후)
| 시도 | 결과 |
|---|---|
| DNS `bedrock-runtime...` | `192.168.145.198` (VPC 사설 IP) |
| Bedrock 호출 | ✅ 허용 |
| K8s API | ✅ 허용 |
| `https://example.com` | 🚫 Network is unreachable |
| S3 (다른 AWS API) | 🚫 timeout |
| shop secrets | 🚫 403 Forbidden (RBAC) |

VPC 엔드포인트를 만들기 **전에는** Bedrock TCP 연결이 타임아웃됐습니다. 도메인 규칙이 적용되지 않는다는 근거입니다.

### 장애 시나리오 (OOM)
```
11:36:07 INCIDENT OPEN   CrashLoopBackOff, last exit: OOMKilled (code 137)
11:36:09   tool -> list_pods / get_deployment / get_rollout_history / get_events
11:36:10   tool -> get_pod_logs previous=True
11:36:12   ACTION rollout_undo shop/shop-api rev 2 -> 1
             reason: "Rev 2 set CACHE_MAX_MB=0 (unbounded cache) with 128Mi limit -> OOMKilled CrashLoop"
11:36:13   tool -> check_rollout_status   ROLLOUT COMPLETE 2/2
11:36:49 INCIDENT CLOSE  42s, 29.4k tokens
```
**결론**: Auto Mode와 같은 에이전트 매니페스트(`runtimeClassName: isolated-sandbox`)가 Standard 모드의 커스텀 AMI 노드에서도 그대로 동작합니다.
차이는 노드 준비(AMI, Enclaves, RuntimeClass)와 Bedrock 네트워크 경로(VPC 엔드포인트)뿐입니다.
