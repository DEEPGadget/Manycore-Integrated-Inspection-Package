# MANYCORE Integrated Inspection Package

Use this package to inspect a MANYCORE server before shipment, after an upgrade, or after a repair. It records the installed hardware, prepares and checks the software environment, runs sustained load tests, and saves the evidence for review.

A **burn-in** runs components under load while monitoring temperatures. `ready_for_review` means evidence is available, not that the server passed. Compare the item statuses with the order or service request.

**Choose the entry point by what you are allowed to change.** `burn`, `nccl` and `run` resolve their own prerequisites.

| Goal | Command (from the checkout) | Effect |
| --- | --- | --- |
| Check prerequisites | `sudo ./run-inspection.sh check gpu` | No installation or load. A missing environment is reported. |
| Prepare tools only | `sudo ./run-inspection.sh install common` | Installs in the checkout. No host driver or OS configuration changes. |
| Prepare the detected system | `sudo ./run-inspection.sh install` | Can install missing host drivers. Does not apply OS settings or start burn-in. |
| Review configuration | `sudo ./run-inspection.sh config diff` | Compares managed settings; does not apply them. |
| Run a short accelerator load | `sudo ./run-inspection.sh burn gpu --burn-seconds 60` | Real load with existing drivers. No NCCL test or full report. |
| Review a repaired server without load | `sudo ./run-inspection.sh run --sn SN001 --type software --release rma --burning off --no-nccl` | Gathers evidence and prepares isolated tools; preserves host policy. |

**Do not use `run --release new` on a host that must stay unchanged.** `--fio-profile readonly` limits disk I/O only; it does not disable driver setup, system configuration, or other workloads.

## Contents

