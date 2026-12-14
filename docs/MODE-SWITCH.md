# Auto Mode ↔ Standard 모드 전환 테스트

**질문**: 운영 중인 클러스터에서 Auto Mode를 끄거나 켜면 서비스에 장애가 나는가?
**답**: **두 방향 모두 장애가 날 수 있습니다.** 실제 테스트에서 측정한 결과는 다음과 같습니다.

| 전환 | 측정된 서비스 중단 | 되돌릴 수 있나 |
|---|---|---|
| Auto → Standard (Auto Mode 끄기) | **끄는 즉시 LB 삭제 → 다시 켤 때까지 계속 중단** (이번 테스트 9분 14초) | 다시 켜면 LB가 새로 생기지만 **DNS 이름이 바뀜** |
| 노드 drain (양방향, PDB 적용) | **6~23초 중단** | 해당 없음 |
| Standard → Auto (Auto Mode 켜기) | 켜는 동작 자체로는 중단 없음 | 쉬움 |

> 테스트 환경: 2026-12-14, `ap-northeast-2`, EKS 1.36, 클러스터 `agentic-ops-switch`(테스트 후 삭제).
> 재현 스크립트: [`tests/mode-switch/`](../tests/mode-switch/)

---

## 1. 테스트 방법

### 측정 대상 워크로드 (`tests/mode-switch/workloads.yaml`)
| 워크로드 | 확인하려는 것 |
|---|---|
| `web` Deployment 3개 + **PDB (minAvailable 2)** | 노드 이동 중 무중단이 되는가 |
| `web-auto-nlb` (`loadBalancerClass: eks.amazonaws.com/nlb`) | Auto Mode가 관리하는 LB의 운명 |
| `web-default-lb` (클래스 지정 없음) | 클래스가 없으면 누가 관리하는가, 살아남는가 |
| `datastore` StatefulSet + **Auto Mode EBS** (`ebs.csi.eks.amazonaws.com`) | 볼륨과 데이터가 남는가, 다른 노드로 옮겨지는가 |
| `sandbox-probe` (`runtimeClassName: isolated-sandbox`) | Nitro Sandbox RuntimeClass와 파드의 운명 |

### 측정 도구
- **`probe.sh`**: 로컬 PC에서 두 LB로 HTTP 요청을 보내 성공/실패를 기록합니다(약 1~2초 간격, 총 1,095회). LB 주소가 바뀌면 따라갑니다.
- **`snapshot.sh`**: 15초마다 노드 목록(compute-type 포함)과 파드 배치를 기록합니다.

### 절차: AWS 권장 방식인 "준비된 전환"
```
[Auto Mode] ─A 기록─▶ B 애드온+MNG 추가 ─▶ C Auto 노드 drain ─▶ D Auto Mode 끄기 ─▶ E 확인
                                                                                        │
[Auto Mode] ◀─I MNG 삭제── H MNG drain ◀── G 확인 ◀── F Auto Mode 켜기 ◀──────────────────┘
```

---

## 2. 타임라인 (UTC)

