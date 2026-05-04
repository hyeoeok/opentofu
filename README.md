# OpenStack VM Provisioner (OpenTofu + MinIO backend)

쿠버네티스에 Pod로 떠있는 **MinIO**를 OpenTofu의 S3 호환 backend로 사용하고,
대화형 bash 스크립트로 입력받은 값을 OpenStack provider에 전달해
**인스턴스명마다 독립된 state**를 가진 VM을 생성/삭제하는 도구입니다.

```
사용자 입력 → bash → terraform.tfvars → tofu init/plan/apply
                                          │                 │
                                          ▼                 ▼
                                       MinIO state    OpenStack APIs
                                  (vms/<name>/...)   (Glance/Nova/Cinder/Neutron)
```

---

## 1. 디렉터리 구조

```
.
├── backend.tf            # MinIO(S3) backend (key는 init 시 동적 주입)
├── providers.tf          # OpenStack provider (~> 2.1)
├── variables.tf          # 입력 변수 정의 (TLS 옵션 포함)
├── main.tf               # data 조회 + boot volume + compute + (옵션) data volume
├── outputs.tf            # 인스턴스/볼륨 ID + 입력값 echo (input_*)
├── scripts/
│   ├── create_vm.sh      # 대화형 입력 → tfvars 생성 → init/plan/apply
│   ├── delete_vm.sh      # MinIO 목록에서 선택 → init → destroy → state 정리
│   ├── list_vms.sh       # MinIO 의 state 목록을 표 형식으로 조회 (운영 가시성)
│   ├── _minio_s3.sh      # bash + curl + openssl로 AWS V4 서명 (MinIO API 호출)
│   └── _openstack_api.sh # bash + curl + python3로 Keystone 인증 + flavor/image/network 조회
├── openrc.sh             # OpenStack + MinIO 환경변수 (gitignore)
├── .gitignore
└── README.md
```

---

## 2. 사전 준비 (1회)

### 2-1. MinIO

1. MinIO에 state 저장용 버킷 생성 (예: `tfstate`)
2. 해당 버킷에 read/write 가능한 Access Key / Secret Key 발급
3. **API 포트** 확인 (Console 포트가 아님 — 보통 `9000` 또는 그에 매핑된 NodePort)

### 2-2. OpenStack

Glance 이미지, Nova flavor, Neutron 네트워크가 미리 등록되어 있어야 합니다.
스크립트는 모두 **이름**으로 조회하므로 정확한 문자열을 알아두세요.

```bash
openstack image   list --status active
openstack flavor  list
openstack network list --long
```

> 네트워크는 운영 환경에 따라 이름이 CIDR 문자열(`10.255.52.0/24`)인 경우도 있고
> 별도 라벨(`private`, `provider1`)인 경우도 있습니다. 위 명령 결과의
> **`Name`** 컬럼 값을 그대로 입력해야 `data.openstack_networking_network_v2`가 찾습니다.

### 2-3. 클라이언트/셸 도구

