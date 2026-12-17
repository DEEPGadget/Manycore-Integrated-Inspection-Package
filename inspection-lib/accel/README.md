# 가속기 어댑터

벤더별 동작은 이 폴더의 `<벤더>.sh` 한 파일에만 둔다. 공통 코드(setup, initial, 버닝, 온도 감시,
대시보드)는 벤더 이름으로 분기하지 않고 `accel_present`로 감지된 어댑터를 돌면서 `accel_call`로 부른다.

새 벤더(예: AMD)를 추가하는 방법
1. `amd.sh`를 만들고 맨 위에서 `accel_register amd`를 호출한다.
2. 아래 함수를 모두 구현한다. 함수 이름은 `accel_<id>_<op>` (id의 `-`는 `_`로).
3. `bash inspection-lib/accel/check.sh`로 빠진 함수가 없는지 확인한다.

| op | 입력 | 출력·동작 |
|---|---|---|
| `label` | | 화면 표시 이름 (예: `NVIDIA`) |
| `thermal_source` | | temperatures.csv의 source 값 (예: `GPU`, `RNGD`) |
| `pci_match` | | `lspci -Dn` 한 줄에 쓰는 awk 조건 (`$2`=클래스:, `$3`=벤더:장치) |
| `driver_ready` | | 드라이버가 동작하면 0 |
| `install_driver` | `<full\|burn\|driver> [설치 스크립트 인자...]` | `setup/`의 설치 스크립트 실행. full=검수 설치 전체, burn=버닝에 필요한 것까지, driver=드라이버만 |
| `burn_tool_ready` | | 버닝 실행 도구가 준비돼 있으면 0 |
| `prepare_burn_tool` | | 버닝 도구 빌드·설치 |
| `temps` | | 칩별 현재 온도 `칩<TAB>°C<TAB>장치한계(없으면 빈칸)` |
| `inventory` | `<결과 폴더>` | `벤더<TAB>장치<TAB>시리얼` |
| `info` | | 사람이 읽는 장치 정보 (nvidia-smi, tt-smi -ls 등) |
| `burn_start` | `<run_dir>` | 전체 칩 부하를 백그라운드로 시작하고 PID를 `accel_burn_pid`에 둔다. 시간은 `$burn_seconds`, 온도 한계는 `accel_temp_limit` |
| `burn_finish` | `<run_dir> <종료 코드> <붙이기 0/1>` | 결과를 `accel_append_burn_result`로 25_burnin에 기록 |

버닝은 `run_burnin`(stress-tests.sh)이 CPU·RAM·NVMe와 모든 가속기 부하를 동시에 시작하고, 온도 감시(thermal-guard)와
대시보드(burn-dashboard)를 공통으로 붙인다. 어댑터는 부하 실행과 결과 정리만 맡는다.

선택 함수 (없으면 공통 기본 동작)

| op | 입력 | 출력·동작 |
|---|---|---|
| `dash_fields` | `<버닝 폴더>` | 대시보드 행 `칩<TAB>PCI<TAB>°C<TAB>한계<TAB>전력<TAB>사용률<TAB>성능<TAB>상태`. 없으면 `temps`로 온도만 표시 |
| `hwmon_name` | | 커널 hwmon 칩 이름 접두어. 있으면 유휴 온도는 hwmon에서 읽고 `temps`로 중복 수집하지 않는다 |
| `diagnostics` | | 현재 폴더에 진단 파일을 만든다 (예: NVIDIA `nvidia-bug-report.log.gz`). 초기검수와 최종 로그 묶음에 첨부 |
| `temp_tool` | | 온도를 읽는 도구 이름 (유휴 온도 CSV의 source 칸, 기본은 벤더 id) |
| `idle_fields` | | 유휴 온도용 `칩<TAB>°C<TAB>사용률`. 없으면 `temps` 사용 |