| 시각 | 단계 | 사건 | 서비스 |
|---|---|---|---|
| 13:20 | A | Auto Mode 기준 상태 기록. 애드온은 `metrics-server` 하나뿐 | ✅ |
| 13:20~13:24 | B | vpc-cni, kube-proxy, pod-identity-agent, coredns 애드온과 MNG(m6i.large ×2) 추가 | ✅ 실패 0회 |
| 13:24:06 | C | Auto Mode 노드 cordon + drain | ⚠️ **7초 / 23초 중단** |
| 13:24~13:25 | C | **Auto Mode가 새 노드를 계속 띄움** (drain된 파드를 받으려고) | |
| 13:25:34 | D | **Auto Mode 끄기 요청** | |
| 13:25:48 | D | **두 LB 모두 응답 없음** | ❌ 중단 시작 |
| 13:26:02 | D | **Auto Mode 노드 전부 종료** (요청 후 28초) | ❌ |
| 13:26:53 | D | 끄기 완료 (`Successful`, 약 80초) | ❌ |
| 13:28:43 | F | **Auto Mode 다시 켜기 요청** | ❌ |
| 13:30:40 | F | Service에 **새 LB 주소**가 나타남 | ❌ |
| 13:31:00 | F | Auto Mode 노드 다시 생성 | ❌ |
| 13:31:20 | F | 켜기 완료 (`Successful`, 약 2분 40초) | ❌ |
| 13:35:02 | G | **새 LB가 처음으로 응답** | ✅ 복구 (총 **9분 14초** 중단) |
| 13:37:20 | H | MNG cordon + drain → 파드가 Auto Mode 노드로 이동 | ⚠️ **6초 / 11초 중단** |
| 13:38:04 | H | 샌드박스 파드가 **약 12분 만에** 다시 생성됨 | |
| 13:43 | I | MNG 삭제. Auto Mode 노드만 남아 처음 상태로 돌아옴 | ✅ |

---

## 3. 발견 사항

### 🔴 발견 1. Auto Mode를 끄면 LB가 즉시 삭제되고, 다시 켜면 DNS 이름이 바뀐다
```
끄기 전 : k8s-switchte-webauton-36ed55391e-92860adffc4d57e0.elb.ap-northeast-2.amazonaws.com
다시 켠 뒤: k8s-switchte-webauton-36ed55391e-e7b21531ef7474e4.elb.ap-northeast-2.amazonaws.com
```
- 끄기를 요청하고 **14초 만에** 외부 요청이 실패하기 시작했습니다.
- **클래스를 지정하지 않은 Service(`web-default-lb`)도 Auto Mode가 가져가서 NLB를 만들었고**, 같이 삭제됐습니다. "클래스를 안 쓰면 안전하다"는 가정은 틀립니다.
- LB가 AWS에서 삭제된 뒤에도 **Service의 `EXTERNAL-IP`에는 예전 주소가 그대로 남아 있었습니다.** `kubectl get svc`만 보면 정상처럼 보여요.
- 다시 켜면 LB 이름은 같지만 **DNS 이름의 뒷부분이 바뀝니다.** Route 53 레코드나 외부 시스템이 LB 주소를 직접 쓰고 있다면 모두 고쳐야 합니다.
- 새 LB가 생성되고 실제로 응답하기까지 **약 4분 20초**가 걸렸습니다(13:30:40 → 13:35:02).

**대응**: 끄기 전에 AWS Load Balancer Controller를 설치하고 Service를 그쪽 클래스(`service.k8s.aws/nlb`)로 옮겨 **새 LB가 트래픽을 받는 것을 확인한 뒤** 끄세요. DNS는 LB 주소를 직접 쓰지 말고 Route 53 별칭(alias)이나 CNAME으로 한 단계 감싸 두면 교체가 쉬워집니다.

### 🔴 발견 2. NodePool이 살아 있으면 drain해도 Auto Mode 노드가 다시 생긴다
- Auto Mode 노드를 cordon/drain하자 **Auto Mode가 새 노드(`c5a.xlarge`, `c5a.large`)를 연달아 띄웠습니다**. 쫓겨난 파드 중 일부가 그 노드로 다시 갔어요.
- 그래서 끄기 직전까지 **web 1개, 샌드박스, datastore가 Auto Mode 노드에 남아 있었습니다.**

**대응**: drain하기 전에 NodePool이 새 노드를 만들지 못하게 막아야 합니다. 예를 들어 NodePool의 `limits`를 0으로 줄이거나, 옮길 워크로드에 MNG 노드를 가리키는 `nodeSelector`를 지정하세요.

