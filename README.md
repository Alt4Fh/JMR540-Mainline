# JioFi 3 (JMR540 / MDM9607) — Mainline Linux 6.18.67 + Alpine Linux

Mainline Linux `6.18.67` port and lightweight Alpine Linux userspace for the **JioFi 3 (JMR540)** pocket router (`Qualcomm MDM9607`, `256 MiB RAM` with `~152 MiB` Linux memory after modem/DSP reservations, `256 MiB` NAND + microSD rootfs).

> **Note on proprietary firmware blobs:** Modem (`mba.mbn` / `qdsp6sw.mbn`), QCA9377 Wi-Fi (`firmware-sdio-5.bin`), and QCA9377 BT (`rampatch_00230302.bin` / `nvm_00230302.bin`) firmware are copyrighted Qualcomm/OEM binaries and are **not** included here (except the 8 KB `kernel/bdwlan_jmr540.bin` board calibration file). Extract them from your own device's stock `modem` / `recoveryfs` partitions.

---

## Hardware Support Status

| Subsystem | Driver / Implementation | Status |
|---|---|---|
| SoC & Clocks | `qcom-mdm9607` (`gcc`, `apcs`, `a7pll`) | Working |
| Storage | `qcom_nandc` (NAND) + `sdhci-msm` (microSD `mmc1` rootfs & swap) | Working |
| USB Gadget | `ci_hdrc_msm` (`usb0` RNDIS/CDC NCM `192.168.7.1`, serial `ttyGS0`) | Working |
| Wi-Fi | `ath10k_sdio` (`QCA9377` `wlan0` STA + `ap0` AP repeater) | Working |
| LTE Modem | `qcom_q6v5_mss` (`remoteproc0`) + `bam_dmux` (`wwan0`) + `qrtr_smd` / `qmicli` | Working |
| Bluetooth | `hci_uart_qca` (`QCA9377` on `blsp1_uart3` `ttyMSM1` + `pm8019_gpios 2`) + BlueZ + BlueALSA (`a2dp-source` / `a2dp-sink`) | Working |
| Physical Buttons | `pm8941_pwrkey` (`event0`), `pm8941_resin` (`event1`), `gpio-keys` WPS (`event2`) | Working |
| RTC & Thermals | `pm8019-rtc` (`/dev/rtc0`), `pm8019-temp-alarm`, `tsens@4a9000` + `qfprom@a4000` (5 zones) | Working |
| Battery / Charger | PM8019 VADC (`IIO`) + SMB358 I2C (`0x57`) via `jmr-status` | Working |

---

## Repository Layout

```text
.
├── kernel/
│   ├── jmr540-6.18.67.patch       # Unified kernel diff vs upstream Linux 6.18.67
│   ├── qcom-mdm9607-jmr540.dts    # Device Tree for JioFi 3 (JMR540)
│   ├── jmr540.fragment            # Kconfig fragment for MDM9607 + BT + Wi-Fi + LTE
│   └── bdwlan_jmr540.bin          # QCA9377 SDIO board calibration data
├── boot/
│   ├── pack_boot.py               # Packs zImage+DTB + initramfs into Android boot.img
│   └── initramfs_init             # Early init switching root to microSD (/dev/mmcblk1p1)
├── rootfs/
│   ├── etc/                       # OpenRC init scripts, conf.d examples, BT & adblock config
│   ├── sbin/jmr-wifi              # STA / AP / Repeater manager (wpa_supplicant + hostapd + dnsmasq)
│   └── usr/                       # jmr-status, LTE bring-up scripts, adblock list updater
├── webui/
│   ├── index.html                 # Lightweight single-page Wi-Fi / LTE / Bluetooth Web UI
│   └── api.sh                     # POSIX /bin/sh CGI backend (for busybox-extras httpd)
└── stock_tools/
    └── repack.py                  # Helper for repacking stock UBIFS system.img
```

---

## Building the Mainline Kernel (`6.18.67`)

1. Download and extract upstream `linux-6.18.67`:
   ```sh
   wget https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.67.tar.xz
   tar -xf linux-6.18.67.tar.xz
   cd linux-6.18.67
   patch -p1 < ../kernel/jmr540-6.18.67.patch
   ```
2. Configure for ARMv7 (`multi_v7_defconfig` + `qcom` / `jmr540.fragment`):
   ```sh
   export ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-
   make O=build multi_v7_defconfig
   ./scripts/kconfig/merge_config.sh -m -O build build/.config ../kernel/jmr540.fragment
   make O=build olddefconfig
   make O=build -j$(nproc) zImage dtbs modules
   ```
3. Pack `boot.img` with `boot/pack_boot.py` and test via fastboot before flashing `boot`:
   ```sh
   fastboot boot boot_flash.img
   # Once verified:
   fastboot flash boot boot_flash.img
   ```

---

## Lightweight Web UI (`busybox-extras httpd`)

- Served on port `80` by `busybox-extras httpd` (`~580 kB` `VmRSS`, `40 kB` `RssAnon`) via OpenRC service `rootfs/etc/init.d/jmr-webui`.
- Supports configuring & controlling:
  - **Wi-Fi** (`repeater` / `sta` / `ap` / `off`, nearby AP scan, connected client list)
  - **LTE Modem** (`remoteproc0`, SIM state, PLMN/signal, APN config, connect/disconnect)
  - **Bluetooth & Audio** (adapter on/off, BR/EDR + Auto scan, pair/connect/disconnect/remove, BlueALSA `/data/*.mp3|*.wav` playback & volume)
- Access from USB (`http://192.168.7.1/`) or hotspot AP (`http://192.168.10.1/`); WAN LTE (`wwan0`) port `80` is blocked via `iptables`.

### Bluetooth + 2.4 GHz Wi-Fi Note
Because the QCA9377 combo chip shares a single 2.4 GHz RF front-end between Wi-Fi and Bluetooth, `rootfs/etc/bluetooth/main.conf.snippet` enables **`ControllerMode = bredr`** so BLE background radio windows do not cut 2.4 GHz Wi-Fi throughput in half while still supporting Classic BR/EDR Bluetooth audio (A2DP SBC/AAC).
