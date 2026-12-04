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

NVIDIA 초기검수는 GPU 번호를 지정해 실행할 수 있습니다. 기본값은 전체 GPU이고, 버닝 후 유휴 온도는 기본 60초간 기록합니다.

```bash
bash run-inspection.sh initial --help
bash run-inspection.sh initial --gpus 0,2
```

## 결과와 구성

- `~/manycore-sw-inspection/result/inspection_<S/N>/`에 본 검수 결과를 저장합니다.
- `~/manycore-sw-inspection/result/initial/<날짜>/<시각>/`에 초기검수 결과와 `serial.txt`를 저장합니다.
- `~/manycore-sw-inspection/logs/`에는 실행 로그, `~/manycore-sw-inspection/build/`에는 내려받은 도구와 빌드 결과가 쌓입니다.
- `setup/`은 설치 스크립트, `inspection-lib/`는 검수 단계와 로그 수집 코드입니다. `migrate-packages.sh --help`에서 패키지 마이그레이션 명령을 확인할 수 있습니다.

## 모의 테스트

```bash
docker build -t manycore-inspection-test -f Dockerfile.test .
docker run --rm --mount "type=bind,source=$PWD,target=/work,readonly" manycore-inspection-test
```
