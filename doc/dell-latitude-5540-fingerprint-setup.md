# **Broadcom ControlVault 3 Fingerprint Setup for `sudo` on Dell Latitude 5540 (Arch Linux)**

A complete, start-to-finish guide for enabling the Broadcom BCM58200 ControlVault 3 fingerprint scanner and configuring it for `sudo` authentication on a Dell Latitude 5540 running Arch Linux.

## **Overview & Tested Hardware**

This guide was verified on the following hardware, OS, and firmware versions:

| Component | Verified Value |
| :---- | :---- |
| **Laptop** | Dell Latitude 5540 |
| **Operating System** | Arch Linux |
| **USB Device ID** | `0a5c:5843` (`Broadcom Corp. BCM58200 ControlVault 3 (FingerPrint sensor + Contacted SmartCard)`) |
| **ControlVault AAI Firmware** | `5.15.21.0` |
| **ControlVault SBI Version** | `240` |
| **Sensor Firmware** | Sensor type `17`, firmware `11.19.0.014` |
| **Driver Stack** | `libfprint-tod` \+ `libfprint-2-tod1-broadcom` (AUR) \+ `broadcom-host-event-shim` |

---

## **Step 1: Install Base Packages and Verify Hardware**

Install `fprintd` and `usbutils` from the official Arch repositories:

```sh
sudo pacman -S --needed fprintd usbutils
```

Verify that the Broadcom ControlVault 3 device is detected over USB:

```sh
lsusb
```

Look for a line matching:

```
ID 0a5c:5843 Broadcom Corp. BCM58200 ControlVault 3 (FingerPrint sensor + Contacted SmartCard)
```

### **Fallback if `lsusb` Is Unavailable**

If `usbutils` is not yet installed, inspect USB devices directly via `sysfs`:

```sh
for d in /sys/bus/usb/devices/*; do [ -f "$d/idVendor" ] && echo "$(cat "$d/idVendor"):$(cat "$d/idProduct") $(cat "$d/manufacturer" 2>/dev/null) $(cat "$d/product" 2>/dev/null)"; done
```

Confirm that `0a5c:5843` appears in the output.

> **Device missing?** Reboot into the Dell BIOS/UEFI setup and ensure the fingerprint reader / ControlVault hardware is enabled under **Security** or **Integrated Devices**.

---

## **Step 2: Why Stock `libfprint` Fails**

If you try to enroll or list fingerprints using Arch's stock `libfprint` package, `fprintd` fails with:

```
NoSuchDevice: No devices available
```

Stock `libfprint` does not include a driver for the Broadcom ControlVault 3 (`0a5c:5843`). This hardware requires:

1. **`libfprint-tod`** — the Touch OEM Driver (TOD) fork of `libfprint`, which supports proprietary OEM plugin libraries.  
2. **`libfprint-2-tod1-broadcom`** — Broadcom's proprietary TOD driver plugin for ControlVault 3\.

Both packages must be installed from the **AUR** (they are not available in the official `pacman` repositories).

---

## **Step 3: Install `libfprint-tod` and `libfprint-2-tod1-broadcom` from the AUR**

`libfprint-tod` conflicts with and replaces the stock `libfprint` package. Accept the replacement prompt during installation.

### **Option A: Using an AUR Helper (`yay` or `paru`)**

With `yay`:

```sh
yay -S libfprint-tod libfprint-2-tod1-broadcom
```

Or with `paru`:

```sh
paru -S libfprint-tod libfprint-2-tod1-broadcom
```

When prompted to remove/replace `libfprint` with `libfprint-tod`, confirm with `y`.

### **Option B: Manual Build (`git clone` \+ `makepkg`)**

Install build prerequisites first:

```sh
sudo pacman -S --needed base-devel git
```

Clone, build, and install `libfprint-tod` first (confirm replacing `libfprint`), then `libfprint-2-tod1-broadcom`:

```sh
mkdir -p ~/src && cd ~/src

git clone https://aur.archlinux.org/libfprint-tod.git
cd libfprint-tod
makepkg -si

cd ~/src
git clone https://aur.archlinux.org/libfprint-2-tod1-broadcom.git
cd libfprint-2-tod1-broadcom
makepkg -si
```

---

## **Step 4: Start `fprintd` and Watch for First-Run Firmware Update**

Restart the `fprintd` service and immediately monitor its journal logs:

```sh
sudo systemctl restart fprintd
sudo journalctl -u fprintd -f
```

> **Important:** On the very first run, the Broadcom driver may flash updated firmware to the ControlVault 3 chip. **Keep the laptop plugged into AC power and do not suspend, reboot, or interrupt the process** while flashing is in progress. If the service fails or times out immediately after a firmware update, restart it once (`sudo systemctl restart fprintd`).

Look for healthy initialization lines matching:

```
AAI 5.15.21.0
SBI 240
Sensor firmware versions in file and on device match
```

Press `Ctrl+C` to exit `journalctl -f` once the device initializes cleanly.

---

## **Step 5: Fix the `Enrollment failed : Device status = (11)` Bug**

### **Symptom**

When attempting `fprintd-enroll` without the fix, you will typically see:

- 10 consecutive `enroll-stage-passed` lines,  
- a brief hang/pause, and then  
- `enroll-unknown-error`.