### 🔴 발견 3. Auto Mode EBS 볼륨은 Auto Mode 노드에 묶여 있다
```json
PV nodeAffinity: { "eks.amazonaws.com/compute-type": In ["auto"], "topology.kubernetes.io/zone": In ["ap-northeast-2a"] }
```
- `datastore`는 **MNG 노드로 옮겨갈 수 없어서** Auto Mode를 끄는 동안 계속 `Pending`이었습니다(중단 약 10분).
- 끈 뒤에도 **EBS 볼륨 자체는 삭제되지 않았습니다**(`available`). 문서 내용과 같습니다.
- 다시 켜자 같은 볼륨이 붙었고 **데이터가 그대로였습니다**: `94 lines already on the volume, first line: 2026-12-14T13:17:41Z`

**대응**: Standard 모드로 갈 거라면 끄기 전에 EBS를 일반 EBS CSI(`ebs.csi.aws.com`)로 옮겨야 합니다(PV를 `Retain`으로 바꾸고 정적 PV로 다시 연결, 또는 AWS Labs의 `eks-auto-mode-ebs-migration-tool`). 앱을 멈추고 백업한 뒤 진행해야 합니다.

### 🔴 발견 4. Auto Mode를 끄면 Nitro Sandbox RuntimeClass가 삭제되고, 복구가 늦다
```
끈 뒤:      pods "sandbox-probe-..." is forbidden: pod rejected: RuntimeClass "isolated-sandbox" not found
다시 켠 뒤: RuntimeClass는 바로 다시 생김 (13:31경)
           하지만 ReplicaSet이 파드를 다시 만든 건 13:38:04  ← 처음 실패 후 약 12분 뒤
```
- `isolated-sandbox`와 `confidential-sandbox` RuntimeClass는 **Auto Mode가 소유**합니다. 끄면 사라지고, 켜면 다시 생깁니다. **이 동작은 AWS 문서에 없고 이번 테스트로 확인한 것입니다.**
- RuntimeClass가 없는 동안 파드 생성이 **거부**됩니다. 그러면 ReplicaSet 컨트롤러가 재시도 간격을 점점 늘려서, RuntimeClass가 돌아온 뒤에도 **약 7분 동안 파드가 만들어지지 않았습니다.**

**대응**:
- Standard로 간다면 [STANDARD-MODE.md](STANDARD-MODE.md)의 샌드박스 노드 그룹(커스텀 AMI)과 `runtimeclass.yaml`을 **끄기 전에** 준비하세요.
- 다시 켠 뒤에는 `kubectl rollout restart deploy/<이름>`으로 바로 다시 만들게 하면 기다리지 않아도 됩니다.

### 🟡 발견 5. PDB가 있어도 drain 중에 몇 초~수십 초 중단이 생긴다
| drain | web-auto-nlb | web-default-lb |
|---|---|---|
| Auto 노드 drain (C) | 1초 + 7초 | 1초 + 23초 |
| MNG drain (H) | 6초 | 11초 |
- PDB 덕분에 **파드는 항상 2개 이상 Running**이었지만, 외부 요청은 실패했습니다.
- 원인은 **NLB 대상 등록 지연**으로 보입니다. 새 파드가 NLB 대상으로 등록되고 헬스체크를 통과하기 전에 기존 파드가 대상에서 빠져서 공백이 생긴 것입니다.

**대응** (일반적인 완화책이며 이번에는 테스트하지 않음): 컨테이너에 `preStop` sleep과 넉넉한 `terminationGracePeriodSeconds`를 주어 대상에서 빠지는 동안에도 요청을 처리하게 하세요. 노드는 한 대씩 천천히 drain하고, 레플리카 여유를 더 두세요.

### 🟢 발견 6. 준비 단계(애드온과 MNG 추가)는 중단 없이 가능하다
- 단계 B 동안 외부 요청 **360번 중 실패 0번**이었습니다.
- EKS 애드온 DaemonSet(aws-node, kube-proxy, pod-identity-agent)은 **MNG 노드에만** 배치됐습니다(Auto Mode 노드는 제외).
- 다만 **CoreDNS 파드 하나는 Auto Mode 노드에 배치**됐습니다. 끄기 전에 MNG 쪽에서 충분히 떠 있는지 확인해야 합니다.
- 끈 뒤 MNG 노드에서 클러스터 DNS(`kube-dns` 10.100.0.10)는 정상 동작했습니다.

