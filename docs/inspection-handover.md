# MANYCORE 검수 자동화 인수인계서

이 저장소는 장비의 하드웨어 인벤토리, 소프트웨어 환경, 버닝 결과와 진단 자료를 수집한다. 검수자는 검수 당일 `cat`으로 항목별 로그를 열어 캡처하고, 주문 사양과 실물 정보를 대조해 PASS/FAIL을 결정한다. 화면에서 직접 확인하는 항목과 결과 파일에 기록되는 수집 상태도 구분해서 확인한다.

배포 기준은 `DEEPGadget/Manycore-Integrated-Inspection-Package`의 `main` 브랜치다. 아래 명령은 Linux 장비의 체크아웃 루트에서 실행한다.

설치 검증은 sudo 권한과 APT 저장소·GitHub에 접근할 수 있는 Ubuntu 시험 장비에서 진행한다. 고객사 장비에서 `prepare`를 실행하기 전에 설치 유형을 확인한다. 이 단계는 패키지, 자동 업데이트, GRUB 설정을 변경할 수 있다.

## 1. 검수 실행

### 하드웨어 검수와 소프트웨어 검수

같은 장비는 두 검수에 같은 S/N을 사용한다. 장비에 저장된 SMBIOS S/N을 사용할 수 있지만, 교차 검증이 필요한 경우 인수로 명시하는 편이 확인하기 쉽다.

~~~bash
bash run-inspection.sh --sn SN001 --inspection-type hardware --release-type new
bash run-inspection.sh --sn SN001 --inspection-type software --release-type new
~~~

| 조건 | 동작 |
| --- | --- |
| 하드웨어 검수 | 장비 인벤토리와 앱용 자료를 만든다. 설치, 버닝, NCCL은 생략한다. |
| 소프트웨어 신규 `new` | 필요한 설치를 먼저 확인한다. 기본 버닝 프로필 `full`은 CPU·RAM·가속기·NVMe를 시험한다. 루트 NVMe의 읽기·쓰기 부하는 루트 파일시스템에 있는 임시 파일로 실행한다. `/tmp`를 쓸 수 없으면 루트에 `/.sw-inspect-fio.*` 임시 디렉터리를 만들고 시험 종료 시 정리한다. |
| 소프트웨어 `add`, `rma`, `other` | 설치를 생략하고 기존 환경을 사용한다. 기본 프로필 `no-disk`는 NVMe 시험을 생략한다. |
| 호스트명에 `test-ssd`가 포함된 장비 | 검수 유형을 생략하면 하드웨어 검수로 실행된다. 소프트웨어 검수에는 `--inspection-type software`를 명시한다. 검수용 SSD 및 USB는 식별되는 경우 검수용 장치 표에서 제외되며 커널·진단 원본에는 기록될 수 있다. |

올바른 NVIDIA 드라이버·CUDA와 빌드가 이미 준비된 장비는 `start`에 `--skip-install`을 사용할 수 있다. 설치 조건이 동일하면 기존 준비 상태를 재사용한다. NVIDIA 버전을 지정할 때 통합 명령은 `--driver`, `--cuda`를 사용한다. 단독 [NVIDIA 설치 스크립트](../setup/install-nvidia.sh)는 `--driver-version`, `--cuda-version`을 받는다.

버닝 중에는 5초마다 측정된 CPU 센서 중 최고 온도를 터미널에 표시한다. 버닝 중 `Ctrl-C`를 누르면 실행 중인 부하를 종료하고 원본 로그를 보존한다. 이후 유휴 온도 수집과 실행 조건을 충족하는 NCCL 및 최종 로그 수집을 계속한다. `manifest.json`에서 `.items["25_burnin"].cancelled`로 수동 취소를 확인할 수 있다.

### 재부팅과 단계별 명령

`EXIT 3` 또는 `awaiting_reboot`가 표시되면 설치가 끝났고 재부팅을 기다리는 상태다. 준비 로그에 모듈 변경이나 GRUB 미반영 같은 사유가 기록된다. 관리자가 재부팅한 후 같은 `start` 명령을 다시 실행하면 해당 실행 폴더에서 이어서 진행한다. 경로를 지정해 재개하려면 `sudo bash run-inspection.sh resume <manifest.json 경로>`를 사용한다.

설치·장비 수집·시험·최종 로그를 나눠 확인할 때는 다음과 같이 실행한다. 소프트웨어 `step tests`는 시험 뒤 진단 첨부도 생성한다. `step logs`는 진단 로그를 다시 수집하며 기존 온도 첨부는 그대로 유지한다. 통합 온도 CSV는 부하 시험 단계에서 생성한다. `dmesg`와 IPMI SEL은 수집 시점에 조회되는 전체 로그를 저장한다. `prepare`가 재부팅을 요구하면 재부팅한 뒤 다음 단계로 진행한다.

