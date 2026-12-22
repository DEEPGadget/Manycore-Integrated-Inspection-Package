# 임시 루트 패키지 설치 검증

판정: **부분 검증 완료**. `ldap`(`server4`)의 기존 Docker에서 2026-12-22 실행. 호스트 디렉터리·실장비를 마운트하지 않았다.

```bash
bash spikes/isolated-root/probe.sh ubuntu:22.04 ubuntu
bash spikes/isolated-root/probe.sh ubuntu:24.04 ubuntu
bash spikes/isolated-root/probe.sh rockylinux:9 rocky
```

| 이미지 | 초기화/설치 | fio | nvme-cli | stress-ng |
|---|---|---|---|---|
| Ubuntu 22.04 | 이미지 루트 추출 → chroot APT | 3.28 | 1.16 | 0.13.12 |
| Ubuntu 24.04 | 이미지 루트 추출 → chroot APT | 3.36 | 2.8 | 0.17.06 |
| Rocky Linux 9 | 빈 루트 → DNF `--installroot` | 3.35 | 2.16 | 0.19.03 |

세 환경에서 `jq` JSON 처리, `fio`의 임시 일반 파일 1 MiB 쓰기 및 결과 검증, `nvme`·`smartctl`·`stress-ng` 버전 조회 성공. `pciutils`, `ipmitool`, `ethtool`, `dmidecode`, 센서 패키지도 임시 루트에 설치했지만 실제 장치 호출은 하지 않았다. 외부 테스트 컨테이너의 패키지 목록·버전 및 저장소 설정 파일 해시가 실행 전후 일치했고 임시 루트 삭제를 확인했다. 우분투에서 이미지 추출만 한 첫 시도는 `/dev/null`이 없어 APT 검증 단계에서 실패했다. 기본 의사 장치 노드를 임시 루트 안에 준비한 뒤 서명 검증을 유지한 채 통과했다.

**미검증:** Docker 없는 Ubuntu 초기 루트 공급·초기화, RHEL 구독 저장소, 마운트 네임스페이스, 실제 NVMe·GPU와 호스트 드라이버 연동, 실패·시그널 정리 및 운영 스크립트 통합. `nvme`는 버전만 호출했으며 `fio`는 원시 디스크를 사용하지 않았다.
