# 검수 스크립트 구조와 설계 원칙

[운영 가이드](../README.md) · [격리 환경](inspection-tool-isolation.md) · [유지보수와 결과 인계](inspection-handover.md)

이 문서는 `refactor-v1`의 현재 동작을 설명한다. 검수자는 **무엇을 시험할지** 선택한다. 스크립트는 필요한 도구를 확인하고 준비하며 진행 상황과 실패 원인을 터미널에 남긴다. 순서를 자동화하되 호스트 변경과 재부팅까지 무조건 자동화하지 않는다.

## 설계 결정

| 결정 | 이유와 구현 기준 |
| --- | --- |
| 화면에 노출하는 명령은 작업 단위로 나눈다 | 독립 번인이 이전 검수의 산출물에 우연히 의존하면 새 서버에서 실패한다. `burn`과 `nccl`은 실행 직전에 입력·도구·빌드를 확인한다. |
| 설치와 설정을 분리한다 | `install`은 드라이버와 실행 파일, `config`는 관리 대상 설정만 다룬다. 두 작업을 자동으로 조합하는 것은 명시적인 신규 SW `run`이다. |
| 사용자 공간과 드라이버의 수명주기를 나눈다 | 검수 패키지와 컴파일러는 체크아웃에 두고, 커널 모듈과 실제 장치 접근은 호스트에 맡긴다. 설치 실패를 호스트 전역 설치로 우회하지 않는다. |
| 장착된 벤더를 모두 처리한다 | 드라이버는 패키지 DB·DKMS 충돌을 피하려 한 작업 안에서 순차 처리한다. 반면 준비된 가속기의 부하는 동시에 실행할 수 있다. |
| 검수 과정을 전경에 유지한다 | 사용자가 중단 이유와 다음 작업을 바로 볼 수 있어야 한다. 자동 재부팅과 systemd 검수 재개는 구현하지 않는다. NVIDIA persistence 유닛은 검수 실행 서비스가 아니다. |
| 결과 생성과 합격을 구분한다 | 보고서가 있어도 개별 수집 오류나 미실행 항목이 있을 수 있다. 주문 사양과 실측 증거를 검수자가 최종 대조한다. |

## 실행 경로

```mermaid
flowchart TD
    CLI[run-inspection.sh] --> Install[install]
    CLI --> Config[config]
    CLI --> Run[run / start]
    CLI --> Burn[burn / nccl]
    CLI --> Check[check / status]
    Install --> Env[platform + isolated-tools]
    Install --> Drivers[drivers: 누락 드라이버]
    Run --> Env
    Run --> Policy{명시적 NEW SW run?}
    Policy -->|예| Factory[드라이버 확인과 승인 설정 적용]
    Factory --> Drivers
    Factory --> Config
    Factory -->|재부팅 필요| Wait[상태 저장 후 종료 3]
    Wait -->|수동 재부팅 후 resume| Verify[장비와 격리 환경 검증]
    Verify --> Prep[prepare_tests]
    Factory -->|준비됨| Prep
    Policy -->|아니요| Prep
    Burn --> Env
    Burn --> Prep
    Prep --> Vendor[필요한 GPU·NPU 도구 및 빌드 확인]
    Vendor --> Test[선택한 시험 실행 및 온도 감시]
    Test --> Evidence[항목별 결과와 로그]
```

위 그림은 주요 호출 관계다. 하드웨어 검수는 부하를 실행하지 않는다. 통합 검수는 시험 전 장비 정보를 수집하고, 소프트웨어 검수는 시험 후 진단 로그를 수집한다. `burn`은 전용 실행 이력을 만들고 부하 단계까지만 수행한다. `nccl`은 GPU 통신만, `logs`는 진단 수집만 실행한다. 독립 명령은 재개 옵션이나 이전 시험 결과를 물려받지 않는다. `report`는 기존 장비 수집 결과에서 앱용 JSON을 다시 만들며 장비를 재시험하지 않는다.

## 호스트 변경 권한

| 진입점 | 격리 준비 | 누락 드라이버 설치 | 시스템 설정 | 실제 부하 |
| --- | --- | --- | --- | --- |
| `run --type software --release new` | 자동 | 허용 | 승인 항목 적용 | 기본 `full` |
| SW `run --release add/rma/other` | 자동 | 금지 | 금지 | 기본 `no-disk` |
| `start` 또는 명령 생략 | 기본 자동 | 신규 설치 금지 | 신규 설정 금지 | 유형·프로필에 따름 |
| `run --type hardware` | 공통 도구 | 금지 | 금지 | 없음 |
| `burn` / `nccl` | 자동 | 금지 | 금지 | 선택 프로필 |
| `install` / `install driver` | 대상별 | 명시적 허용 | 적용 안 함 | 없음 |
| `config apply` / `restore` | 없음 | 금지 | 명시한 범위 | 없음 |
| `check` / `status` | 기존 환경 조회 | 금지 | 금지 | 없음 |