~~~bash
bash run-inspection.sh step prepare --sn SN001 --inspection-type software --release-type new
bash run-inspection.sh step baseline --sn SN001 --inspection-type software
bash run-inspection.sh step tests --sn SN001 --inspection-type software
bash run-inspection.sh step logs --sn SN001 --inspection-type software
bash run-inspection.sh status --sn SN001 --inspection-type software --follow
~~~

`collect`는 설치 없이 한 번 수집할 때 사용하는 진입점이다. `--case-id`, `--sn`, `--os-context`를 받으며 시험이 필요할 때 `--run-tests`를 지정한다. 각 스크립트의 인수는 `--help`로 확인한다.

소프트웨어 신규 출고의 `step prepare`는 S/N이 `DG5`부터 `DG9`까지의 접두사로 시작할 때 Gadgetini를 설치한다. USB 링크가 연결돼 있으면 Gadgetini 서비스 시작 구간의 오류 우선순위 저널을 확인하고 설치 로그에 남긴다. Tenstorrent가 있으면 실행 중인 펌웨어와 SPI 펌웨어를 확인한다. 두 버전이 모두 19.6.0 이상이면 업데이트를 생략한다. 이전 버전은 단일 로컬 보드 및 공식 번들 검증을 거친 뒤 19.6.0으로 업데이트한다. 드라이버 설치에 재부팅이 필요하면 이후 `step prepare` 재실행, `step tests`, 또는 `resume`에서 펌웨어 준비를 이어서 수행한다. 펌웨어 준비에 실패하면 부하 시험을 시작하기 전에 중단하며, 원본은 실행 폴더의 `raw/setup-tt-firmware.log`에 기록된다.

### GPU·NPU 초기검수

드라이버와 버너를 준비한 뒤 실행한다. NVIDIA, Furiosa RNGD, Tenstorrent를 PCI ID로 자동 감지한다. 기본 실행은 가속기만 3,600초 시험하며 70°C에서 중단한다. 버닝 후 유휴 온도는 기본 60초 동안 기록한다. `--gpus 0,2`는 NVIDIA 번호 선택에 쓰고, RNGD와 Tenstorrent는 전체 칩을 시험한다.

~~~bash
bash run-inspection.sh initial
bash run-inspection.sh initial --burn-seconds 30
bash run-inspection.sh initial --no-burn
~~~

`--no-burn`은 장치 정보와 진단 로그를 수집할 때 사용한다. 자동 드라이버 설치부터 검증하려면 먼저 소프트웨어 신규 검수의 `step prepare`를 실행한다.

## 2. 코드와 호출 관계

| 경로 | 역할 |
| --- | --- |
| [run-inspection.sh](../run-inspection.sh) | 옵션, 장비 식별, 모드 분기, 재개, 단계 호출을 관리하는 통합 진입점 |
| [inspection-lib/steps.sh](../inspection-lib/steps.sh), [setup.sh](../inspection-lib/setup.sh) | 단계별 실행, 준비 상태 확인, 공용 빌드 재사용 |
| [setup/setup-inspection.sh](../setup/setup-inspection.sh) | APT·Snap 설정, 공통 패키지, PCI에 따른 제조사별 설치, Docker, StorCLI, 수집 도구, Gadgetini 및 부팅 설정 |
| [accelerators.sh](../inspection-lib/accelerators.sh), [collect.sh](../inspection-lib/collect.sh) | PCI ID 분류, 제조사 도구 호출, 항목별 인벤토리·OS 설정 수집 |
| [stress-tests.sh](../inspection-lib/stress-tests.sh), [thermal-guard.sh](../inspection-lib/thermal-guard.sh), [idle-temperatures.sh](../inspection-lib/idle-temperatures.sh) | 부하 시험, 센서 감시, 시험 후 장치별 온도 파일 생성 |
| [rngd-burn.sh](../inspection-lib/rngd-burn.sh), [tt-burnin.sh](../inspection-lib/tt-burnin.sh), [nccl.sh](../inspection-lib/nccl.sh) | 제조사별 버너 실행 및 NCCL 테스트 빌드 |
| [results.sh](../inspection-lib/results.sh), [inspection-data.sh](../inspection-lib/inspection-data.sh) | 결과 이력, manifest, HW·SW 교차 검증, 앱용 내보내기 |
| [log-bundle.sh](../inspection-lib/log-bundle.sh), [execution-log.sh](../inspection-lib/execution-log.sh) | 최종 첨부 수집과 스크립트별 실행 로그 |
| [functest.sh](../functest.sh) | 기존 앱에 하드웨어 검수 결과를 제공하는 호환 진입점. 기존 `--burn --time N` 호출도 장비 수집으로 처리한다. |

