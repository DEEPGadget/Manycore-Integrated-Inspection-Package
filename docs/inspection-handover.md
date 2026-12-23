# Inspection handover and maintenance

Use the [operator guide](../README.md) to run a server inspection from start to finish. This document covers implementation, evidence handoff, and maintenance. Run the commands from the root of the `DEEPGadget/Manycore-Integrated-Inspection-Package` repository on the `main` branch.

## Execution and handoff

Use the same serial number for hardware and software inspections. The entry point can read the serial number from SMBIOS, the system firmware's inventory, but supplying `--sn` explicitly makes it easier to match both runs to the order.

- The hardware run inventories the server and exports data for the existing inspection app. The software run uses the selected release and load profiles. The [mode and release tables](../README.md#choose-the-right-inspection) explain the defaults.
- A hostname containing `test-ssd` selects hardware inspection when you omit the inspection type in `start`. To run software inspection there, explicitly pass `--inspection-type software`. Recognized inspection SSDs and USB media are excluded from applicable inventory tables. Kernel and diagnostic originals can still contain those devices.
- Exit code `3` or `awaiting_reboot` means the saved run is waiting for a reboot. Check `raw/setup.log` or `logs/setup-inspection/` for the reason, such as a kernel module change or boot settings that are not active yet. After rebooting, run the same `start` command or use `sudo bash run-inspection.sh resume /absolute/path/to/manifest.json`.
- In a staged run, `step prepare` prepares the host, `step baseline` collects its inventory and configuration, and `step tests` runs the selected tests. Software `step tests` also produces diagnostic attachments. `step logs` refreshes diagnostics and publishes the software link. It preserves existing temperature attachments. The burn-in stage creates the combined temperature CSV.
- While burn-in is running, the terminal shows the highest available CPU sensor reading about every five seconds. If an operator presses **Ctrl+C** during burn-in, the tool stops the active load and retains the partial results. The integrated workflow continues with idle temperatures, eligible NCCL tests, and final diagnostics. The manifest records a manual cancellation in `.items["25_burnin"].cancelled`.
- `status --follow` follows a run until a stopping point is reached. Use the manifest path printed at startup to inspect an exact run, particularly when the latest published link points elsewhere.

## Code map

| Path | Responsibility |
| --- | --- |
| [run-inspection.sh](../run-inspection.sh) | Parses options, identifies the host, selects the mode, and handles reboot checkpoints. |
| [steps.sh](../inspection-lib/steps.sh) and [setup.sh](../inspection-lib/setup.sh) | Run inspection stages, validate preparation, and reuse shared builds. |
| [setup-inspection.sh](../setup/setup-inspection.sh) | Configures the package environment, installs common and vendor tools, and applies power and boot settings. |
| [accelerators.sh](../inspection-lib/accelerators.sh) and [collect.sh](../inspection-lib/collect.sh) | Detect accelerator PCI IDs, call vendor utilities, and collect device inventory and operating system settings. |
| [stress-tests.sh](../inspection-lib/stress-tests.sh), [nvme-burn.sh](../inspection-lib/nvme-burn.sh), [thermal-guard.sh](../inspection-lib/thermal-guard.sh), and [idle-temperatures.sh](../inspection-lib/idle-temperatures.sh) | Run workloads, supervise temperatures, and write temperature records. |
| [rngd-burn.sh](../inspection-lib/rngd-burn.sh), [tt-burnin.sh](../inspection-lib/tt-burnin.sh), and [nccl.sh](../inspection-lib/nccl.sh) | Run the vendor-specific workloads and provision NVIDIA communication tests. |
| [results.sh](../inspection-lib/results.sh) and [inspection-data.sh](../inspection-lib/inspection-data.sh) | Manage run history, the manifest, hardware/software cross-checks, and app exports. |
| [log-bundle.sh](../inspection-lib/log-bundle.sh) and [execution-log.sh](../inspection-lib/execution-log.sh) | Collect final attachments and mirror terminal output into per-script execution logs. |
| [functest.sh](../functest.sh) | Provides the compatibility entry point for the existing hardware inspection app. Existing `--burn --time N` calls perform inventory collection. |

## Installation and vendor notes

Validate installation changes on a test server with administrator access and access to the configured package repositories and GitHub. Before running `prepare` on a customer server, confirm that the software installation is part of the work order. It can change packages, automatic updates, power settings, and GRUB.

### NVIDIA and NCCL

The integrated command accepts `--driver` and `--cuda`. The standalone [NVIDIA installer](../setup/install-nvidia.sh) uses `--driver-version` and `--cuda-version`. When the driver, CUDA, and test tools are already available, `start --skip-install` bypasses host installation.

The NVIDIA burner builds from `build/projects/gadget-burn/` using `make clean` and `make`. A lock protects the shared build while it is in use. Check `raw/build-gadget-burn.log` for build failures. The burn-in summary takes GPU peaks from both the temperature monitor and the burner CSV. The original formatted terminal stream, including control characters, is in `burnin/burn.terminal.log`. The cleaned stream is in `burnin/burn.log`.

NCCL needs at least two selected NVIDIA GPUs. When more than eight NVIDIA GPUs are selected, the test runs in topology groups of at most eight GPUs each — GPUs in the same PCIe/NVLink domain (no `SYS` separation) are grouped together and evenly split when a domain exceeds eight. The CUDA driver supports at most eight PCIe peer mappings, so a larger single communicator fails with `Cuda failure 711 'peer mapping resources exhausted'` (NVIDIA/nccl#1874). If `nvidia-smi topo -m` cannot be read, the selection is split evenly in order and the report states so; GPUs isolated by `SYS` from every other selected GPU are excluded from grouping and recorded in the report. The tool compares default settings with a request to enable GPU peer-to-peer communication in `28_nccl.log`. Builds of `all_reduce_perf` are cached under `build/nccl-tests/cuda-<version>/` by the exact CUDA compiler and installed NCCL package versions. With an existing driver setup, the inspection can reuse that cache or build from installed CUDA and NCCL packages. For ADD and RMA, the burn-in can proceed if NCCL preparation fails. Review the NCCL item separately.

Software inspections also watch NVIDIA persistence mode (`24_persistence`). When any GPU reports it disabled, the inspection installs `setup/nvidia-persistence.service` into `/etc/systemd/system` and enables it for the next boot. It then restarts the unit to run `nvidia-smi -pm 1` immediately, even when systemd still marks it `active (exited)`. The inspection records the before/after state and any failure in `24_persistence.log`. This compensates for `nvidia-persistenced` occasionally not applying persistence mode. Hardware inspections and collection-mode runs never modify the host; without root or systemctl the skipped action is recorded in the item.

### Furiosa RNGD

The [Furiosa installer](../setup/install-furiosa.sh) configures the driver. The [RNGD build script](../setup/build-rngd-burn.sh) prepares the vendor burner and its Rust tools in `build/rngd-burn/<revision>/rngd-tools/`. A shared lock protects the build and burn-in. For driver or device-access problems, check the active kernel's DKMS status, device permissions, `furiosa-smi info --format full`, and the logs under `logs/install-furiosa/` and `logs/build-rngd-burn/`.

### Tenstorrent

The [Tenstorrent installer](../setup/install-tenstorrent.sh) installs TT-KMD and TT-SMI from the vendor APT repository. If the APT build of TT-SMI fails at runtime, the installer uses the same version of the official Python distribution in `/opt/manycore/tt-smi/` and links it from `/usr/local/bin/tt-smi`.

- For a `tt_umd` import error, check `command -v tt-smi`, `tt-smi --version`, and `tt-smi -ls`. A missing `Description` field was observed in the Ubuntu 24.04 `python3-pyluwen` 0.8.2 package. Check that warning separately from runtime imports.
- A new software `step prepare` checks the running and SPI firmware versions. If both are at least 19.6.0, it skips the upgrade. It verifies the single local board and the official bundle before upgrading an older version to 19.6.0. If driver installation needs a reboot, the pending firmware check runs on subsequent `step prepare`, `step tests`, or `resume`. A firmware preparation failure stops the workflow before load testing. Details are in `raw/setup-tt-firmware.log`.
- Software burn-in uses TT-Burnin for all Tenstorrent chips. The summary is in `25_burnin.log`, the original is in `raw/25_tt_burnin.log`, and sampled chip temperatures are in `burnin-tt/temperatures.tsv`. If an already prepared environment needs the burner, run `sudo bash setup/install-tt-burnin.sh`.
- If TT-Burnin reports `Failed to set power state`, check the firmware. TT-Burnin 0.4.5 requires firmware 18.12 or later for this operation.

The [firmware utility](../setup/update-tt-firmware.sh) verifies the official bundle for one local board. Prepare TT-KMD first. `--check` inspects compatibility and the bundle. `--apply` writes the firmware when an upgrade is required.

```bash
sudo bash setup/update-tt-firmware.sh --check --version 19.6.0
sudo bash setup/update-tt-firmware.sh --apply --version 19.6.0
```

### Docker, StorCLI, and Gadgetini

- Docker is opt-in through `--install-docker`. On NVIDIA hosts this also configures NVIDIA Container Toolkit for Docker. The container CUDA version comes from the image tag and must be supported by the host NVIDIA driver. The standalone [Docker installer](../setup/install-docker.sh) can be run when Docker is needed separately.
- The setup checks for Broadcom/LSI MegaRAID before installing StorCLI. Its default package version is `007.2705.0000.0000`. Use a controller-specific vendor package if needed; it must provide `/opt/MegaRAID/storcli/storcli64`. Inspection and version collection use only this path and do not search `PATH`.
- In a new software `step prepare`, Gadgetini installation is limited to serial numbers beginning with `DG5` through `DG9`. Its installer clones the current source. When the USB link is available, setup checks the error-priority journal for its two services during startup and records the result. Without the link, setup reports that Gadgetini is waiting for it.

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

The manifest records stages, item status, and attachment paths. `inspection-data.json` contains app-oriented inventory, report sections, and available GPU and sensor records. Unavailable fields can be empty. Once both inventories are available, check `cross-check.json` for missing or differing components and serials. The compatibility `functest_*/` links point to the hardware export.

| Evidence to capture | Where to look |
| --- | --- |
| CPU, DIMM slots, drives, and accelerators | `05_cpu.log` through `08_gpu.log`. Verify DIMM slots and Bank Locator values. The NVIDIA log includes the `nvidia-smi` display and the GPU index, PCI address, and serial table. |
| InfiniBand, expansion cards, RAID, and PCIe | `09_infiniband.log` through `12_pcie.log`. Full PCIe inventory is in `raw/12_pcie-inventory.log`. |
| Network, USB, PSU, and Gadgetini | `13_network.log` through `17_pwm.log`. Use the Gadgetini interface to verify graphs and hardware controls that the host cannot read directly. |
| BIOS, boot options, power, and updates | `18_timezone.log` through `24_persistence.log`. Capture any screen-only BIOS settings, including ACS and Resizable BAR, from the BIOS interface. |
| Burn-in and cooldown | `25_burnin.log` through `28_nccl.log`. Temperature samples under load and at idle are combined into `attachments/burnin-temperatures.csv`. Per-category cooldown CSV files are under `idle-temperatures/`. |
| Management events and diagnostics | `29_raid_events.log` through `32_log_bundle.log`. Attachments include complete `dmesg.log` and `ipmi-sel.log` snapshots, `log-grabber.tar.gz`, `var-log.tar.gz`, and the NVIDIA bug report where applicable. |
| OS version and software packages | `33_system_versions.log`, `34_additional_packages.log`, and `attachments/installed-packages.tsv`. |
| Component serial inventory | `35_component_serials.log` — System, CPU, Mainboard, DIMM, Storage, GPU, and expansion-card serials read from the baseline raw logs during collection. The app import `hw/serials.csv` carries the same rows. CPU serials stay blank unless the vendor exposes them in SMBIOS. |
| App import | `hardware/hw/serials.csv`, `hardware/hw/inspect.log`, and `hardware/gpu/`. |

Use `cat result/inspection_SN001/software/08_gpu.log` to display the GPU report for a screenshot. Verify the S/N and inspection timestamp. For a test SSD run, check the environment label near the top. Before sharing full diagnostics, confirm which files the recipient needs.

If the Log-Grabber archive is missing, inspect `32_log_bundle.log` and `raw/32_log_bundle.log`. The collector runs `SKIP_TOOLS=1 bash deepgadget-log-grabber.sh log-grabber` from its temporary collection directory.

## Verify changes

Run the [mock suite](../README.md#mock-tests) to verify argument handling, logs, and branch behavior. Then use a test server with the applicable vendor hardware to confirm that the driver enumerates the devices, a short burn-in runs, and the serial numbers, temperatures, and raw logs are saved.

A Tenstorrent P150B previously completed an eight-second initial burn-in and saved results with firmware `19.6.0.0`. The chip idle temperature was unavailable in that run. The Furiosa RNGD initial inspection's serial parsing, burn-in path, and 70°C limit were verified in mocks. Hardware validation of that path remains outstanding.