| 도구 | 용도 | 비고 |
|---|---|---|
| `tofu` ≥ 1.10.0 | IaC 실행 + S3 native lock(`use_lockfile`) | [설치](https://opentofu.org/docs/intro/install/) |
| `bash` 4+ | 스크립트 실행 | `${VAR,,}` 소문자 변환 사용 |
| `curl` | MinIO API + Keystone API 호출 | 모든 OS 기본 |
| `openssl` | MinIO V4 서명(HMAC-SHA256) | 모든 OS 기본 |
| `python3` | Keystone 응답 + Glance/Nova/Neutron 응답 JSON 파싱 | RHEL/Ubuntu 기본 |
| `awk`, `sed`, `grep`, `xxd`(또는 `od`) | 텍스트 파싱 | 기본 유틸 |

**awscli / mc / kubectl / openstack(python-openstackclient) 등 추가 클라이언트는 필요 없습니다.**
- `scripts/_minio_s3.sh`: `curl + openssl`로 AWS Signature V4 직접 구현 → MinIO API 호출
- `scripts/_openstack_api.sh`: `curl + python3`로 Keystone 토큰 발급 → Nova/Glance/Neutron API 호출

---

## 3. 환경변수 (`openrc.sh`)

스크립트 실행 전 다음을 export 합니다. 보통 `openrc.sh`에 모아두고
`source openrc.sh` 한 번에 로드합니다.

### 3-1. MinIO (S3 backend)

```bash
export MINIO_ENDPOINT="http://10.255.53.134:32009"   # MinIO API endpoint
export TF_STATE_BUCKET="tfstate"
export AWS_ACCESS_KEY_ID="<minio-access-key>"
export AWS_SECRET_ACCESS_KEY="<minio-secret-key>"
```

> OpenTofu의 `s3` backend와 자체 헬퍼(`_minio_s3.sh`) 모두 표준 AWS 환경변수
> (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`)를 사용합니다.
> MinIO는 S3 호환이므로 동일한 변수에 MinIO 키를 넣으면 됩니다.

### 3-2. OpenStack

```bash
export OS_AUTH_URL="https://keystone.<...>:5000/v3"
export OS_USERNAME="<user>"
export OS_PASSWORD="<password>"
export OS_PROJECT_NAME="<project>"
export OS_USER_DOMAIN_NAME="Default"
export OS_PROJECT_DOMAIN_NAME="Default"
export OS_REGION_NAME="RegionOne"
export OS_IDENTITY_API_VERSION=3
```

또는 `~/.config/openstack/clouds.yaml` + `OS_CLOUD=<name>` 조합도 가능.

### 3-3. 선택 환경변수

| 변수 | 기본값 | 설명 |
|---|---|---|
| `MINIO_REGION`   | `us-east-1` | MinIO V4 서명용 region. MinIO엔 의미 없으므로 그대로 두면 됨 |
| `MINIO_INSECURE` | `false`     | MinIO endpoint가 HTTPS + 자체서명 CA일 때 `true` (curl `-k`) |

#### OpenStack TLS — 자체서명 인증서를 쓴다면

OpenTofu의 OpenStack provider는 **시스템 trust store를 자동으로 사용**합니다.
사내 CA로 발급된 인증서라면 OS의 신뢰 저장소에 한 번 등록해 두는 것이 가장 깔끔합니다.

```bash
# RHEL / CentOS
sudo cp internal.pem /etc/pki/ca-trust/source/anchors/internal.crt
sudo update-ca-trust extract
```

> 빠른 우회가 필요하면 `provider "openstack" { insecure = true }` 를
> `providers.tf`에 직접 추가할 수도 있습니다(보안 약화).

---

## 4. 인스턴스 생성 (`create_vm.sh`)

```bash
source openrc.sh
./scripts/create_vm.sh
```

> 시작 시 `scripts/_openstack_api.sh` 헬퍼가 **`openrc.sh` 환경변수만 가지고 Keystone에
> 직접 토큰을 받아** Nova/Glance/Neutron API를 호출합니다. 그 결과로
> **사용 가능한 flavor / image / network 후보**를 각 prompt 직전에 자동 표시합니다.
>
> 필요 도구: `curl`, `python3` (둘 다 RHEL/Ubuntu/MINGW64 기본 제공).
> `python-openstackclient` 같은 외부 CLI는 필요 없습니다.
> Keystone이 자체서명 인증서면 `export OS_INSECURE=true` 후 실행.

스크립트가 순서대로 묻는 값:

| 입력 항목 | 설명 | 예시 |
|---|---|---|
| 인스턴스명 | OpenStack server name | `web-01` |
| Flavor명 | vCPU + Memory가 정의된 Nova flavor | `4C8M` |
| 이미지명 | Glance 이미지 이름 | `rhel_9.4` |
| 네트워크명 | Neutron 네트워크 이름 | `10.255.52.0/24` |
| Boot volume(GB) | Glance 이미지를 담을 Cinder boot volume 크기 | `50` |
| 추가 data 디스크 여부 | y/N | `y` |
| Data 디스크 크기(GB) | 위에서 y인 경우만 | `100` |
| cloud-init 파일 경로 | 미리 작성한 user-data 파일 (없으면 Enter) | `./cloud-init.yaml` |
| SSH 공개키 (위가 비었을 때만) | 경로 또는 키 문자열. 미니 cloud-config 자동 생성. (없으면 Enter, cloud-init 미사용) | `~/.ssh/id_rsa.pub` |

### cloud-init 입력 동작

1. **외부 파일 경로**를 주면 그 내용을 `user_data`로 그대로 사용 (cloud-config YAML, shell script 등 형식 무관)
2. 외부 파일을 비우면 **SSH 공개키만 받아 미니 cloud-config을 자동 생성**:
   ```yaml
   #cloud-config
   hostname: <인스턴스명>
   ssh_authorized_keys:
     - <입력한 공개키>
   ```
3. 둘 다 비우면 user_data 없이 진행 (이미지 기본 설정 그대로)

#### 외부 파일 예시 (`cloud-init.yaml`)

```yaml
#cloud-config
hostname: web-01
ssh_authorized_keys:
  - ssh-ed25519 AAAA... user@laptop
package_update: true
packages:
  - htop
  - vim
runcmd:
  - [ systemctl, enable, --now, chronyd ]
```

> `cloud-init.yaml`, `cloud-init.yml`, `*.cloud-init` 는 `.gitignore`에 등록되어 있어
> 사용자별 SSH 공개키가 우연히 커밋되지 않습니다.
> 단 `user_data` 자체는 OpenStack metadata 와 OpenTofu state(MinIO) 양쪽에 저장되니
> **PRIVATE key는 절대 넣지 마세요** — 공개키만 사용.

수행 동작:

1. 입력값으로 `terraform.tfvars` 자동 생성
2. `state-id`를 `<인스턴스명>-<UTC timestamp>-<rand4hex>` 형식으로 만들고,
   `tofu init -reconfigure` 시 backend key를
   `vms/<state-id>/terraform.tfstate` 로 주입 → **실행마다 독립된 state object**
3. `tofu plan -out=tfplan`
4. 사용자 확인(`y`) 후 `tofu apply tfplan`
5. `tofu output`으로 결과(인스턴스 ID, IP, 볼륨 ID) + 이번 실행의 `state-id` 출력
   → 나중에 `delete_vm.sh`에서 같은 이름 중 어느 것을 지울지 식별하는 키

### 전체 흐름도

```mermaid
flowchart TD
    start([bash scripts/create_vm.sh]) --> envCheck["require_env<br/>MINIO_*, AWS_*, OS_*"]
    envCheck --> toolCheck["검증: tofu, curl, openssl, python3"]
    toolCheck --> srcOs["source _openstack_api.sh"]

    srcOs --> osAuth{"os_auth<br/>(Keystone POST)"}
    osAuth -->|실패| skipList["WARN<br/>후보 자동표시 skip<br/>HAS_OS_API=0"]
    osAuth -->|성공| listAll["os_list_flavors<br/>os_list_images<br/>os_list_networks<br/>(캐싱)"]
    skipList --> promptName
    listAll --> promptName

    promptName["prompt: 인스턴스명"]
    promptName --> showF["show_options flavor"]
    showF --> promptFlavor["prompt: flavor명"]
    promptFlavor --> showI["show_options image"]
    showI --> promptImage["prompt: 이미지명"]
    promptImage --> showN["show_options network"]
    showN --> promptNet["prompt: 네트워크명"]
    promptNet --> promptBoot["prompt: boot volume GB"]
    promptBoot --> dataQ{"추가 data 디스크?"}
    dataQ -->|y| promptData["prompt: data 크기 GB"]
    dataQ -->|N| ciStart
    promptData --> ciStart

    ciStart["prompt: cloud-init 파일 경로"]
    ciStart -->|입력됨| readCi["cat 파일 → USER_DATA"]
    ciStart -->|비어있음| sshQ["prompt: SSH 공개키<br/>경로 또는 문자열"]
    sshQ -->|입력됨| genCfg["미니 cloud-config 생성<br/>hostname + ssh_authorized_keys"]
    sshQ -->|비어있음| noUd[USER_DATA 비움]
    readCi --> mkStateId
    genCfg --> mkStateId
    noUd --> mkStateId

    mkStateId["STATE_ID =<br/>safe_name-UTCtime-rand4hex"]
    mkStateId --> writeTfvars["terraform.tfvars 작성<br/>USER_DATA 있으면 -EOT 블록"]
    writeTfvars --> initStep["tofu init -reconfigure<br/>key=vms/STATE_ID/terraform.tfstate"]
    initStep --> planStep["tofu plan -out=tfplan"]
    planStep --> confirm{"위 계획대로? y/N"}
    confirm -->|N| canceled["취소, tfplan 정리, exit 0"]
    confirm -->|y| applyStep["tofu apply tfplan"]
    applyStep --> outputs["tofu output<br/>+ STATE_ID 안내"]
    outputs --> done([끝])
    canceled --> done
```

핵심 분기 3가지:

- Keystone 인증 실패 → 후보 자동표시만 skip, 입력은 그대로 진행
- cloud-init 입력 우선순위 → 파일 → SSH 키 fallback → 둘 다 비우면 user_data 없음
- plan 확인 → `y` 만 apply, 그 외는 모두 취소

### 같은 인스턴스명을 여러 번 만들면?

가능합니다. OpenStack은 동일 이름의 VM을 허용하고, 우리 도구도 매번 unique한
`state-id`를 만들기 때문에 서로 간섭 없이 독립적으로 만들어지고 관리됩니다.

```
1회차: instance_name=web-01 → state id: web-01-20250504-150214-3f9a → UUID-A
2회차: instance_name=web-01 → state id: web-01-20250504-153012-7c81 → UUID-B
```

> 입력값(flavor/이미지/네트워크/볼륨 크기 + 인스턴스명)은 `outputs.tf`의
> `input_*` outputs를 통해 각 state에 함께 보존됩니다 → `delete_vm.sh`가 자동 복원.

---

## 5. 인스턴스 삭제 (`delete_vm.sh`)

```bash
source openrc.sh
./scripts/delete_vm.sh
```

수행 동작:

1. **MinIO API에 직접 V4 서명 호출** (`scripts/_minio_s3.sh`) 하여
   `s3://${TF_STATE_BUCKET}/vms/` 아래 **state-id 목록**을 가져와 번호와 함께 출력
2. 사용자가 번호 또는 state-id로 삭제 대상 선택
3. 해당 state key (`vms/<state-id>/terraform.tfstate`) 로 backend init
4. state 안의 `input_*` outputs에서 **OpenStack 인스턴스명, flavor/이미지/네트워크/볼륨 크기**를
   **자동으로 복원** → 사용자에게 다시 묻지 않음
   - state에 outputs가 없는 구버전 state라면 prompt로 fallback 입력
5. 삭제 대상 정보(state-id + 실제 인스턴스명 + 변수들) 출력 후
   최종 확인(`yes` 정확히 입력) → `tofu destroy`
6. (선택) MinIO의 state object(`vms/<state-id>/`)도 함께 정리할지 묻고, 동의 시
   같은 V4 서명 헬퍼로 객체들을 삭제

### 전체 흐름도

```mermaid
flowchart TD
    start([bash scripts/delete_vm.sh]) --> envCheck["require_env<br/>MINIO_*, AWS_*, OS_*"]
    envCheck --> toolCheck["검증: tofu, curl, openssl"]
    toolCheck --> srcS3["source _minio_s3.sh"]

    srcS3 --> listCall{"list_instances<br/>(s3_list_prefix vms/)"}
    listCall -->|호출 실패| failExit["[ERROR] MinIO API 실패<br/>exit 1"]
    listCall -->|성공, 0건| emptyExit["[INFO] 등록된 인스턴스 없음<br/>exit 0"]
    listCall -->|성공, N건| showList["state 목록 출력<br/>(번호 + state-id)"]

    showList --> choose["prompt: 번호 또는 state-id"]
    choose --> mkKey["STATE_KEY =<br/>vms/STATE_ID/terraform.tfstate"]
    mkKey --> initStep["tofu init -reconfigure<br/>(같은 backend 키 연결)"]

    initStep --> stateList{"tofu state list<br/>리소스 있나?"}
    stateList -->|empty| emptyState["[WARN] 빈 state<br/>(생성 진행중 또는 이미 삭제됨)"]
    emptyState --> rmObjQ{"MinIO 객체만<br/>정리할까? y/N"}
    rmObjQ -->|y| rmOnly["s3_delete_prefix → exit 0"]
    rmObjQ -->|N| skipExit["취소 → exit 0"]

    stateList -->|리소스 있음| restore["get_output input_*<br/>(비정상 출력 차단)"]
    restore --> hasOut{"필수값 모두 복원?"}
    hasOut -->|일부 누락| fallback["prompt fallback<br/>(구버전 state 호환)"]
    hasOut -->|모두 OK| writeTfvars
    fallback --> writeTfvars

    writeTfvars["terraform.tfvars 작성<br/>(destroy용 변수)"]
    writeTfvars --> showTarget["삭제 대상 출력<br/>state-id + 변수들"]
    showTarget --> confirmYes{"정말 삭제? 'yes' 정확 입력"}
    confirmYes -->|미일치| canceled["취소, exit 0"]
    confirmYes -->|yes| destroyStep["tofu destroy -auto-approve"]

    destroyStep --> rmState{"MinIO state object도<br/>정리할까? y/N"}
    rmState -->|y| rmS3["s3_delete_prefix<br/>vms/STATE_ID/"]
    rmState -->|N| skipRm[skip]
    rmS3 --> cleanup["로컬 tfplan/tfvars 삭제"]
    skipRm --> cleanup
    cleanup --> done([끝])
    rmOnly --> done
    skipExit --> done
    canceled --> done
    failExit --> done
    emptyExit --> done
```

핵심 분기 4가지:

- MinIO 호출 실패 vs 0건 vs N건 → 실패=`exit 1`, 0건=`exit 0`, N건=목록 표시
- `tofu state list` 결과 → empty면 destroy 시도하지 않고 객체만 정리할지 묻고 종료
- outputs 복원 결과 → 누락 시 prompt fallback (구버전 state 호환)
- 최종 confirm → `yes` 정확 일치만 destroy

### 같은 인스턴스명이 여러 개일 때

state-id에 timestamp가 붙어 있어 목록에서 한눈에 구분됩니다. 선택한 state에 묶인
하나의 OpenStack 인스턴스(UUID 기준)만 삭제되고, **같은 이름의 다른 인스턴스는
영향받지 않습니다**.

```
MinIO(s3://tfstate/vms/) 에 저장된 state 목록:
  [ 1] web-01-20250504-150214-3f9a    ← 이번에 지울 것
  [ 2] web-01-20250504-153012-7c81    ← 같은 이름이지만 다른 state, 그대로 유지
  [ 3] db-01-20250504-160000-0aff
```

> 삭제 시 boot volume(`delete_on_termination=true`)과
> 추가 data volume(`openstack_blockstorage_volume_v3.data`)이 모두 함께 제거됩니다.

---

## 6. 인스턴스 목록 (`list_vms.sh`)

```bash
source openrc.sh
./scripts/list_vms.sh
```

현재 OpenTofu 로 관리 중인 모든 인스턴스를 한 줄씩 표 형식으로 보여줍니다.
**`tofu init` 을 호출하지 않고** MinIO 의 `terraform.tfstate` 객체를 직접 GET 해서
outputs 섹션을 파싱하기 때문에:

- 빠릅니다 (state 개수 N → HTTP GET N번)
- 로컬 `.terraform/` 폴더를 건드리지 않아, 다른 셸에서 `create_vm.sh` / `delete_vm.sh`
  가 동시에 진행 중이어도 영향 없음

### 출력 예

```
[INFO]  총 3 개의 state 발견. 정보를 가져오는 중 ...

STATE_ID                                        INSTANCE        IP               FLAVOR      IMAGE               NETWORK             BOOT  DATA  CREATED_UTC
------------------------------------------------------------------------------------------------------------------------------------------------------
web-01-20250504-150214-3f9a                     web-01          10.255.52.137    4C8M        rhel_9.4            10.255.52.0/24       50    21  2025-05-04 15:02:14 UTC
web-01-20250504-153012-7c81                     web-01          10.255.52.142    4C8M        rhel_9.4            10.255.52.0/24       50     0  2025-05-04 15:30:12 UTC
db-01-20250504-160000-0aff                      db-01           10.255.52.155    8C16M       ubuntu-22.04        10.255.52.0/24      100   500  2025-05-04 16:00:00 UTC

[ OK ]  조회 완료 (3 개)
```

### 표 컬럼

| 컬럼 | 출처 |
|---|---|
| `STATE_ID` | MinIO prefix (`vms/<state-id>/`) |
| `INSTANCE` | `outputs.input_instance_name` |
| `IP` | `outputs.instance_access_ip` |
| `FLAVOR` / `IMAGE` / `NETWORK` | `outputs.input_flavor_name` / `_image_name` / `_network_name` |
| `BOOT` / `DATA` | `outputs.input_boot_volume_size` / `_data_volume_size` (GB) |
| `CREATED_UTC` | `state-id` 의 `<timestamp>-<rand>` 부분에서 파싱 |

### 특수 케이스

- **state object 가 비어있거나 GET 실패** → 그 state-id 행은 `(no state)` 로 표시되고 계속 진행
- **구버전 state (input_* outputs 없음)** → `(n/a)` 로 채워서 표 깨짐 방지
- **MinIO 호출 자체 실패** → `[ERROR]` 후 `exit 1` (HTTPS + 자체서명 CA 케이스 안내 포함)

### 진단용 (helper 직접 호출)

```bash
source openrc.sh
source scripts/_minio_s3.sh

s3_get_object "${TF_STATE_BUCKET}" "vms/<state-id>/terraform.tfstate" \
  | python3 -c 'import json, sys; d = json.load(sys.stdin); print(json.dumps(d.get("outputs"), indent=2, default=str))'
```

---

## 7. 인스턴스별 state 동작 방식

`create_vm.sh`는 매번 unique한 `state-id`(`<인스턴스명>-<UTC timestamp>-<rand4hex>`)를
만들어 그 이름으로 MinIO에 state 디렉터리를 분리합니다.

```
MinIO 버킷 (tfstate)
└── vms/
    ├── web-01-20250504-150214-3f9a/terraform.tfstate   ← OpenStack 이름: web-01 (UUID-A)
    ├── web-01-20250504-153012-7c81/terraform.tfstate   ← OpenStack 이름: web-01 (UUID-B)
    └── db-01-20250504-160000-0aff/terraform.tfstate    ← OpenStack 이름: db-01
```

- 같은 코드(`*.tf`)를 사용하지만 `tofu init`의 `-backend-config="key=..."`로
  state 위치를 분리하므로 인스턴스 간 lifecycle이 충돌하지 않습니다.
- **같은 인스턴스명을 여러 번 만들 수 있습니다**. state-id가 항상 unique하므로
  서로 간섭 없이 만들어지고, 각각 독립적으로 삭제할 수 있습니다.
- 새 VM을 만들려면 `create_vm.sh`를 다시 실행. 인스턴스명은 같아도 다른 VM이 됩니다.
- 특정 VM 삭제는 `delete_vm.sh`에서 state-id로 선택.

### 진단용 명령

`scripts/_minio_s3.sh`를 직접 source 해서 확인할 수도 있습니다.

```bash
source openrc.sh
source scripts/_minio_s3.sh

s3_list_prefix  "${TF_STATE_BUCKET}" "vms/"                                # state-id 목록
s3_list_objects "${TF_STATE_BUCKET}" "vms/web-01-20250504-150214-3f9a/"    # 특정 state의 객체들
```

### 스크립트들이 공유하는 외부 자원

```mermaid
flowchart LR
    create[create_vm.sh] -->|"읽기/쓰기"| s3[("MinIO bucket<br/>vms/STATE_ID/<br/>terraform.tfstate<br/>+ tflock")]
    create -->|"인증/조회"| ks[Keystone v3<br/>/auth/tokens]
    create -->|"resource"| nova[Nova flavors]
    create -->|"resource"| glance[Glance images]
    create -->|"resource"| neutron[Neutron networks]
    create -->|"create"| os[OpenStack APIs<br/>compute / blockstorage]

    delete[delete_vm.sh] -->|"list/delete"| s3
    delete -->|"destroy"| os

    list[list_vms.sh] -->|"list/get"| s3

    helper1[_openstack_api.sh] -.->|"curl + python3"| ks
    helper2[_minio_s3.sh] -.->|"curl + openssl<br/>AWS V4"| s3

    create -.uses.-> helper1
    create -.uses.-> helper2
    delete -.uses.-> helper2
    list -.uses.-> helper2
```

`delete_vm.sh` / `list_vms.sh` 는 OpenStack 호출을 직접 하지 않고 OpenTofu state(MinIO)에서
정보를 가져오므로 `_openstack_api.sh`(Keystone REST helper)는 사용하지 않습니다.
`create_vm.sh` 만 후보 자동표시를 위해 Keystone에 직접 접속합니다.

---

## 8. 주의 사항 / 보안

- 다음 파일들은 절대 git에 들어가지 않도록 `.gitignore`에 등록되어 있습니다.
  실수로 한 번이라도 커밋되면 history에 남으니 주의하세요.
  - `terraform.tfvars`, `tfplan`, `*.tfstate*`, `.terraform/`
  - `openrc.sh`, `clouds.yaml`
  - `*.pem`, `*.key`, `*.crt`, `*.cer`, `*.p12`, `*.pfx`
- 이미 노출된 비밀(예: `internal.pem`의 PRIVATE KEY, `openrc.sh`의 비밀번호 등)은
  `git rm --cached` 후 **history rewrite + 자격증명 재발급**을 권장합니다.

  ```bash
  git log --all --oneline -- internal.pem openrc.sh
  ```

- **State lock은 활성화되어 있습니다.** `backend.tf`의 `use_lockfile = true` 옵션이
  S3 conditional write(`If-None-Match: *`) 기반 native lock을 사용합니다.
  필요한 환경: OpenTofu **1.10+** + MinIO **RELEASE.2024-08-26 이상**.
  apply 도중에는 같은 state-id에 대해 다른 운영자의 plan/apply가 거절됩니다.
  - 만약 옛 MinIO를 쓰고 있어 `If-None-Match`를 지원하지 않으면 init 단계에서
    "conditional write" 류의 에러가 납니다. 그때는 MinIO를 업그레이드하거나
    `backend.tf`에서 `use_lockfile = true` 줄을 제거하세요.
- `boot.delete_on_termination = true` 이므로 `tofu destroy` 시 boot volume도
  함께 제거됩니다. data volume도 코드 상 동일 lifecycle에 묶여 있어 함께 제거됩니다.
  보존이 필요하면 `main.tf`의 `openstack_blockstorage_volume_v3.data` 정의를 별도
  관리하거나 destroy 전에 detach/snapshot 절차를 추가하세요.
- AWS Signature V4는 ±15분 시계 오차에 민감합니다. MinIO 호출이 `403 SignatureDoesNotMatch`
  로 실패하면 호스트 시계 동기화 상태를 먼저 확인하세요.