설치와 도구 빌드는 `setup/`에서 관리한다. `setup/install-nvidia.sh`, `setup/install-furiosa.sh`, `setup/install-tenstorrent.sh`가 제조사별 설치를 담당한다. NCCL은 NVIDIA 장비에 적용한다. Docker는 `--install-docker`를 지정했을 때 설치하며, NVIDIA 장비에는 Container Toolkit도 함께 설치한다. StorCLI는 Broadcom/LSI MegaRAID가 있는 장비에 적용한다. `step prepare`의 상위 흐름에서 필요한 NCCL·RNGD·TT-Burnin 빌드를 확인한다.

## 3. 결과 폴더와 증빙

~~~text
result/
├── inspection_<S/N>/
│   ├── raw/<UTC 실행 시각>/       실행별 항목 로그와 원본
│   │   ├── manifest.json         단계와 수집 상태, 아카이브 경로
│   │   ├── inspection-data.json  앱용 인벤토리·로그·센서 데이터
│   │   ├── raw/                  수집 명령 원본과 stderr
│   │   └── attachments/          패키지 목록과 진단 아카이브
│   ├── hardware -> …            최근 HW 앱 자료
│   ├── software -> …            최근 SW 검수 로그
│   └── cross-check.json -> …    HW·SW 부품/시리얼 비교
└── initial/<날짜>/<시각>/
    ├── serial.txt
    ├── dmesg.log
    └── inspection_*/raw/…/       버닝 로그, 온도, manifest
logs/<스크립트 이름>/             터미널 실행 로그, 시작·종료 코드
build/                            공용 소스, 바이너리, 가상환경
~~~

`hardware/`와 `software/`는 각각 자료 생성이 완료된 최신 실행을 가리킨다. 소프트웨어 `step logs`를 단독으로 실행해도 `software/` 링크가 생성되며, 실행한 단계의 상태는 manifest에 기록된다. 진행 중인 현재 작업은 `status` 또는 해당 실행의 `manifest.json`으로 확인한다. 버닝이나 수집이 실패한 항목이 있을 수 있으므로 manifest의 단계와 함께 항목별 상태도 확인한다. 기본 보관 위치는 체크아웃이며 전체 위치를 바꿀 때는 `MANYCORE_STORAGE_ROOT`를 사용한다. 생성된 결과·로그·빌드는 Git에서 제외한다.

| 검수확인서에 넣을 화면 | 확인 경로 |
| --- | --- |
| CPU·메모리·디스크·GPU/NPU | `software/05_cpu.log`, `06_memory.log`, `07_storage.log`, `08_gpu.log`. 메모리는 슬롯과 Bank Locator, NVIDIA는 원본 `nvidia-smi` 화면과 시리얼 표를 확인한다. |
| InfiniBand·추가 카드·RAID·PCIe | `software/09_infiniband.log`, `10_other_pci.log`, `11_raid_status.log`, `12_pcie.log`. PCIe 전체 목록은 해당 실행의 `raw/12_pcie-inventory.log`에 있다. |
| 네트워크·USB·PSU·Gadgetini | `software/13_network.log`부터 `17_pwm.log`. Gadgetini 그래프 및 호스트에서 읽을 수 없는 PWM 설정은 화면에서 확인한다. |
| BIOS·GRUB·전원·업데이트 | `software/18_timezone.log`부터 `24_persistence.log`. BIOS 메뉴에서만 확인 가능한 설정은 BIOS 화면을 캡처한다. |
| 버닝·유휴 온도·NCCL | `software/25_burnin.log`, `26_memory_test.log`, `27_disk_test.log`, `28_nccl.log`. 센서별 유휴 CSV는 `idle-temperatures/`에 기록된다. 버닝 전·중·후 측정값은 `attachments/burnin-temperatures.csv` 한 파일에 모인다. 기존 Check_server_information처럼 `Timestamp`별로 한 행을 쓰고 센서마다 온도 열을 둔다. 해당 시각에 측정하지 않은 센서의 값은 빈칸으로 남긴다. |
| OS·주요 버전·추가 패키지 | `software/33_system_versions.log`, `34_additional_packages.log`. 전체 패키지와 버전은 `software/attachments/installed-packages.tsv`에서 확인한다. |
| OS·IPMI 이벤트와 원본 첨부 | `software/29_raid_events.log`부터 `32_log_bundle.log`. `attachments/`에서 `log-grabber.tar.gz`, `var-log.tar.gz`, `dmesg.log`, `ipmi-sel.log`, NVIDIA 장비의 `nvidia-bug-report.log.gz`를 확인한다. |
| 앱 연동과 HW·SW 대조 | `hardware/hw/serials.csv`, `hardware/hw/inspect.log`, `hardware/gpu/`, `cross-check.json`. 기존 앱이 사용하는 `functest_*/` 링크도 지원한다. |