- `run`은 출고 구분을 반드시 받는다. `start`에서 기본값이 `new`인 것은 부하 선택 기준이지 호스트 변경 승인으로 간주하지 않는다. 재개 시에는 저장된 작업의 정책을 따른다.
- `initial --install-drivers`는 별도 명시적 예외다. `initial`만 실행하면 기존 드라이버를 사용한다. 구형 `setup/` 파일을 직접 실행하면 위 표의 CLI 정책을 거치지 않으므로 유지보수 작업으로 취급한다.
- 드라이버가 정상이라면 유지한다. 기존 설치 흔적이 있는데 조회가 실패하면 누락으로 간주해 덮어쓰지 않는다. 미지원 장비·드라이버 준비 실패는 원인을 확인한 뒤 처리한다.
- `config`는 APT Periodic, GRUB 설정 파일, NVIDIA 런타임 persistence를 관리한다. 도구가 관리하는 변경의 복원 자료는 `/var/lib/manycore-inspection-config`에 둔다. 패키지 캐시가 아니며 체크아웃을 지워도 유지된다. `restore`는 시스템 전체 롤백이 아니다. GRUB는 `update-grub`이 필요하며 `grubby` 경로는 지원하지 않는다.
- 소프트웨어 신규 `run`에서 persistence가 계속 꺼져 있으면 `24_persistence` 수집 중 전용 유닛을 설치·활성화할 수 있다. 이 유닛은 `config restore persistence`가 관리하는 런타임 값과 별개다.

## 모듈 경계

| 책임 | 파일 (`inspection-lib/` 기준) |
| --- | --- |
| 명령 해석·옵션 검증·권한 승격 | [run-inspection.sh](../run-inspection.sh) |
| 통합 실행·재개 / 독립 시험 | [workflow.sh](../inspection-lib/workflow.sh), [stress-tests.sh](../inspection-lib/stress-tests.sh) |
| 설치 대상 선택·준비 상태 | [install.sh](../inspection-lib/install.sh), [check.sh](../inspection-lib/check.sh), [setup.sh](../inspection-lib/setup.sh) |
| 호스트 변경 | [drivers.sh](../inspection-lib/drivers.sh), [config.sh](../inspection-lib/config.sh) |
| OS·공통 패키지·벤더 도구 | [platform.sh](../inspection-lib/platform.sh), [isolated-tools.sh](../inspection-lib/isolated-tools.sh), [isolated-nvidia.sh](../inspection-lib/isolated-nvidia.sh), [isolated-npu.sh](../inspection-lib/isolated-npu.sh) |
| 장치 감지·조회 | [가속기 어댑터](../inspection-lib/accel/README.md), `accelerators.sh`, `collect.sh`, `raid.sh` |
| 부하·온도·표시 | `stress-tests.sh`, `nccl.sh`, `nvme-burn.sh`, `thermal-guard.sh`, `burn-dashboard.sh`, `hw-panel.sh` |
| 기록·상태·내보내기 | `storage.sh`, `results.sh`, `progress.sh`, `log-bundle.sh`, `inspection-data.sh` |

사용자 기능은 단독 스크립트와 통합 CLI에서 같은 구현을 사용한다. 보조 라이브러리에 별도 옵션 파서를 복제하지 않는다. 새 벤더는 PCI 매칭뿐 아니라 드라이버 준비 여부, 격리 빌드, 실제 부하 시작·종료, 온도 감시와 보고 경로까지 확인한다.

## 중단과 재개

1. 신규 SW `run`에서 재부팅이 필요하면 `manifest.json`에 사유·부팅 ID·장비 식별 정보·격리 루트를, `.resume.json`에 옵션을 저장하고 `awaiting_reboot`로 종료한다.
2. 검수자가 재부팅하고 같은 옵션의 신규 SW `run` 명령 또는 `sudo ./run-inspection.sh resume`을 실행한다. 대기 건이 여러 개거나 결과 위치를 바꿨다면 출력된 `manifest.json`의 절대 경로를 지정한다.
3. 부팅 ID가 같으면 부하를 시작하지 않는다. S/N, machine-id, PCI 구성, 격리 루트, 파일 소유권이 맞지 않으면 재개를 거부한다. 대기 중에는 `clean`이나 체크아웃 이동을 하지 않는다.
4. `install`과 `config`의 종료 코드 3은 수동 재부팅 안내다. 통합 검수 체크포인트가 생긴 것은 아니다. 설치라면 같은 명령을 다시 실행하고 설정이라면 `config diff`로 확인한다.

## 결과와 검증 기준

`ready_for_review`는 검토 가능 상태다. `blocked`는 준비 실패, `tests_failed`는 격리 통합 검수의 시험 오류·취소 또는 의존성 실패, `export_failed`는 결과 발행 실패다. 독립 시험도 같은 실패 판정을 사용한다. 진단 수집 실패는 개별 항목에도 남으므로 `status`의 오류 수와 `manifest.json`의 `items`를 함께 본다.

변경 검증은 실제 `run-inspection.sh`에서 시작한다. 외부 모의 환경에서 NEW와 ADD/RMA의 변경 권한, 이기종 장치, 실패한 의존성, 수동 재개를 확인한다. 일회성 컨테이너에서는 외부 패키지와 저장소 설정의 불변성, 격리 환경 재사용, 결과 생성을 비교한다. 도구 버전 조회나 모의 실행만으로 실제 GPU 통신·부하·열 보호 검증을 대체하지 않는다.
