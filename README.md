# MANYCORE SW 검수

드라이버와 검수 도구를 준비하고, 장비 정보·부하 시험·진단 로그를 항목별로 저장합니다.

[검수 자동화 인수인계서](docs/inspection-handover.md)에서 작업 순서, 코드 구조, 증빙 파일과 장애 확인 방법을 확인할 수 있습니다.

## 실행

```bash
bash run-inspection.sh --help
bash run-inspection.sh --sn SN001 --inspection-type hardware --release-type new
bash run-inspection.sh --sn SN001 --inspection-type software --release-type new
bash run-inspection.sh status --sn SN001 --inspection-type software --follow
```

같은 S/N으로 하드웨어 검수와 소프트웨어 검수를 각각 실행합니다. `start`에서 검수 유형을 생략하면 호스트명에 `test-ssd`가 들어간 장비는 자동으로 HW 검수를 시작하고, 그 외 호스트는 SW 검수를 시작합니다. 테스트 SSD에서 SW 검수를 할 때는 `--inspection-type software`를 지정합니다. 하드웨어 검수는 설치·버닝·NCCL을 생략하고 장비 정보를 수집합니다. `--release-type`은 `new`, `add`, `rma`, `other` 중에서 선택하며 기본값은 `new`입니다.

소프트웨어 검수는 서버의 설치 조건을 확인하고 이미 준비된 환경을 재사용합니다. S/N, 버닝 시간, GPU 선택 등 검수 옵션을 바꿔도 같은 설치 상태를 사용합니다. 소프트웨어 NEW 검수에서 드라이버·CUDA 설치 조건을 바꾸거나 `step prepare`를 실행하면 설치를 다시 진행합니다. ADD·RMA·OTHER는 설치를 자동으로 건너뜁니다. 재부팅이 필요한 경우 같은 장비의 명령을 다시 실행해 이어갈 수 있으며, 재실행에 추가한 시험 옵션을 반영합니다. `step prepare`, `step baseline`, `step tests`, `step logs`로 한 단계씩 실행할 수도 있습니다.

준비가 끝난 장비는 `bash run-inspection.sh --skip-install --sn SN001`로 바로 검수할 수 있습니다. 설치·빌드·부하 시험·진단 수집의 진행 로그는 터미널에 표시됩니다.

초기검수는 NVIDIA, Furiosa RNGD, Tenstorrent를 자동으로 감지해 GPU와 NPU만 버닝합니다. 유휴 온도는 기본 60초간 기록합니다. NVIDIA는 GPU 번호를 선택할 수 있고, RNGD와 Tenstorrent는 전체 칩을 시험합니다. 초기검수 가속기 중단 온도는 70°C입니다.

```bash
bash run-inspection.sh initial --help
bash run-inspection.sh initial --gpus 0,2
```

동시 부하는 `--burning full|no-disk|gpu-only|cpu-only|off`로 선택합니다. `full`은 CPU·GPU·RAM·NVMe, `no-disk`는 CPU·GPU·RAM입니다. 소프트웨어 검수에서 `--release-type new`의 기본 부하는 `full`, 나머지 출고 유형은 `no-disk`입니다. 초기검수는 `gpu-only`와 `off`를 지원합니다. 신규 소프트웨어 검수의 `full` 프로필은 루트 NVMe도 임시 파일로 읽기·쓰기 시험합니다. 루트 파일시스템에 있는 `/tmp`를 우선 사용합니다. 여기에 쓸 수 없으면 `/.sw-inspect-fio.*` 임시 디렉터리를 만들고, 시험이 끝나면 정리합니다. 시험 경로에는 여유 공간이 2 GiB 이상 필요합니다. 다른 NVMe의 쓰기 가능한 마운트는 임시 파일로 시험하며, `--scratch DIR`로 그 마운트 경로 범위를 제한할 수 있습니다.

`--burn-seconds N`은 GPU·CPU·RAM·NVMe의 공통 부하 시간입니다. `--gpus all|0,2`는 NVIDIA 버닝과 NCCL에 함께 적용됩니다. 기본값은 전체 GPU이고, NCCL은 소프트웨어 검수에서 NVIDIA GPU를 2장 이상 선택했을 때 실행합니다. 하드웨어 검수, `cpu-only`, 초기검수는 NCCL을 생략합니다.

소프트웨어 검수 준비 단계는 `build/nccl-tests/cuda-<버전>/` 아래에 정확한 `nvcc` 버전과 NCCL 패키지 버전에 맞는 `all_reduce_perf`를 저장합니다. 같은 조합을 다시 만나면 해당 빌드를 재사용합니다. 설치 생략, 단계별 시험, 재부팅 후 재개에서도 같은 조합을 찾고, 캐시가 비어 있으면 이미 설치된 CUDA와 NCCL 패키지로 최초 빌드를 시도합니다.

