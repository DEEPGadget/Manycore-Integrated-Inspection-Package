# Inspection handover and maintenance

Use the [operator guide](../README.md) for commands and the [architecture guide](architecture.md) for the `refactor-v1` policy. Use the same checkout and revision for the whole run, including a manual reboot.

## Execution and handoff

Use the same serial number for hardware and software inspections. The entry point can read the serial number from SMBIOS, the system firmware's inventory, but supplying `--sn` explicitly makes it easier to match both runs to the order.

- The hardware run inventories the server and exports data for the existing inspection app. The software run uses the selected release and load profiles. The [mode and release tables](../README.md#choose-the-right-inspection) explain the defaults.
- A hostname containing `test-ssd` selects hardware inspection when you omit the inspection type in `run` or `start`. Explicit OS context takes precedence over the hostname. To run software inspection there, explicitly pass `--inspection-type software`. Recognized inspection SSDs and USB media are excluded from applicable inventory tables. Kernel and diagnostic originals can still contain those devices.
- For `awaiting_reboot`, read `reboot_reasons` in the manifest and keep the checkout, isolated root and result directory intact. Manually reboot, reconnect and repeat the same `run` command or use `sudo ./run-inspection.sh resume [manifest.json]`. A standalone installer returning `3` does not create this checkpoint.
- A numbered GPU request depends on its NVIDIA UUID mapping. A `full` checkpoint also stores a digest of the parsed fio profile input. Never substitute a different profile at the same path during a reboot. If an older checkpoint lacks the required identity data, preserve it and start a new inspection in a different output directory.
- `inspect`, `burn`, `nccl` and `logs` each create independent evidence. They do not reapply saved options. Only a matching NEW software `run` or explicit `resume` may continue a reboot checkpoint.
- While burn-in is running, the terminal shows the highest available CPU sensor reading about every five seconds. If an operator presses **Ctrl+C** during burn-in, the tool stops the active load and retains the partial results. The integrated workflow continues with idle temperatures, eligible NCCL tests, and final diagnostics. The manifest records a manual cancellation in `.items["25_burnin"].cancelled`.
- A custom NVIDIA `--burnin` launcher must support `--no-cpu`. The controller owns CPU and memory workers and checks their activity independently. A successful exit with no evidence of work is not a successful test. Check selected GPU idle temperatures before both burn-in and NCCL, including communication-only runs.
- `status --follow` follows a run until a stopping point is reached. Use the manifest path printed at startup to inspect an exact run, particularly when the latest published link points elsewhere.

## Code map

| Path | Responsibility |
| --- | --- |
| [run-inspection.sh](../run-inspection.sh) | Parses options, identifies the host, selects the mode, and handles reboot checkpoints. |
| [workflow.sh](../inspection-lib/workflow.sh) and [setup.sh](../inspection-lib/setup.sh) | Run the integrated workflow and verify prerequisites. Standalone commands invoke the matching module directly. |
| [install.sh](../inspection-lib/install.sh), [drivers.sh](../inspection-lib/drivers.sh), [config.sh](../inspection-lib/config.sh) | Separate component installation, missing-driver policy and settings. The host-changing legacy `setup/setup-inspection.sh` is not invoked by the integrated workflow. Its exit code `3` means manual reboot required, not a resumable inspection. |
| [accelerators.sh](../inspection-lib/accelerators.sh) and [collect.sh](../inspection-lib/collect.sh) | Detect accelerator PCI IDs, call vendor utilities, and collect device inventory and operating system settings. |
| [stress-tests.sh](../inspection-lib/stress-tests.sh), [nccl.sh](../inspection-lib/nccl.sh), [nvme-burn.sh](../inspection-lib/nvme-burn.sh), [thermal-guard.sh](../inspection-lib/thermal-guard.sh), and [idle-temperatures.sh](../inspection-lib/idle-temperatures.sh) | Run workloads, supervise temperatures, and write temperature records. |
| [rngd-burn.sh](../inspection-lib/rngd-burn.sh), [tt-burnin.sh](../inspection-lib/tt-burnin.sh), and [nccl.sh](../inspection-lib/nccl.sh) | Run the vendor-specific workloads and provision NVIDIA communication tests. |
| [results.sh](../inspection-lib/results.sh) and [inspection-data.sh](../inspection-lib/inspection-data.sh) | Manage run history, the manifest, hardware/software cross-checks, and app exports. |
| [log-bundle.sh](../inspection-lib/log-bundle.sh) and [execution-log.sh](../inspection-lib/execution-log.sh) | Collect final attachments and mirror terminal output into per-script execution logs. |
| [functest.sh](../functest.sh) | Provides the compatibility entry point for the existing hardware inspection app. Existing `--burn --time N` calls perform inventory collection. |

## Installation and vendor notes

Validate on a designated test server. Use `install common` for isolated tools only. `install` without a target and `install driver` can change the host. Review `config diff` before applying settings. The legacy `setup/` utilities below may modify host packages or boot configuration independently of the inspection CLI.

### NVIDIA and NCCL

Use `install driver nvidia --version 580-open` to request a driver variant, or `install cuda --version 12.9` and `install nccl --version 12.9` for isolated user-space components. The commands are separate. A healthy installed driver is not replaced. Do not pass `--driver` or `--cuda` to `run`.

The isolated NVIDIA builder uses a pinned gadget-burn revision and PTX compilation because the build root does not expose GPUs. Check `logs/run-inspection/` for provisioning failures. The burn-in summary takes GPU peaks from both the temperature monitor and the burner CSV. The original formatted terminal stream, including control characters, is in `burnin/burn.terminal.log`. The cleaned stream is in `burnin/burn.log`.

NCCL needs at least two selected NVIDIA GPUs. When more than eight NVIDIA GPUs are selected, the test runs in topology groups of at most eight GPUs each — GPUs in the same PCIe/NVLink domain (no `SYS` separation) are grouped together and evenly split when a domain exceeds eight. The CUDA driver supports at most eight PCIe peer mappings, so a larger single communicator fails with `Cuda failure 711 'peer mapping resources exhausted'` (NVIDIA/nccl#1874). If `nvidia-smi topo -m` cannot be read, the selection is split evenly in order and the report states so; GPUs isolated by `SYS` from every other selected GPU are excluded from grouping and recorded in the report. The tool compares default settings with a request to enable GPU peer-to-peer communication in `28_nccl.log`. Review `28_nccl.log` separately. A missing dependency can leave other workloads running but must not count as an NCCL pass.

`24_persistence` records NVIDIA persistence mode. `config apply persistence` changes the runtime setting only. On a fresh `run --type software --release new`, if persistence is still disabled, the collector may install and restart `nvidia-persistence.service` for boot-time persistence. This is not a resume service. Other collection paths only report the observed state. `config restore persistence` does not remove this unit.

### Furiosa RNGD

RNGD reuses a prepared burner or provisions the pinned source in the Ubuntu isolated root. See [isolation and prerequisites](inspection-tool-isolation.md). For failures, check the active kernel’s DKMS status, device access, `furiosa-smi info --format full` and `setup-rngd-burn.log` in the isolated root.

### Tenstorrent

The [Tenstorrent installer](../setup/install-tenstorrent.sh) installs TT-KMD and TT-SMI from the vendor APT repository. Only a standalone full installer may fall back when the APT build of TT-SMI fails at runtime. The driver-only path does not use Python fallback. The full installer uses the same version of the official Python distribution in `/opt/manycore/tt-smi/` and links it from `/usr/local/bin/tt-smi`.

- For a `tt_umd` import error, check `command -v tt-smi`, `tt-smi --version`, and `tt-smi -ls`. A missing `Description` field was observed in the Ubuntu 24.04 `python3-pyluwen` 0.8.2 package. Check that warning separately from runtime imports.
- New inspection runs do not schedule firmware updates. A firmware change is a separate maintenance operation. Inspect pre-refactor checkpoints before resuming: legacy checkpoints are not accepted by the new resume path.
- Software burn-in uses TT-Burnin for all Tenstorrent chips. The summary is in `25_burnin.log`, the original is in `raw/25_tt_burnin.log`, and sampled chip temperatures are in `burnin-tt/temperatures.tsv`. Use `sudo ./run-inspection.sh install burnin` to prepare the detected workloads without starting them.
- If TT-Burnin reports `Failed to set power state`, check the firmware. TT-Burnin 0.4.5 requires firmware 18.12 or later for this operation.

The [firmware utility](../setup/update-tt-firmware.sh) verifies the official bundle for one local board. Prepare TT-KMD first. `--check` inspects compatibility and the bundle. `--apply` writes the firmware when an upgrade is required.

```bash
sudo bash setup/update-tt-firmware.sh --check --version 19.6.0
sudo bash setup/update-tt-firmware.sh --apply --version 19.6.0
```

### Docker, StorCLI, and Gadgetini

- Neither `install` nor `run` installs Docker. The [standalone Docker installer](../setup/install-docker.sh) is a separate host-changing maintenance command.
- The legacy host setup checks for Broadcom/LSI MegaRAID before installing StorCLI. Its default package version is `007.2705.0000.0000`. Use a controller-specific vendor package if needed; it must provide `/opt/MegaRAID/storcli/storcli64`. Inspection and version collection use only this path and do not search `PATH`.
- The integrated workflow does not install Gadgetini. Treat [Gadgetini setup](../setup/install-gadgetini.sh) as a separate host service installation.

```bash
sudo bash setup/install-docker.sh
sudo bash setup/install-storcli.sh
sudo bash setup/install-storcli.sh --package /path/to/vendor-storcli.zip
```

### Package inventory and Ubuntu kernel management

The package export in `attachments/installed-packages.tsv` lists the installed packages and versions. `34_additional_packages.log` and `attachments/additional-packages.tsv` report additional packages after excluding the OS baseline and known inspection dependencies. Without OS install history, the tool reports the remaining manually installed package candidates. Export a clean baseline from the same distribution and version to improve that comparison.

```bash
bash migrate-packages.sh export > os-baseline.tsv
sudo env MANYCORE_OS_BASELINE=/absolute/path/to/os-baseline.tsv bash run-inspection.sh --sn SN001 --inspection-type software
```

The [kernel manager](../setup/manage-kernels.sh) supports listing, installation, selecting the next boot kernel, and cleanup on Ubuntu. With no command, or without a kernel version for the relevant operation, use the interactive menu to select a generic kernel. `cleanup --dry-run` previews removal, and cleanup preserves the running kernel. When removing HWE kernels, the tool can switch to the corresponding GA track if a suitable candidate exists. In the following examples, replace the kernel version with one listed for the target server.

```bash
bash setup/manage-kernels.sh list
sudo bash setup/manage-kernels.sh install 6.8.0-100-generic
sudo bash setup/manage-kernels.sh boot 6.8.0-100-generic
sudo bash setup/manage-kernels.sh cleanup --dry-run
```

## Evidence and acceptance

```text
result/
├── inspection_<S/N>/
│   ├── raw/<UTC run timestamp>/
│   │   ├── manifest.json
│   │   ├── inspection-data.json
│   │   ├── raw/
│   │   └── attachments/
│   ├── hardware -> published hardware evidence
│   ├── software -> published software evidence
│   └── cross-check.json -> comparison of the published inventories
└── initial/<date>/<time>/
    ├── serial.txt
    ├── dmesg.log
    └── inspection_*/raw/...
logs/<script name>/
build/
```

The manifest records stages, item status, and attachment paths. Check `required_tests`, `failed_tests` and individual `items` rather than inferring execution from a temperature CSV. An NCCL-only failure does not invalidate a successful burn-in. `inspection-data.json` contains app-oriented inventory, report sections, and available GPU and sensor records. Unavailable fields can be empty. Once both inventories are available, check `cross-check.json` for missing or differing components and serials. The compatibility `functest_*/` links point to the hardware export.

| Evidence to capture | Where to look |
| --- | --- |
| CPU, DIMM slots, drives, and accelerators | `05_cpu.log` through `08_gpu.log`. Verify DIMM slots and Bank Locator values. The NVIDIA log includes the `nvidia-smi` display and the GPU index, PCI address, and serial table. |
| InfiniBand, expansion cards, RAID, and PCIe | `09_infiniband.log` through `12_pcie.log`. Full PCIe inventory is in `raw/12_pcie-inventory.log`. |
| Network, USB, PSU, and Gadgetini | `13_network.log` through `17_pwm.log`. Use the Gadgetini interface to verify graphs and hardware controls that the host cannot read directly. |
| BIOS, boot options, power, and updates | `18_timezone.log` through `24_persistence.log`. Capture any screen-only BIOS settings, including ACS and Resizable BAR, from the BIOS interface. |
| Burn-in and cooldown | `25_burnin.log` through `28_nccl.log`. Temperature samples under load and at idle are combined into `attachments/burnin-temperatures.csv`. Per-category cooldown CSV files are under `idle-temperatures/`. |
| Management events and diagnostics | `29_raid_events.log` through `32_log_bundle.log`. Attachments include complete `dmesg.log` and `ipmi-sel.log` snapshots, `log-grabber.tar.gz`, `var-log.tar.gz`, and the NVIDIA bug report where applicable. |
| OS version and software packages | `33_system_versions.log`, `34_additional_packages.log`, and `attachments/installed-packages.tsv`. |
| Component serial inventory | `35_component_serials.log` — system S/N and component inventory. Serial numbers appear where the device or firmware exposes them; expansion cards are listed by PCI address and model. The app import `hw/serials.csv` reuses the component inventory. |
| App import | `hardware/hw/serials.csv`, `hardware/hw/inspect.log`, and `hardware/gpu/`. |

Use `cat result/inspection_SN001/software/08_gpu.log` to display the GPU report for a screenshot. Verify the S/N and inspection timestamp. For a test SSD run, check the environment label near the top. Before sharing full diagnostics, confirm which files the recipient needs.

If the Log-Grabber archive is missing, inspect `32_log_bundle.log` and `raw/32_log_bundle.log`. The collector runs `SKIP_TOOLS=1 bash deepgadget-log-grabber.sh log-grabber` from its temporary collection directory.

## Verify changes

Keep test fixtures outside the checkout. Verify the integrated CLI, not just sourced functions, using isolated test systems and mocked hardware. Check that ADD/RMA do not invoke driver installation, OS configuration or persistence remediation. Exercise failed dependencies, manual resume and result publication. Validate physical devices, temperatures and real workloads separately on an approved test system.

A Tenstorrent P150B previously completed an eight-second initial burn-in and saved results with firmware `19.6.0.0`. The chip idle temperature was unavailable in that run. The Furiosa RNGD initial inspection's serial parsing, burn-in path, and 70°C limit were verified in mocks. Hardware validation of that path remains outstanding.
