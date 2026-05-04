# OpenStack VM Provisioner (OpenTofu + MinIO backend)

쿠버네티스에 Pod로 떠있는 **MinIO**를 OpenTofu의 S3 호환 backend로 사용하고,
대화형 bash 스크립트로 입력받은 값을 OpenStack provider에 전달해
**인스턴스명마다 독립된 state**를 가진 VM을 생성하는 도구입니다.

```
사용자 입력 → bash → terraform.tfvars → tofu init/plan/apply
                                          ↑                 ↑
                                       MinIO state    OpenStack API
                                  (vms/<name>/...)   (Glance/Nova/Cinder/Neutron)
```

---

## 1. 디렉터리 구조

```
.
├── backend.tf          # MinIO(S3) backend (key는 init 시 동적 주입)
├── providers.tf        # OpenStack provider (~> 2.1)
├── variables.tf        # 입력 변수 정의
├── main.tf             # data + boot volume + compute + (옵션) data volume
├── outputs.tf          # 인스턴스 ID/IP, 볼륨 ID
├── scripts/
│   └── create_vm.sh    # 대화형 입력 → tfvars 생성 → init/plan/apply
├── .gitignore
└── README.md
```

---

## 2. 사전 준비 (1회)

### 2-1. MinIO

1. MinIO에 state 저장용 버킷 생성 (예: `tfstate`)
2. 해당 버킷에 read/write 가능한 Access Key / Secret Key 발급

### 2-2. OpenStack

- Glance 이미지, Nova flavor, Neutron 네트워크가 미리 등록되어 있어야 합니다.
  (스크립트는 **이름**으로 조회합니다.)

```bash
openstack image list
openstack flavor list
openstack network list
```

### 2-3. 클라이언트 도구

- [`tofu`](https://opentofu.org/docs/intro/install/) CLI ≥ 1.6.0
- bash 4 이상 (스크립트가 `${VAR,,}` 소문자 변환 사용)

---

## 3. 환경변수

스크립트 실행 전 다음을 export 합니다.

### MinIO (S3 backend) 자격증명

```bash
export MINIO_ENDPOINT="http://minio.<your-domain>:9000"
export TF_STATE_BUCKET="tfstate"
export AWS_ACCESS_KEY_ID="<minio-access-key>"
export AWS_SECRET_ACCESS_KEY="<minio-secret-key>"
```

> OpenTofu의 `s3` backend는 표준 AWS 환경변수(`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`)를 사용합니다.
> MinIO는 S3 호환이므로 동일한 변수에 MinIO 키를 넣으면 됩니다.

### OpenStack 자격증명

```bash
export OS_AUTH_URL="http://keystone.<...>:5000/v3"
export OS_USERNAME="<user>"
export OS_PASSWORD="<password>"
export OS_PROJECT_NAME="<project>"
export OS_USER_DOMAIN_NAME="Default"
export OS_PROJECT_DOMAIN_NAME="Default"
export OS_REGION_NAME="RegionOne"
```

또는 `~/.config/openstack/clouds.yaml` + `OS_CLOUD=<name>` 조합도 사용 가능합니다.

---

## 4. 실행 방법

```bash
./scripts/create_vm.sh
```

스크립트가 순서대로 묻는 값은 다음과 같습니다.

| 입력 항목 | 설명 | 예시 |
|---|---|---|
| 인스턴스명 | OpenStack server name | `web-01` |
| Flavor명 | vCPU + Memory가 정의된 Nova flavor | `m1.small` |
| 이미지명 | Glance 이미지 이름 | `Ubuntu-22.04` |
| 네트워크명 | Neutron 네트워크 이름 | `private-net` |
| Boot volume(GB) | Glance 이미지를 담을 Cinder boot volume 크기 | `30` |
| 추가 data 디스크 여부 | y/N | `y` |
| Data 디스크 크기(GB) | 위에서 y인 경우만 | `100` |

스크립트는 다음을 수행합니다.

1. `terraform.tfvars` 자동 생성
2. `tofu init -reconfigure` 시 backend key를
   `vms/<인스턴스명>/terraform.tfstate` 로 주입 → **인스턴스마다 독립된 state object**
3. `tofu plan -out=tfplan` 후 사용자 확인
4. 승인 시 `tofu apply tfplan`
5. `tofu output`으로 결과(인스턴스 ID, IP, 볼륨 ID) 출력

---

## 5. 인스턴스별 state 동작 방식

```
MinIO 버킷 (tfstate)
└── vms/
    ├── web-01/terraform.tfstate
    ├── web-02/terraform.tfstate
    └── db-01/terraform.tfstate
```

- 같은 코드(`*.tf`)를 사용하지만, `tofu init`의 `-backend-config="key=..."`로
  state 위치를 분리하므로 인스턴스 간 lifecycle이 충돌하지 않습니다.
- 다른 VM을 만들고 싶으면 스크립트를 다시 실행하고 다른 인스턴스명을 입력하면 됩니다.
- 특정 VM을 삭제하려면 동일한 인스턴스명으로 init 후 `tofu destroy`를 실행합니다
  (별도 `delete_vm.sh`는 향후 추가 권장).

---

## 6. 주의 사항

- `terraform.tfvars`, `tfplan`, `*.tfstate*`, `.terraform/`은 `.gitignore`에 등록되어
  있어 절대 커밋되지 않습니다. 자격증명/인스턴스 정보가 노출되지 않도록 유지하세요.
- MinIO는 DynamoDB가 없으므로 native state lock이 동작하지 않습니다.
  여러 운영자가 동시 작업할 가능성이 있으면 `-lock=false` 사용 또는
  외부 잠금 솔루션(예: `consul` backend, etcd lock 등)을 검토하세요.
- `boot.delete_on_termination = true` 이므로 VM 삭제 시 boot volume도 함께 삭제됩니다.
  data volume은 attach만 되어 있어 VM 삭제 시 detach 후 보존되며,
  `tofu destroy` 시 `openstack_blockstorage_volume_v3.data` 리소스도 함께 제거됩니다.