Checking recent `fprintd` logs confirms the error:

```sh
sudo journalctl -u fprintd -n 40 --no-pager
```

Look for:

```
Device reported an error during enroll: Enrollment failed : Device status = (11)
```

### **Root Cause**

During enrollment, the ControlVault 3 chip sends interrupt type `5` (`CV_GET_HOST_TIMESTAMP_INTERRUPT`) on USB endpoint `0x85` asking for the host's local timestamp. Broadcom's `5.15.x` Linux driver blob never responds to this interrupt, causing the chip to abort the enrollment with `Device status = (11)`.

### **Fix: Build and Install `broadcom-host-event-shim`**

Use the `broadcom-host-event-shim` from `controlvault-fingerprint-passkey-toolkit` to intercept and answer the missing host timestamp event:

```sh
git clone https://github.com/GrecAndrei/controlvault-fingerprint-passkey-toolkit.git
cd controlvault-fingerprint-passkey-toolkit/broadcom-host-event-shim
make clean check
sudo make install
sudo systemctl restart fprintd
```

---

## **Step 6: Enroll and Verify Fingerprints**

Enroll your primary finger (`right-index-finger`):

```sh
fprintd-enroll -f right-index-finger "$USER"
```

Repeatedly touch and lift the sensor gently until enrollment completes.

Verify the enrolled print:

```sh
fprintd-verify -f right-index-finger "$USER"
```

List enrolled fingers:

```sh
fprintd-list "$USER"
```

Expected output confirms `#0: right-index-finger`:

```
found 1 devices
Device at /net/reactivated/Fprint/Device/0
Using device /net/reactivated/Fprint/Device/0
Fingerprints for user <your-username> on Broadcom Sensors (press):
 - #0: right-index-finger
```

### **Optional: Enroll a Backup Finger**

Enrolling a second finger (such as `left-index-finger`) is handy in case your primary finger is wet, bandaged, or at an awkward angle:

```sh
fprintd-enroll -f left-index-finger "$USER"
```

---

## **Step 7: Configure PAM for `sudo` Prompts**

First, inspect the current `/etc/pam.d/sudo` file:

```sh
cat /etc/pam.d/sudo
```

Before editing, a typical Arch `/etc/pam.d/sudo` looks like:

```
#%PAM-1.0
auth		include		system-auth
account		include		system-auth
session		include		system-auth
```

After adding `pam_fprintd.so`, it should have `auth		sufficient	pam_fprintd.so` **directly below `#%PAM-1.0`**:

```
#%PAM-1.0
auth		sufficient	pam_fprintd.so
auth		include		system-auth
account		include		system-auth
session		include		system-auth
```

### **Option A: Add the Line via `sed`**

```sh
sudo sed -i '1a auth\t\tsufficient\tpam_fprintd.so' /etc/pam.d/sudo
```

### **Option B: Edit Manually with `nano`**

```sh
sudo nano /etc/pam.d/sudo
```

Insert `auth		sufficient	pam_fprintd.so` directly below `#%PAM-1.0`, save (`Ctrl+O`, `Enter`), and exit (`Ctrl+X`).

### **Safely Test `sudo`**

> **Safety net:** Keep your **existing terminal window open** (with your current session intact) until you have verified `sudo` in a new terminal.  
> 

1. Open a **new** terminal window.  
2. Run:

```sh
sudo -k && sudo true
```

3. You should be prompted to touch the fingerprint reader.  
4. Confirm that **password fallback** still works if you let the fingerprint prompt time out or fail to match.

---

## **Step 8: Troubleshooting & Maintenance**

- **Clear partial or corrupted prints:** If enrollment gets stuck or prints stop matching reliably, wipe stored fingerprints and restart `fprintd`:

```sh
fprintd-delete "$USER" && sudo systemctl restart fprintd
```

- **Reset a wedged ControlVault chip:** Warm reboots often leave the ControlVault 3 controller powered and in a bad state. Perform a **full cold shutdown for 15–30 seconds** (power off completely, unplug AC if practical, wait 15–30 seconds, then boot back up).  
- **Disable USB autosuspend for `0a5c:5843` (if needed):** If the reader stops responding after idle or resume, check/disable autosuspend for vendor `0a5c` / product `5843` using a udev rule (e.g., `/etc/udev/rules.d/50-broadcom-cv3-power.rules`):

```
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0a5c", ATTR{idProduct}=="5843", TEST=="power/control", ATTR{power/control}="on"
```

  Reload rules with:

```sh
sudo udevadm control --reload-rules && sudo udevadm trigger
```

- **Enrollment & scanning technique:** Use **gentle, centered finger placement** on the sensor and lift cleanly between stages, making small **1–2 mm shifts** during enrollment so the sensor captures a full, reliable print map.

---

## **References**

- [controlvault-fingerprint-passkey-toolkit (GitHub)](https://github.com/GrecAndrei/controlvault-fingerprint-passkey-toolkit)  
- [libfprint-2-tod1-broadcom (AUR)](https://aur.archlinux.org/packages/libfprint-2-tod1-broadcom)  
- [Arch Linux Forums Discussion (Topic 312437\)](https://bbs.archlinux.org/viewtopic.php?id=312437)