# 검수 도구 격리와 재사용

[구조와 설계 원칙](architecture.md) · [운영 가이드](../README.md) · [실행 모듈](../inspection-lib/isolated-tools.sh)

격리 대상은 **패키지 설치 위치와 도구별 라이브러리 검색 경로**다. Docker를 고객 장비에 설치하지 않는다. 실행 시에는 호스트 파일과 장치에 접근할 수 있으므로 보안 샌드박스나 디스크 쓰기 차단 기능이 아니다. 드라이버 변경과 시스템 설정은 별도 정책으로 제어한다.

## 지원 범위

| 기능 | 범위 |
| --- | --- |
| 공통 격리 환경 | x86-64 Ubuntu 22.04/24.04/26.04, Rocky Linux 9.x |
| Ubuntu 초기화 | `curl` 또는 `wget`으로 공식 Ubuntu Base 다운로드, 고정 SHA-256 검증, 격리 루트의 APT/dpkg 사용 |
| Rocky 초기화 | `dnf --installroot`로 빈 루트에 설치. Ubuntu Base 불필요 |
| CUDA·NCCL 신규 설치 | Ubuntu의 NVIDIA 저장소 사용. 기본 CUDA 12.9. Rocky에서는 검증된 키가 없어 거부 |
| NPU 번인 도구 신규 설치 | Ubuntu x86-64. RNGD 빌드는 PID·마운트 네임스페이스 권한 필요 |

지원 목록은 모든 OS와 가속기 조합의 실장비 검증을 뜻하지 않는다. APT/DNF 저장소, NVIDIA 저장소, GitHub 및 벤더별 빌드 원본에 접근할 수 있어야 한다. 기본 도구가 준비된 환경도 새 프로필·버전 준비나 손상 복구 시 다운로드가 필요할 수 있다.

## 저장 위치와 수명

```text
<checkout>/.tmp/isolated-root/
├── cache/                        Ubuntu Base 압축 파일
└── ubuntu-24.04-x86_64/          예시: OS ID, 버전, 아키텍처
    ├── root/                     패키지 DB, 라이브러리, 빌드 원본과 산출물
    ├── bin/                      호스트에서 호출하는 실행 래퍼
    └── pending/                  패키지 작업 미완료 시 복구 표시
```

`MANYCORE_STORAGE_ROOT`와 `--output`은 이 위치를 바꾸지 않는다. 설치 환경은 실행 이력과 다르게 검수 종료 후에도 유지된다. 경로와 소유권을 확인하고 심볼릭 링크, 쓰기 권한이 과도한 경로, 격리 영역 안의 마운트를 거부한다. 사용 중에는 공유 잠금을 유지하고 변경·삭제에는 배타 잠금이 필요하다.

- `platform info`: OS와 패키지 관리자 확인. `platform status --burning full`: 설치 없이 패키지 버전과 래퍼 실행 상태 확인.
- `platform init`, `platform install`: 요청한 프로필의 도구를 확인하고 부족한 부분을 설치한다. `install common`은 전체 공통 도구를 준비한다. 어느 쪽도 호스트 드라이버를 설치하지 않는다.
- `platform clean`, `platform reset`, `clean`: 현재 환경을 삭제한다. **reset도 삭제만 한다.** Ubuntu Base 캐시와 검수 결과는 남는다. 재개 기록이 없는 장비는 같은 S/N으로 다시 `run`을 실행해도 환경을 자동 준비한다. 도구만 미리 준비하려면 `platform init`을 사용한다. 재개 대기 중에는 삭제하지 않는다.
- 체크아웃 자체를 삭제하면 내부 캐시와 환경도 사라진다. 관리자 소유 파일이 있으며 기본 `result/`와 `logs/`도 같은 트리에 있으므로 필요한 증거를 먼저 보관한다. 호스트 드라이버와 적용한 OS 설정은 삭제되지 않는다.

## 준비 순서