### 🟢 발견 7. 끄기와 켜기 작업 자체는 빠르다
| 작업 | 소요 시간 |
|---|---|
| Auto Mode 끄기 (`update-cluster-config`) | 약 80초. 노드는 28초 안에 모두 종료 |
| Auto Mode 켜기 | 약 2분 40초. 첫 노드는 2분 17초 뒤 |

빠르다는 게 오히려 위험합니다. **실수로 끄면 되돌릴 틈 없이 바로 장애가 납니다.**

---

## 4. 운영 환경 체크리스트

### Auto → Standard (끄기) 전에
- [ ] **스테이징에서 먼저 이 절차를 그대로 실행**해 보기 (`tests/mode-switch/`)
- [ ] 가능하면 **새 Standard 클러스터로 트래픽을 옮기는 블루/그린** 방식을 먼저 검토하기
- [ ] 애드온 설치: vpc-cni, kube-proxy, coredns, eks-pod-identity-agent (+ EBS CSI, LB Controller)
- [ ] MNG 준비, **CoreDNS가 MNG에서 충분히 실행 중**인지 확인
- [ ] **NodePool이 새 노드를 못 만들게** 한 뒤 Auto Mode 노드 drain
- [ ] **LB 이전**: LB Controller로 새 LB를 만들고, 트래픽 전환을 확인하고, DNS를 바꾸기
- [ ] **EBS 이전**: 일반 EBS CSI로 옮기기 (앱 중지와 백업)
- [ ] **Nitro Sandbox**: 샌드박스 노드 그룹(커스텀 AMI)과 RuntimeClass를 먼저 준비
- [ ] Auto Mode 노드에 **아무 파드도 남지 않은 것**을 확인한 뒤 끄기
- [ ] 끈 뒤 보안 그룹이 남지 않았는지 확인

### Standard → Auto (켜기) 전에
- [ ] 클러스터 IAM 역할 정책과 `sts:TagSession` 신뢰 정책 확인, 애드온 최소 버전 확인
- [ ] 켜자마자 **새 파드가 Auto Mode 노드로 갈 수 있다**는 점을 고려하기 (taint/nodeSelector로 통제)
- [ ] 호스트에 접근하는 DaemonSet(보안·모니터링 에이전트)이 Auto Mode 노드에서 동작하는지 확인
- [ ] EBS 볼륨은 프로비저너가 달라서 옮길 수 없으니 별도 계획 세우기
- [ ] drain은 한 대씩, PDB와 `preStop`을 적용한 상태에서

---

## 5. 재현 방법

```bash
cd tests/mode-switch
eksctl create cluster -f cluster.yaml --kubeconfig /tmp/kubeconfig-switch
export KUBECONFIG=/tmp/kubeconfig-switch
kubectl apply -f workloads.yaml
./probe.sh > probe.log &          # 외부 가용성 측정
./snapshot.sh > timeline.log &    # 노드와 파드 타임라인

./10-auto-to-standard.sh A        # 기준 상태 기록
./10-auto-to-standard.sh B        # 애드온 + MNG
./10-auto-to-standard.sh C        # Auto 노드 drain
./10-auto-to-standard.sh D        # Auto Mode 끄기  ← 여기서 장애 발생
./10-auto-to-standard.sh E        # 확인
./20-standard-to-auto.sh F        # Auto Mode 켜기
./20-standard-to-auto.sh G        # 확인
./20-standard-to-auto.sh H        # MNG drain
./20-standard-to-auto.sh I        # MNG 삭제

kubectl delete namespace switch-test && kubectl delete storageclass auto-ebs
eksctl delete cluster --name agentic-ops-switch --region ap-northeast-2
```
비용: 약 1시간에 $1 안팎 (EKS, EC2, NLB 2개, NAT)