## Docker와 StorCLI 설치

소프트웨어 신규 검수에서 Docker 설치는 기본적으로 생략합니다. `start`, `step prepare` 또는 `setup/setup-inspection.sh`에 `--install-docker`를 지정하면 Docker를 설치합니다. NVIDIA GPU 장비에는 NVIDIA Container Toolkit도 설치하고 Docker 런타임을 등록합니다. 컨테이너 CUDA 버전은 이미지 태그로 선택하고, 호스트 NVIDIA 드라이버가 해당 버전을 지원해야 합니다.

Gadgetini 설치 스크립트를 실행할 때마다 GitHub에서 새 소스를 내려받아 호스트 수집기를 설치합니다.

Broadcom/LSI MegaRAID 장비에서는 StorCLI도 설치합니다. 기본 Broadcom 패키지는 `007.2705.0000.0000`이며 컨트롤러에 다른 버전이 필요하면 공식 배포 파일을 지정할 수 있습니다.

```bash
sudo bash setup/install-docker.sh
sudo bash setup/install-storcli.sh
sudo bash setup/install-storcli.sh --package /path/to/vendor-storcli.zip
```

## 결과와 구성

- 실행마다 `result/inspection_<S/N>/raw/<UTC 시각>/`에 원본 로그, 항목별 로그, 첨부와 `manifest.json`을 보존합니다. 재부팅 후 재개하면 같은 실행 폴더에 이어서 기록합니다.
- `hardware/`와 `software/`는 각각 가장 최근에 자료 생성이 끝난 해당 유형의 결과를 가리킵니다. `status`에서는 진행 중인 실행도 조회할 수 있습니다.
- 두 유형이 모두 끝나면 `cross-check.json`에 부품 분류와 시리얼별 수량 차이 및 시리얼 미수집 항목을 기록합니다. 검수 판정은 검수자가 내립니다.
- 체크아웃의 `result/initial/<날짜>/<시각>/`에 초기검수 결과와 `serial.txt`를 저장합니다.
- 체크아웃의 `logs/`에는 실행 로그, `build/`에는 내려받은 도구와 빌드 결과가 쌓입니다. 별도 위치에 보관하려면 `MANYCORE_STORAGE_ROOT`를 지정합니다.
- Tenstorrent Wormhole·Blackhole은 공식 APT의 TT-KMD와 TT-SMI로 준비합니다. APT의 TT-SMI 실행이 실패하면 같은 버전의 공식 Python 배포본과 의존성을 공용 가상환경에 설치합니다. 08번 GPU 로그에서 TT-SMI 장치 인식을 확인합니다. SW 버닝은 공식 TT-Burnin으로 전체 Tenstorrent 칩을 시험하며, 25번 요약과 `raw/25_tt_burnin.log`, `burnin-tt/temperatures.tsv`를 남깁니다. 설치를 생략하는 환경에서 실행 파일이 필요하면 `sudo bash setup/install-tt-burnin.sh`로 준비합니다.
- Furiosa RNGD 설치와 단독 버닝은 공용 소스와 Rust 빌드를 재사용합니다. 새 빌드는 `build/rngd-burn/<리비전>/rngd-tools/`에 저장하고, 빌드와 버닝에 같은 잠금을 사용합니다.
- NVIDIA 버닝은 `build/projects/gadget-burn/`에서 `make clean` 후 `make`를 실행합니다. 공용 소스와 바이너리는 빌드부터 검수 종료까지 잠금으로 보호하고, 검수별 빌드 로그는 `raw/build-gadget-burn.log`에 남깁니다.
- `25_burnin.log`는 버닝 요약, `burnin/burn.log`는 줄바꿈을 정리한 GPU 로그입니다. 화면의 제어문자까지 포함한 원본은 `burnin/burn.terminal.log`에 저장합니다.
- `software/08_gpu.log`에는 NVIDIA GPU의 `nvidia-smi` 화면 아래에 GPU 번호·PCI 주소·시리얼 번호를 기록합니다.
- HW와 SW 검수의 PCIe 표에는 NVMe, GPU, NPU, InfiniBand/RDMA NIC, RAID/SAS HBA 및 PCIe 스위치를 표시합니다. 메인보드 내장 장치와 BMC, GPU 오디오, 검수용 NVMe는 표에서 제외합니다.
- `software/12_pcie.log`에는 PCIe 장치의 이름·주소·링크 상태와, 물리 슬롯이 확인된 기타 확장 카드를 표시합니다. 전체 PCIe 장치는 `raw/12_pcie-inventory.log`에서 확인할 수 있습니다.
- `software/19_bios.log`에는 메인보드 모델과 SMBIOS에서 읽은 BIOS 버전·날짜를 표시합니다. ACS와 Resizable BAR 설정은 BIOS 화면에서 확인합니다.
- `software/33_system_versions.log`에서 OS 배포판, 실행 중인 커널, Python, Docker 및 설치된 가속기 도구의 버전을 한 화면에서 확인할 수 있습니다. 전체 패키지 목록은 `software/attachments/installed-packages.tsv`에 저장합니다.
- `software/34_additional_packages.log`와 `software/attachments/additional-packages.tsv`에는 OS 기준 목록과 검수 설치 전후 차이에서 확인한 패키지를 제외한 결과가 들어갑니다.
- Ubuntu 계열 기본 패키지, Vim·sudo 등 기본 도구, stress·IPMItool 등 검수용 패키지는 기준 목록이나 검수 설치 이력과 관계없이 추가 목록에서 제외합니다. OS 설치 기록이 없으면 나머지 수동 설치 후보만 표시합니다. OS 기본 이미지에서 `bash migrate-packages.sh export > os-baseline.tsv`로 내보낸 목록을 `MANYCORE_OS_BASELINE`에 지정하면 같은 배포판·버전에서 비교 기준으로 사용합니다. 실행 예시는 `sudo env MANYCORE_OS_BASELINE=/path/to/os-baseline.tsv bash run-inspection.sh`입니다.
- Log-Grabber는 `SKIP_TOOLS=1 bash deepgadget-log-grabber.sh log-grabber`로 실행합니다. `32_log_bundle.log`에 아카이브 실패 사유가 표시되고, 상세 실행 기록은 `raw/32_log_bundle.log`에 저장됩니다.
- `inspection-data.json`에는 하드웨어 검수의 부품 목록, 로그 구획, GPU 상세 및 버닝 센서 기록을 함께 저장합니다. 장비 정보나 시험 결과를 수집하지 못한 필드는 빈 값으로 남깁니다.
- 기존 앱이 호출하는 `functest.sh`는 하드웨어 검수를 실행하고, 앱이 찾는 `functest_*/`는 해당 `hardware/`를 가리키는 호환 링크로 만듭니다. 기존 `--burn --time N` 호출도 장비 수집만 실행합니다.
- `setup/`은 설치 스크립트, `inspection-lib/`는 검수 단계와 로그 수집 코드입니다. `migrate-packages.sh --help`에서 패키지 마이그레이션 명령을 확인할 수 있습니다.