1. `platform.sh`가 호스트 OS와 요청한 부하 프로필로 패키지를 선택한다. `jq`는 결과 초기화 전에 필요하고, `stress-ng`는 CPU·RAM 부하에, `fio`는 `full`에서 별도 `--fio FILE`이 없을 때 필요하다. 장치 인벤토리는 부하와 별개로 `nvme-cli`, `smartmontools`, `pciutils` 등을 사용한다.
2. `isolated-tools.sh`가 기존 패키지 DB, 래퍼 내용과 실행 결과를 점검한다. `pending`이 남은 환경은 조회·재개에 사용하지 않는다. 설치 명령이 배타 잠금을 얻은 뒤 중단된 작업을 복구하고 필요한 패키지만 추가한다. Ubuntu Base 캐시는 사용할 때마다 체크섬을 확인하고 새 다운로드는 검증 후 교체한다.
3. 공통 도구는 검수 프로세스의 `PATH` 앞에 `bin/`을 추가해 호출한다. 동적 로더와 라이브러리 위치는 명령별로 지정한다. 호스트의 전역 라이브러리 설정과 패키지 DB를 변경하지 않는다.
4. `isolated-nvidia.sh`는 CUDA 컴파일러·헤더·런타임 및 필요한 개발 패키지를 준비한다. `install nccl --version 12.9`의 숫자는 **CUDA 호환 버전**이다. NVIDIA 번인과 NCCL 시험은 고정한 소스 리비전을 사용하고 호스트 드라이버 호환성과 라이브러리 연결을 확인한다. `install cuda`만으로 GPU 연산이 검증되지는 않는다.
5. `isolated-npu.sh`는 사용 가능한 기존 도구를 우선 확인한다. 없으면 RNGD와 Tenstorrent의 서로 다른 빌드·Python 환경을 준비한다. 호환되지 않으면 호스트 설치로 전환하지 않는다.

## 문제 확인

- 설치 오류는 `logs/run-inspection/`과 명령 출력에서 확인한다. `platform status`가 공통 도구를 확인하더라도 GPU·NPU 드라이버와 실제 시험 가능 여부는 별개다.
- Ubuntu 26.04에서는 `nvme-cli`가 요구하는 `uuid-runtime`의 의존성을 `systemd-standalone-sysusers`로 충족한다. 격리 루트에 호스트의 `/proc`을 연결하지 않는다. 이전 설치가 `systemd` 설정과 `nvme-cli` 설치 중에 멈췄다면 다음 준비 시 기존 루트와 실행 래퍼를 `incomplete.*`에 보관하고 새로 준비한다.
- PCI 장치 감지에는 현재 `PATH`의 `lspci`를 사용한다. 명령이 없다면 `config restore` 같은 별도 실행에서도 이미 준비된 격리 환경의 `pciutils`를 검증해 조회한다. 이를 위해 새 패키지를 설치하지 않으며, 조회 실패를 장치 없음으로 간주해 설정을 변경하지 않는다.
- `check gpu`는 드라이버 조회와 번인 실행기, NVIDIA가 2장 이상이면 NCCL 실행기까지 확인한다. `check burn`은 통신 시험을 제외한다. `burn`은 상태 조회가 아니라 실제 부하 명령이다.
- `install cuda`, `install nccl` 등 단일 구성 요소를 준비할 때는 CPU·디스크 부하 도구까지 요구하지 않는다. `install common`과 `install all`은 전체 검수용 공통 도구를 준비한다. `resume`은 저장 프로필에 맞는 격리 도구가 이미 정상이어야 한다.
- 잠금 충돌 시 다른 검수나 설치가 끝날 때까지 기다린다. 체크포인트가 남아 있으면 환경을 삭제하지 말고 `resume`을 사용한다.
- StorCLI 조회는 호스트의 `/opt/MegaRAID/storcli/storcli64`만 사용한다. 격리 도구 설치가 StorCLI나 Docker를 자동 설치하지 않는다.

## NVMe 부하 프로필

사용자 `.fio` 파일은 `fio`에 그대로 전달하지 않는다. [기본 프로필](../fio-profiles/)처럼 `[global]`과 `[@이름]`(새 단계), `[+이름]`(병렬 작업)을 사용한다. `rw`와 `readwrite`는 같은 의미이며 공백을 허용한다. 엔진·부하·블록 크기·동시성 등 지원하는 설정에서만 작업 파일을 생성한다. 대상 파일이나 외부 실행을 지정하는 설정, 알 수 없는 옵션은 실행 전에 거부한다. 원시 NVMe 대상에는 쓰기·삭제 모드를 적용하지 않는다. 읽기 전용 프로필은 `fio --readonly`도 사용한다.
