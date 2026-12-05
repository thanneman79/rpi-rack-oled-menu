# Raspberry Pi Rack OLED Status Menu

Self-contained, idempotent deployment script and Python daemon for a **0.91" I2C SSD1306 OLED (128×32)**, **front-panel Power & Activity LEDs**, and a **momentary push button** across **Raspberry Pi 3, Pi 4, and Pi 5** nodes running Raspberry Pi OS (Bookworm / Trixie, Python 3.11–3.13+).

Built with `gpiozero` + `python3-lgpio` (no legacy `RPi.GPIO`), so the exact same code runs across BCM2837 (Pi 3), BCM2711 (Pi 4), and RP1 (Pi 5).

---

## One-Line Install

Run this on any Raspberry Pi (as your normal user with `sudo` privileges):

```bash
curl -fsSL https://raw.githubusercontent.com/thanneman79/rpi-rack-oled-menu/main/deploy-oled.sh | sudo bash
```

The installer:
1. Enables I2C (`raspi-config nonint do_i2c 0`).
2. Installs APT dependencies (`python3-venv`, `python3-dev`, `i2c-tools`, `libjpeg-dev`, `zlib1g-dev`, `libfreetype6-dev`, `python3-lgpio`).
3. Creates `~/oled_menu/venv` with `--system-site-packages` and installs `adafruit-circuitpython-ssd1306`, `pillow`, `gpiozero`, `Adafruit-Blinka-Raspberry-Pi-PWM`, `rpi_ws281x`, and `gpiod>=2.2.2,<3` (preventing interactive Blinka prompts on Python 3.13+).
4. Writes `~/oled_menu/oled_menu.py`.
5. Configures, enables, and starts `oled-menu.service` under `systemd`.

---

## Multi-Node Fleet Rollout

To deploy across multiple Pis from your workstation over SSH:

```bash
for node in tomato@10.0.0.5 tomato@10.0.0.6 tomato@10.0.0.7; do
  echo ">>> Deploying to $node <<<"
  ssh -t "$node" "curl -fsSL https://raw.githubusercontent.com/thanneman79/rpi-rack-oled-menu/main/deploy-oled.sh | sudo bash"
done
```

---

## Hardware Wiring (40-Pin GPIO Header)

Designed as two compact clusters at the top and bottom of the 40-pin header:

| Component | Lead / Pin | Physical Pin | BCM GPIO / Function | Notes |
| --- | --- | --- | --- | --- |
| **0.91" OLED** | `VCC` | **Pin 1** | `3.3V` Power | Top-left pin |
| **0.91" OLED** | `SDA` | **Pin 3** | `GPIO 2` (I2C1 SDA) | |
| **0.91" OLED** | `SCL` | **Pin 5** | `GPIO 3` (I2C1 SCL) | |
| **0.91" OLED** | `GND` | **Pin 9** | `GND` | Inline on left column |
| **Power LED** | Anode (`+`) | **Pin 36** | `GPIO 16` | **330Ω resistor** in series |
| **Activity LED** | Anode (`+`) | **Pin 38** | `GPIO 20` | **330Ω resistor** in series *(optional on Pi 4/5)* |
| **Both LEDs** | Cathodes (`-`) | **Pin 34** | `GND` | Shared LED ground |
| **Button** | Lead 1 | **Pin 40** | `GPIO 21` | Internal pull-up, 50ms debounce |
| **Button** | Lead 2 | **Pin 39** | `GND` | Dedicated button ground |

### Top-Down Header Map

```text
             [ SD Card End ]
  (OLED VCC) ──►  3.3V   [ 1] [ 2]   5V
  (OLED SDA) ──► GPIO 2  [ 3] [ 4]   5V
  (OLED SCL) ──► GPIO 3  [ 5] [ 6]   GND
                 GPIO 4  [ 7] [ 8]   GPIO 14
  (OLED GND) ──►    GND  [ 9] [10]   GPIO 15
                    ...    ...  ...
                GPIO 13  [33] [34]   GND      ◄── Shared LED GND (Power - & Activity -)
                GPIO 19  [35] [36]   GPIO 16  ◄── Power LED + (via 330Ω)
                GPIO 26  [37] [38]   GPIO 20  ◄── Activity LED + (via 330Ω)
(Button GND) ──►    GND  [39] [40]   GPIO 21  ◄── Button Signal (Dedicated)
             [ USB / Ethernet End ]
```

---

## Controls & Behavior

- **Menu Pages (Short Press):**
  1. `[1/5] HOSTNAME` — System hostname
  2. `[2/5] IP (<iface>)` — Active primary IPv4 address & interface
  3. `[3/5] MAC (<iface>)` — Uppercase MAC address
  4. `[4/5] REBOOT` — `Hold 2s to confirm`
  5. `[5/5] SHUTDOWN` — `Hold 2s to confirm`
- **Short Press (on release):** Wakes the display if asleep; otherwise advances to the next page and briefly flashes the Activity LED.
- **2-Second Hold (`HOLD_TIME = 2.0`):** When on `REBOOT` or `SHUTDOWN`, blinks the Power LED rapidly (`0.15s`), displays a confirmation message, blanks the screen, turns off both LEDs, and runs `sudo reboot` or `sudo shutdown -h now`.
- **Burn-In Protection:** Blanks the OLED after 60 seconds of inactivity (`IDLE_TIMEOUT = 60.0`) and refreshes `HOST` / `IP` / `MAC` every 5 seconds while awake.
- **Power LED (`GPIO 16`):** Solid ON while `oled-menu.service` is running; blinks during reboot/shutdown; OFF on exit.
- **Activity LED (`GPIO 20`):** Background thread polls `/sys/block/{mmcblk0,nvme0n1,sda}/stat` and pulses (`40ms`) on storage I/O.

---

## Service Management & Notes

- **Check service status / logs:**
  ```bash
  systemctl status oled-menu.service --no-pager
  journalctl -u oled-menu.service -n 30 --no-pager
  ```
- **Verify I2C display:**
  ```bash
  sudo i2cdetect -y 1
  ```
  Expect `3c` in the grid.
- **Passwordless `sudo` for Reboot/Shutdown:** `oled_menu.py` runs `sudo reboot` and `sudo shutdown -h now` non-interactively. Ensure the service user has `NOPASSWD` sudo privileges (default on Raspberry Pi OS, or configured via `/etc/sudoers.d/`).