- [Before you start](#before-you-start)
- [Get the inspection scripts](#get-the-inspection-scripts)
- [Choose the right inspection](#choose-the-right-inspection)
- [Run a complete inspection](#run-a-complete-inspection)
- [Run independent commands](#run-independent-commands)
- [Choose the load and duration](#choose-the-load-and-duration)
- [Run an accelerator-only check](#run-an-accelerator-only-check)
- [Collect evidence without running tests](#collect-evidence-without-running-tests)
- [Find and review the results](#find-and-review-the-results)
- [Troubleshooting](#troubleshooting)
- [Advanced and maintenance tasks](#advanced-and-maintenance-tasks)
- [Standalone inspection commands](#standalone-inspection-commands)
- [Architecture and policy](docs/architecture.md) · [Package isolation](docs/inspection-tool-isolation.md) · [Maintenance](docs/inspection-handover.md)

## Before you start

1. Open a terminal on the Linux server you want to inspect. Use an account with `sudo` access. You can run `hostname` to check that you are on the intended server.
2. Find the server serial number on the chassis label or order sheet. The examples use `SN001`. Replace it with the actual serial number, and use the same value for both hardware and software inspections.
3. Have the order sheet or service request ready. It tells you which CPUs, memory modules, drives, and accelerators to expect.
4. Allow time for installation, any required reboot, the burn-in, and final log collection. The default burn-in is one hour, followed by at least one minute of idle temperature collection and any applicable communication tests. Run load tests during a maintenance window.
5. For a new software installation, make sure the server can reach its configured package repositories and GitHub. Installation can change drivers, packages, automatic update settings, and GRUB boot settings.

The isolated tool environment supports **x86-64 Ubuntu 22.04/24.04/26.04 and Rocky Linux 9.x**. This is not a vendor support matrix. Fresh isolated CUDA/NCCL and NPU provisioning currently target Ubuntu, not Rocky. Full `config apply all` requires `update-grub`; `grubby` is not supported. The legacy host installers have different OS checks. See [platform limits](docs/inspection-tool-isolation.md#지원-범위).

Run from a persistent, trusted checkout. Use `sudo` for provisioning, load and configuration changes. `collect` does not prepare packages and needs a working `jq` on `PATH`.

## Get the inspection scripts

Run these commands on the server. `git clone` downloads a copy and `cd` opens its directory.

```bash
git clone --branch refactor-v1 https://github.com/DEEPGadget/Manycore-Integrated-Inspection-Package.git
cd Manycore-Integrated-Inspection-Package
bash run-inspection.sh --help
```

These examples describe the `refactor-v1` branch. Check `git status --short --branch` before updating an existing checkout. Do not switch revisions, move the checkout or clean the environment while an inspection is running or waiting for reboot.

## Choose the right inspection

The **inspection type** specifies what to check. The **release type** describes why the server is being inspected. Specify both so the script applies the intended defaults.

| Inspection type | What it does |
| --- | --- |
| `hardware` | Records the parts and their identifiers for comparison with the order. It skips driver installation and load tests. |
| `software` | Records the operating environment and runs the selected tests. Only a NEW software `run` may provision missing host drivers and apply approved settings. |

| Release type | When to use it | Software inspection defaults |
| --- | --- | --- |
| `new` | A new server or a new deployment | Prepare the server, then run `full` burn-in on the CPU, RAM, accelerators, and eligible NVMe drives. |
| `add` | A server with newly added hardware | Use the existing environment and run `no-disk` burn-in on the CPU, RAM, and accelerators. |
| `rma` | A repaired server or one with replaced parts | Use the existing environment and run `no-disk` burn-in. |
| `other` | A case outside the categories above | Use the existing environment and run `no-disk` burn-in. |

`--type` and `--release` are aliases for `--inspection-type` and `--release-type`. For `run` and `start`, a hostname containing `test-ssd` defaults to hardware unless you explicitly select software. **`run` requires a release type.** Compatibility `start` defaults to `new` for load selection only, without the automatic host setup of `run --release new`.

The release picks the **default** profile. It cannot override an explicit choice. For example, `burn cpu --release add` and `burn --burning cpu-only --release-type add` both run CPU and RAM only. A missing or empty value, conflicting values for the same option (including aliases), duplicate GPU numbers or a load request for a hardware inspection stops the command before installation. An explicit `--os-context` is preserved on resume.

## Run a complete inspection

### Check the hardware

```bash
sudo ./run-inspection.sh run --sn SN001 --type hardware --release new
```

When it finishes, open `result/inspection_SN001/hardware/`. Compare the inventory with the order sheet. Use the same S/N for the software inspection so the tool can link the two sets of results.

### Check a new server's software

```bash
sudo ./run-inspection.sh run --sn SN001 --type software --release new --fio-profile readonly
```

`run` requires an explicit release type. **Only `run --release new` for a software inspection** allows automatic missing-driver installation and approved host configuration. Working drivers are not replaced. The controller handles detected vendors sequentially within one foreground job, without a reboot between vendors. No inspection command automatically enables Docker, updates firmware, or reboots the server. The legacy `start` entry point (including a command with no verb) does not opt into host changes.

Isolated tools and workloads need no prior preparation command. Use `--skip-install` with `start` only when the necessary tools are already available. Use `--no-nccl` to skip automatic NCCL setup and testing, or `--no-cuda` to disable both CUDA and NCCL provisioning. An explicit `--nccl FILE` overrides the NCCL test exclusion.

### Install, configure, and run independently

```bash
sudo ./run-inspection.sh platform info
sudo ./run-inspection.sh install common
sudo ./run-inspection.sh check burn
sudo ./run-inspection.sh burn gpu --sn SN001 --burn-seconds 60
sudo ./run-inspection.sh config show
```

`install` accepts one target at a time. With no target it selects `all`; an explicitly empty target is an error. `install driver` handles all detected supported vendors sequentially. Use `install driver nvidia` to narrow that scope. If installation returns `3`, reboot manually and repeat the **install command**, not `resume`.

| Command suffix | What it prepares |
| --- | --- |
| `platform info` / `platform status --burning full` | OS support / existing package and tool versions, without installation |
| `platform init` / `platform install` | Isolated tools for the chosen profile; does not configure the host |
| `install common` | Common tools including CPU and disk utilities |
| `install cuda --version 12.9` | CUDA compiler, headers, runtime and build tools in the isolated root |
| `install nccl --version 12.9` | CUDA-compatible NCCL runtime and headers; **the version selects CUDA**, not NCCL |
| `install gadget-burn` / `install nccl-tests` | Build one NVIDIA program; requires a compatible host driver |
| `install burnin` | Prepare detected accelerator workloads without starting them |
| `config show` / `config diff` | Inspect `updates`, `grub`, `persistence`, or `all` |
| `config apply TARGET` / `config restore TARGET` | Change or restore managed host settings; no package installation |
| `platform clean` / `platform reset` / `clean` | Delete the current OS-specific tool environment, not results or the Ubuntu Base cache. Reset does not rebuild. |

`check` is a readiness check, not a load test. `burn` runs a real workload and resolves missing tool dependencies without installing drivers. Use `nccl` for communication only, `logs` for diagnostics, or a software `run` for the entire workflow.

### Check a server after an upgrade or repair

Choose the command that matches the service request.

```bash
sudo ./run-inspection.sh run --sn SN001 --type software --release add
sudo ./run-inspection.sh run --sn SN001 --type software --release rma
```

Both commands keep host drivers and settings, prepare isolated inspection tools and default to `no-disk`. They still inventory the drives. The default skips NVMe load testing.

### Reboot and continue when prompted

The checkpoint binds explicitly selected GPU numbers to their UUIDs. Numbered selection therefore requires a working NVIDIA query **before** any automatic host change. If discovery is unavailable, prepare the missing driver separately rather than guessing the numbering. For `full`, the checkpoint also binds the selected fio profile contents, not just its path. Restore the original GPU selection and profile before continuing. Older checkpoints without the necessary identity information cannot authorize that workload; keep their evidence and use a separate output directory for a fresh inspection.

If the run prints `awaiting_reboot` or exits with code `3`, note the displayed manifest path. Reboot manually, reconnect, and run `sudo ./run-inspection.sh resume` or repeat the same `run` command with the same S/N, result location and trial options. A changed profile, time limit or disk policy is not authorization to resume. Compatibility `start` cannot resume a NEW inspection. If there are multiple pending runs, specify the manifest. No systemd resume service runs in the background. The tool continues in the saved run directory. If you need to select the run by its manifest path, use the following command with the path printed by the tool.

```bash
sudo bash run-inspection.sh resume /absolute/path/to/manifest.json
```

### Follow progress or stop the load

In another terminal on the same server, open the repository directory and run this command. Add `--output DIR` if the inspection used a custom results directory.

```bash
bash run-inspection.sh status --sn SN001 --inspection-type software --follow
```

The status viewer exits at a stopping point such as a reboot request, a completed stage, or results ready for review. While burn-in is active, the main terminal shows the hottest CPU sensor reading about every five seconds when readings are available.

### Watch the hardware live

The burn-in screen and the standalone monitor share one hardware panel: accelerators and their PCIe link, CPU utilization, temperature, package power, clock and throttling, RAM and swap, BMC DIMM temperatures, each disk's temperature, device thresholds (WCTEMP/CCTEMP) and read/write MB/s, IOPS and busy %, NVMe thermal-throttle counters, and BMC voltages, temperatures and fans.

To watch the same panel without any load, run:

```bash
sudo bash run-inspection.sh monitor -n 5    # redraw every 5 seconds, Ctrl+C to quit
bash run-inspection.sh monitor --once       # print one snapshot without colors
```

Run it as root to include BMC sensors (`ipmitool`), CPU package power (RAPL) and NVMe throttle counters (`nvme smart-log`). Throttle counters show the increase since the monitor started, such as `TMT1 5(+2)`.

The CPU clock line shows the average, lowest and highest thread clock next to the base clock. On Intel CPUs, the kernel's thermal-throttle counters show whether throttling occurred since the load or monitor started. AMD CPUs don't expose these counters. For either vendor, the line turns yellow with `기준 클럭 미만` when the average clock falls below the base clock at 80% or higher utilization. This can also come from a power limit or heavy AVX load. Burn-in saves the samples in `burnin/cpu-clock.csv` and adds a summary to `25_burnin.log`. The summary doesn't change the item's status.

Press **Ctrl+C during burn-in** to stop the active load. The tool keeps the samples collected so far and proceeds to idle temperatures, any applicable NVIDIA GPU communication tests, and final logs. The run records the cancellation in `manifest.json` under `.items["25_burnin"].cancelled`.

## Run independent commands

Each of the following commands starts a fresh run with its own manifest. They do not reload options from an earlier inspection. These are alternatives, not a required sequence.

| Example | Scope |
| --- | --- |
| `sudo ./run-inspection.sh inspect --sn SN001 --type hardware` | Inventory and hardware evidence, no load |
| `sudo ./run-inspection.sh burn cpu --sn SN001 --release rma` | CPU and RAM only, no GPU load or NCCL |
| `sudo ./run-inspection.sh burn full --sn SN001 --fio-profile readonly` | Combined load with read-only NVMe access, no NCCL |
| `sudo ./run-inspection.sh nccl --sn SN001 --gpus 0,1` | NVIDIA communication test only; requires at least two selected GPUs |
| `sudo ./run-inspection.sh logs --sn SN001` | Fresh diagnostic archive without changing an older run |

`sudo ./run-inspection.sh report --sn SN001 --type software` regenerates the JSON for the latest completed inventory of that type, not an unrelated later workload. It does not start an inspection. Use the manifest path printed by each command to locate its evidence. Standalone workloads do not replace an earlier full inspection report.

## Choose the load and duration

Add `--burning PROFILE` to select a profile explicitly.

| Profile | Load |
| --- | --- |
| `full` | CPU, RAM, supported accelerators, and eligible NVMe drives. Default for a new software inspection. |
| `no-disk` | CPU, RAM, and supported accelerators. Default for `add`, `rma`, and `other` software inspections. |
| `gpu-only` | Detected NVIDIA, Furiosa RNGD, and Tenstorrent accelerators. On mixed systems, the detected supported vendors can run together. |
| `cpu-only` | CPU and RAM only. NCCL is skipped. |
| `off` | Skip burn-in. An eligible software run can still run NCCL to test communication between NVIDIA GPUs. |

| Option | Meaning |
| --- | --- |
| `--burn-seconds N` | Duration of the load. The default is 3,600 seconds. For a short trial, set `--burn-seconds 30`. |
| `--idle-seconds N` | Time to sample temperatures after burn-in. The default is 60 seconds. Use 60 to 600 seconds, or `0` to skip this stage for the integrated or standalone burn-in. |
| `--gpus 0,2` | Select NVIDIA GPU numbers for burn-in and NCCL. The default is `all`. A numbered selection requires NVIDIA hardware. Furiosa RNGD and Tenstorrent tests use all detected chips. |
| `--gpu-temp-limit N` | Accelerator (NVIDIA, RNGD, Tenstorrent) burn-in stop temperature in °C. The default is 85 and the allowed range is 1 to 95, including standalone `burn`. The selected NVIDIA GPUs must report idle temperatures below this limit before load starts. Only `initial` fixes the threshold at 70°C. |
| `--cpu-temp-limit N` | CPU burn-in stop temperature in °C. The default is 105 and the allowed range is 1 to 105. |
| `--dimm-temp-limit N` | DIMM (RAM) burn-in stop temperature in °C, read from the BMC. The default is 85 and the allowed range is 1 to 95. |
| `--memory-mib N` | Amount of memory to allocate to the RAM test, in MiB. The default is automatic and adjusts to available memory. |
| `--fio-profile NAME\|FILE` | NVMe load profile for `full`: `heat` (default), `mixed`, `light`, `readonly`, or a custom `.fio` file. The read-only path uses `fio --readonly` and can read raw NVMe devices, including the root and mounted disks, without scratch files. See [fio profiles](fio-profiles/). |
| `--fio FILE` | fio binary to use. The default is `fio` on `PATH`. |
| `--burnin FILE` | Custom NVIDIA launcher. It must support `--no-cpu` even for `full` and `no-disk`. The inspection tool starts and verifies CPU and RAM workers itself, once per load. |
| `--no-nccl` / `--no-cuda` | Skip installing NCCL, or CUDA and NCCL. With either option, NCCL is skipped unless you explicitly supply a test executable with `--nccl FILE`. |

NCCL checks data transfer between at least two selected NVIDIA GPUs. Hardware inspections, `cpu-only`, standalone `burn` and `initial` skip NCCL. `--burning off` alone does **not** suppress it in software `run`. Large selections are grouped by topology; consult `28_nccl.log` for actual groups, exclusions and fallback decisions.

Before the NCCL test, all selected GPUs must report temperatures below `--gpu-temp-limit`. This check applies even to standalone `nccl` and `--burning off`. Missing readings, failed queries and temperatures at or above the limit prevent communication load. An NCCL error does not change the result of an earlier successful burn-in. A thermal stop during burn-in blocks subsequent communication tests.

With a write-capable `full` profile on a new release, the root NVMe may be tested via a temporary file under `/tmp` or `/.sw-inspect-fio.*` with at least 2 GiB free. `heat` and `mixed` target 20% of free space (1–64 GiB). Unmounted raw targets are read only. `--scratch DIR` restricts other writable mount points. The built-in `readonly` profile uses raw reads, including the root NVMe, with `fio --readonly` and no scratch files. A successful query with no eligible target is a skip. A failed NVMe target query blocks the workload.

## Run an accelerator-only check

The `initial` command detects NVIDIA, Furiosa RNGD, and Tenstorrent. By default it runs one hour of accelerator load and then collects idle temperatures for 60 seconds. It uses fixed stop thresholds of **70°C for accelerators, 105°C for the CPU, and 85°C for DIMMs**. The temperature override options above are not supported by `initial`.

`initial` uses existing drivers. Pass `--install-drivers` only to explicitly allow missing driver installation. `--no-burn` skips the burn-in tools; do not combine it with load or cooldown times. Specify each initial-inspection option only once.

All detected accelerators run their load at the same time on one in-place dashboard. While the load runs, the PCIe link of each accelerator is measured; the generation and width are printed at the end and saved as `pcie-link.txt` (`확인 필요` when below the device maximum). If the device is still unavailable after the install, the command asks for a reboot and exits with code 3; run the same command again after rebooting.

```bash
bash run-inspection.sh initial --burn-seconds 30
bash run-inspection.sh initial --gpus 0,2
bash run-inspection.sh initial --no-burn
```

Use the second command only to select NVIDIA GPU numbers. The last command gathers accelerator identifiers and diagnostics without an accelerator load. Find the results under `result/initial/`, grouped by date and time.

## Collect evidence without running tests

Use `collect` on a prepared server to take a one-time inventory and, for software inspection, gather final diagnostics. It uses explicit values for the case ID, S/N, and OS context.

```bash
sudo bash run-inspection.sh collect --case-id SN001-review --sn SN001 \
  --inspection-type software --os-context shipping
```

Use `--os-context shipping` for the shipping OS, `test-ssd` for a test SSD, `test` for a test environment, or `unknown` when the context is unknown. To run tests in this mode, add `--run-tests` and select the desired burn-in profile. A non-`off` profile without `--run-tests` is rejected rather than silently ignored.

## Find and review the results

The CLI prints a JSON object with the `manifest` path when it opens a run. Keep this path to distinguish repeated inspections with the same S/N.

```text
result/inspection_SN001/
├── hardware/                 Latest published hardware evidence
├── software/                 Latest published software evidence
├── cross-check.json          Comparison of hardware and software inventories
└── raw/<UTC run timestamp>/  One run's reports, manifest, originals, and attachments
```

Each published location is a link to a particular run. To see a previous run, open its dated directory under `raw/`. Activating a different profile or release type can create a new run for the same S/N without removing the previous results.

For example, use the following commands to read the device inventory, burn-in report, and available attachments. `less` opens a scrollable view. Press **q** to close it.

```bash
less result/inspection_SN001/software/08_gpu.log
less result/inspection_SN001/software/25_burnin.log
ls -lh result/inspection_SN001/software/attachments/
```

| What to verify | File or directory under `software/` |
| --- | --- |
| CPU, RAM, storage, and accelerators | `05_cpu.log`, `06_memory.log`, `07_storage.log`, `08_gpu.log` |
| Expansion cards, networking, RAID, and PCIe | `09_infiniband.log` through `14_usb.log` |
| PSU, Gadgetini, BIOS, and operating system settings | `15_psu.log` through `24_persistence.log`. Only an explicit NEW software `run` can remediate disabled NVIDIA persistence during collection. |
| Load results and GPU communication | `25_burnin.log`, `26_memory_test.log`, `27_disk_test.log`, `28_nccl.log` |
| Temperature measurements before, during, and after load | `attachments/burnin-temperatures.csv`, with one row per timestamp and one column per sensor. A blank cell means that sensor had no reading at that time. |
| Kernel and management controller events | `30_dmesg.log`, `31_sel.log`, and the complete snapshots `attachments/dmesg.log` and `attachments/ipmi-sel.log` |
| Diagnostic archives and installed versions | `32_log_bundle.log`, `33_system_versions.log`, `34_additional_packages.log`, and `attachments/` |
| Component serial inventory | `35_component_serials.log` — system and component inventory, with serials where available. Expansion cards are listed by PCI address and model. |

Compare the reports against the expected parts and settings. Execution logs and exported inspection logs use `0664`; result directory permissions still control access. Capture the required BIOS or management interface screens for settings that only appear there. Review diagnostic archives before sharing them because they can contain hostnames, network details, usernames, or package information.

For a prepared workload, `manifest.json` lists applicable item IDs in `required_tests`. `items["25_burnin"].started` means there is evidence of load on at least one component. It does not prove that every device ran or that the burn-in passed. For example, CPU and memory workers must produce activity records; a successful process exit alone is not sufficient. A missing, cancelled or failed required result causes `tests_failed` (exit `2`). An intentionally excluded test is not a failure. For example, `--burning off --no-nccl` requests neither workload and does not require working accelerator drivers for the tests. This does not disable NEW host setup or resume checks.

The stage `ready_for_review` means the reports are available. The individual item statuses and your evidence review determine whether the inspection passes. To list items that reported an error or were skipped, run the following command.

```bash
jq -r '.items | to_entries[] | select(.value.status=="error" or .value.status=="not_collected") | "\(.key) \(.value.status)"' \
  result/inspection_SN001/software/manifest.json
```

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Installation is waiting or stopped | Check the foreground output, `logs/run-inspection/`, and `platform status`. A missing dependency is not permission to install it globally. |
| Exit code `3` | For `awaiting_reboot`, manually reboot and resume the saved inspection. For a standalone install, repeat the installation after reboot. `config` does not create a resumable inspection. |
| Exit code `2`, `blocked`, `tests_failed`, or `export_failed` | Check `manifest.json`, `00_prepare.log` and the failed items. `tests_failed` can still publish evidence. Do not treat the presence of a report as success. |
| The disk test is missing | Check `27_disk_test.log`, the selected profile, and the available scratch path. For a new server's root NVMe, verify write access and free space on the root filesystem. |
| No NCCL result | Check the selected NVIDIA GPU count and the reason stated in `28_nccl.log`. |
| A final diagnostic attachment is missing | Read `32_log_bundle.log` and `raw/32_log_bundle.log`. Run `logs` with the same S/N and output location to refresh diagnostics. |
| The results are in a different directory | Check the manifest path printed at startup and whether the run used `--output DIR` or `MANYCORE_STORAGE_ROOT`. |

## Advanced and maintenance tasks

- To change the results location only, use `--output /path/to/results` and reuse that path for later commands and status queries. To relocate the results, logs, and build directories together, set `MANYCORE_STORAGE_ROOT`. When running through `sudo`, pass the variable explicitly, for example `sudo env MANYCORE_STORAGE_ROOT=/path/to/storage bash run-inspection.sh --sn SN001 --inspection-type hardware`.
- For Docker, StorCLI, firmware, kernel management, vendor-specific troubleshooting, and app integration, see the [Inspection handover and maintenance](docs/inspection-handover.md) guide.
- Accelerator support (NVIDIA, Furiosa RNGD, Tenstorrent) lives in vendor adapters under `inspection-lib/accel/`. Every stage (driver setup, burn-in tools, burn-in, temperature guard, dashboard, idle temperatures, diagnostics) goes through them. To add a vendor such as AMD, follow `inspection-lib/accel/README.md` and run `bash inspection-lib/accel/check.sh`.
- Isolated tools live under `.tmp/isolated-root/` in the checkout. The platform validates the environment before reuse. Keep this checkout on persistent storage and do not remove it during a run. See the [isolation design](docs/inspection-tool-isolation.md). `--host-setup`, `--setup`, `--install-docker`, `--driver`, and `--cuda` are not supported inspection options.
- Use `bash run-inspection.sh --help` or `bash run-inspection.sh initial --help` for the full option lists. The `setup/` directory contains installers and `inspection-lib/` contains the inspection stages and diagnostics.

## Standalone inspection commands

Use `bash <script>` to run a module directly, or use the matching `run-inspection.sh` command. Both paths use the same workflow.

| Operation | Standalone script | Integrated command |
| --- | --- | --- |
| Install components | `inspection-lib/install.sh` | `install` |
| System configuration | `inspection-lib/config.sh` | `config` |
| Readiness | `inspection-lib/check.sh` | `check` |
| Re-export existing inspection JSON | `inspection-lib/inspection-data.sh` | `report` |
| Full inspection | `inspection-lib/workflow.sh run --release TYPE` | `run --release TYPE` |
| Resume after reboot | `inspection-lib/workflow.sh resume` | `resume` |
| Check platform / install isolated inspection tools | `inspection-lib/platform.sh info` / `install` | `platform info` / `platform install` |
| Install isolated tools without running load | `inspection-lib/isolated-tools.sh` | `platform install` |
| Initial accelerator inspection | `inspection-lib/initial-inspection.sh` | `initial` |
| Driver-only installation | `inspection-lib/drivers.sh` | `install driver` |
| Prepare accelerator workloads | `inspection-lib/setup.sh` | `install burnin` |
| Hardware inventory | `inspection-lib/collect.sh` | `inspect` |
| Burn-in only | `inspection-lib/stress-tests.sh` | `burn` |
| NVIDIA communication only | `inspection-lib/nccl.sh` | `nccl` |
| Final diagnostic archive | `inspection-lib/log-bundle.sh` | `logs` |
| Status | `inspection-lib/progress.sh` | `status` |
| Live hardware monitor | `inspection-lib/burn-dashboard.sh` | `monitor` |
| Read-only MegaRAID status (`status`, `controllers`, `disks`, `events`) | `inspection-lib/raid.sh` | `raid` |

The standalone scripts and the CLI reuse the same modules. Internal helper libraries are sourced, not commands.

On Ubuntu, the first isolated preparation downloads Ubuntu Base once into `.tmp/isolated-root/cache/`. Later runs validate the existing tool environment and reuse the verified archive when a new root is needed. If the archive is corrupt, preparation downloads and verifies a replacement. APT still needs access to package repositories. Rocky Linux does not use an Ubuntu Base archive.