예를 들어 GPU 화면을 캡처할 때는 `cat result/inspection_SN001/software/08_gpu.log`를 실행한다. 화면에 표시된 검수 시각을 확인하고, 테스트 SSD 환경은 로그 맨 위의 환경 표시를 확인한다. 전체 로그 아카이브에는 호스트명, 네트워크 주소, 계정명 등 시스템 정보가 들어갈 수 있으므로 공유 전에 첨부 범위를 확인한다.

## 4. 장애 확인과 유지보수

| 증상 또는 작업 | 확인 위치와 처리 |
| --- | --- |
| 설치가 멈춘 것처럼 보임 | `logs/run-inspection/`에서 현재 실행과 하위 스크립트 로그 경로를 확인한다. `logs/setup-inspection/`에 실제 설치 명령과 재부팅 사유가 기록된다. |
| `dpkg`에 `python3-pyluwen` 설명 필드 경고 | Tenstorrent의 Ubuntu 24.04용 `0.8.2` 패키지에 `Description`이 누락된 사례가 있었다. `tt_umd` import 오류와 별개로 확인한다. |
| 시스템 `tt-smi`의 `tt_umd` import 오류 | 수정된 [Tenstorrent 설치 스크립트](../setup/install-tenstorrent.sh)는 APT 실행이 실패하면 같은 버전의 공식 Python 배포본을 `/opt/manycore/tt-smi/`에 설치하고 `/usr/local/bin/tt-smi`에 연결한다. `command -v tt-smi`, `tt-smi --version`, `tt-smi -ls`로 확인한다. |
| TT-Burnin 사전 전력 상태 설정 오류 | 버닝 원본에 `Failed to set power state`가 있는지 확인한다. TT-Burnin 0.4.5는 이 작업에 펌웨어 18.12 이상을 요구한다. 단일 로컬 보드의 펌웨어 확인은 [update-tt-firmware.sh](../setup/update-tt-firmware.sh)의 `--check`를 사용한다. `--apply`는 실제로 펌웨어를 기록한다. |
| Furiosa RNGD에서 빌드·장치 권한 오류 | `logs/install-furiosa/`와 `logs/build-rngd-burn/`을 확인한다. 현재 커널의 DKMS와 `furiosa-smi info --format full`, 장치 파일 권한을 확인한다. 빌드는 [build-rngd-burn.sh](../setup/build-rngd-burn.sh), 단독 시험은 [rngd-burn.sh](../inspection-lib/rngd-burn.sh)에서 관리한다. |
| NVIDIA 버너 빌드 오류 | `raw/build-gadget-burn.log`에서 `make clean`과 `make`를 확인한다. 소스는 `build/projects/gadget-burn/`에 둔다. |
| NCCL 결과가 없거나 느림 | 선택한 NVIDIA GPU가 두 장 이상인지, 시험 조건과 `28_nccl.log`의 생략 사유를 확인한다. 기본 설정과 P2P 활성 요청을 한 로그에서 비교한다. 캐시는 정확한 CUDA 컴파일러·NCCL 패키지 조합으로 구분한다. |
| Log-Grabber 첨부가 없음 | `32_log_bundle.log` 및 `raw/32_log_bundle.log`를 확인한다. 호출 형식은 `SKIP_TOOLS=1 bash deepgadget-log-grabber.sh log-grabber`다. |
| OS 추가 패키지 목록이 예상과 다름 | OS 기준 목록과 검수 설치 전후 차이를 확인한다. 기준 OS에서 [migrate-packages.sh](../migrate-packages.sh)의 `export`를 사용하고, 동일 배포판·버전에서 `MANYCORE_OS_BASELINE`으로 비교한다. |
| Ubuntu 커널 변경 | [manage-kernels.sh](../setup/manage-kernels.sh)의 `list`, `install`, `boot`를 사용한다. 삭제 계획은 `sudo bash setup/manage-kernels.sh cleanup --dry-run`으로 확인한다. |

변경 후에는 [모의 테스트 방법](../README.md#모의-테스트)으로 인수·로그·분기를 확인하고, 시험 서버에서 해당 제조사의 장치 조회 → 짧은 버닝 → 온도·시리얼·원본 저장까지 점검한다. 모의 테스트는 DKMS 로드, 실제 센서, 펌웨어 동작을 검증하지 못한다. P150B는 펌웨어 `19.6.0.0`에서 8초 초기 버닝과 결과 저장이 확인됐으며 당시 칩 유휴 온도는 수집되지 않았다. Furiosa RNGD 초기검수 경로는 시리얼 파싱과 버닝 분기, 70°C 제한을 모의 검증했으며 실장 검증이 남아 있다.