## Tenstorrent 펌웨어

`setup/update-tt-firmware.sh`는 단일 로컬 보드의 공식 모델별 번들을 검증합니다. 기본은 최신 정식 릴리스의 사전 확인이며, `--version`으로 정식 릴리스를 지정할 수 있습니다. 펌웨어 쓰기는 `--apply`로 지정합니다. 작업 전에 TT-KMD를 준비하세요.

~~~bash
sudo bash setup/update-tt-firmware.sh --check --version 19.6.0
sudo bash setup/update-tt-firmware.sh --apply --version 19.6.0
~~~

## Ubuntu 커널 관리

`setup/manage-kernels.sh`는 저장소 루트에서 실행합니다. 인수 없이 시작하거나 설치·부팅·삭제 명령의 커널 버전을 생략하면 `-generic` 커널을 ↑/↓와 Enter로 선택합니다. 커널을 설치한 뒤 `boot`로 다음 부팅에 사용할 버전을 지정할 수 있습니다. `cleanup`은 현재 실행 중인 커널을 보존하며, `--dry-run`으로 삭제 계획을 먼저 확인할 수 있습니다. HWE 커널 삭제로 업데이트 메타패키지가 영향을 받으면 현재 커널과 일치하는 GA 후보를 확인하고, 메타패키지 전환과 커널 삭제를 한 번의 APT 작업으로 진행합니다.

~~~bash
bash setup/manage-kernels.sh list
sudo bash setup/manage-kernels.sh install 6.8.0-100-generic
sudo bash setup/manage-kernels.sh boot 6.8.0-100-generic
sudo bash setup/manage-kernels.sh cleanup --dry-run
~~~


## 모의 테스트

```bash
docker build -t manycore-inspection-test -f Dockerfile.test .
docker run --rm --mount "type=bind,source=$PWD,target=/work,readonly" manycore-inspection-test
```
