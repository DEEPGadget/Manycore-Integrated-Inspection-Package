# MANYCORE SW 검수

드라이버와 검수 도구를 준비하고, 장비 정보·부하 시험·진단 로그를 항목별로 저장합니다.

## 실행

```bash
bash run-inspection.sh --help
bash run-inspection.sh --sn SN001
bash run-inspection.sh status --sn SN001 --follow
```

본 검수는 설치 후 바로 검수를 시작합니다. 커널 모듈이 변경됐거나 부팅 설정을 적용하려면 재부팅이 필요한 경우, 재부팅 후 같은 명령으로 검수를 이어갑니다. `step prepare`, `step baseline`, `step tests`, `step logs`로 한 단계씩 실행할 수도 있습니다.

준비가 끝난 장비는 `bash run-inspection.sh --skip-install --sn SN001`로 바로 검수할 수 있습니다. 설치·빌드·부하 시험·진단 수집의 진행 로그는 터미널에 표시됩니다.

NVIDIA 초기검수는 GPU 번호를 지정해 실행할 수 있습니다. 기본값은 전체 GPU이고, CPU와 RAM에 동시에 부하를 건 뒤 유휴 온도를 기본 60초간 기록합니다.

```bash
bash run-inspection.sh initial --help
bash run-inspection.sh initial --gpus 0,2
```

동시 부하는 `--burning full|no-disk|gpu-only|cpu-only|off`로 선택합니다. `full`은 CPU·GPU·RAM·NVMe, `no-disk`는 CPU·GPU·RAM입니다. `new`의 기본값은 `full`, 그 외 본 검수와 초기검수의 기본값은 `no-disk`입니다. NVMe는 부팅 디스크와 중복 장치를 제외합니다. 쓰기 가능한 마운트는 임시 파일로 읽기·쓰기를 시험하고, 나머지 NVMe는 읽기 전용으로 시험합니다. `--scratch DIR`로 마운트 경로 범위를 제한할 수 있습니다.

`--burn-seconds N`은 GPU·CPU·RAM·NVMe의 공통 부하 시간입니다. `--gpus all|0,2`는 NVIDIA 버닝과 NCCL에 함께 적용됩니다. 기본값은 전체 GPU이고, NCCL은 선택 GPU가 2장 이상일 때 실행합니다. `cpu-only`와 초기검수는 NCCL을 생략합니다.

## 결과와 구성

- 체크아웃의 `result/inspection_<S/N>/hardware/`에 HW 검수 자료, `result/inspection_<S/N>/software/`에 SW 검수 자료를 저장합니다. `software/manifest.json`은 상태 조회와 재개에 사용합니다.
- 체크아웃의 `result/initial/<날짜>/<시각>/`에 초기검수 결과와 `serial.txt`를 저장합니다.
- 체크아웃의 `logs/`에는 실행 로그, `build/`에는 내려받은 도구와 빌드 결과가 쌓입니다. 별도 위치에 보관하려면 `MANYCORE_STORAGE_ROOT`를 지정합니다.
- `25_burnin.log`는 버닝 요약, `burnin/burn.log`는 줄바꿈을 정리한 GPU 로그입니다. 화면의 제어문자까지 포함한 원본은 `burnin/burn.terminal.log`에 저장합니다.
- `inspection-data.json`에는 하드웨어 검수의 부품 목록, 로그 구획, GPU 상세 및 버닝 센서 기록을 함께 저장합니다. 장비 정보나 시험 결과를 수집하지 못한 필드는 빈 값으로 남깁니다.
- `run-inspection.sh`는 본 검수 종료 시 두 자료 경로를 표시하고 연결 정보를 `software/manifest.json`의 `outputs`에 기록합니다.
- 기존 앱이 호출하는 `functest.sh`도 검수 건별로 자료를 나눠 저장하고, 앱이 찾는 `functest_*/`는 해당 `hardware/`를 가리키는 호환 링크로 만듭니다. `--burn --time N`을 지정하면 같은 검수 건에서 버닝도 수집합니다.
- `setup/`은 설치 스크립트, `inspection-lib/`는 검수 단계와 로그 수집 코드입니다. `migrate-packages.sh --help`에서 패키지 마이그레이션 명령을 확인할 수 있습니다.

## 모의 테스트

```bash
docker build -t manycore-inspection-test -f Dockerfile.test .
docker run --rm --mount "type=bind,source=$PWD,target=/work,readonly" manycore-inspection-test
```
