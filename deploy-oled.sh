#!/usr/bin/env bash
# Idempotent deployment script for the Raspberry Pi Rack OLED Status & Power Menu.
# Supports Raspberry Pi 3, 4, and 5 on Raspberry Pi OS Bookworm / Trixie (Python 3.11-3.13+).
set -euo pipefail

# --- Target User & Path Resolution ---
TARGET_USER="${SUDO_USER:-$USER}"
if [ "$TARGET_USER" = "root" ]; then
    echo "Error: Please run this script with sudo from a normal user account (e.g. 'curl ... | sudo bash'), not as root directly."
    exit 1
fi
USER_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
APP_DIR="$USER_HOME/oled_menu"

echo "=== Deploying OLED Status Menu for user: $TARGET_USER ($APP_DIR) ==="
PI_MODEL=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo "Unknown Raspberry Pi")
echo "Detected Hardware: $PI_MODEL"

# --- 1. Enable Hardware I2C Interface ---
echo "[1/5] Enabling I2C interface..."
sudo raspi-config nonint do_i2c 0

# --- 2. Install System Dependencies ---
# python3-lgpio provides unified GPIO access across Pi 3 (BCM2837), Pi 4 (BCM2711), and Pi 5 (RP1).
echo "[2/5] Installing APT dependencies..."
sudo apt-get update -qq
sudo apt-get install -y -qq \
  python3-venv \
  python3-dev \
  i2c-tools \
  libjpeg-dev \
  zlib1g-dev \
  libfreetype6-dev \
  python3-lgpio

# Ensure target user has hardware group permissions for I2C and GPIO
sudo usermod -aG i2c,gpio "$TARGET_USER" 2>/dev/null || true

# --- 3. Set Up Python Virtual Environment ---
# Explicitly install Blinka platform dependencies so `import board` never stalls on [Y/n] prompts on Python 3.13+.
echo "[3/5] Setting up Python virtual environment and libraries..."
sudo -u "$TARGET_USER" mkdir -p "$APP_DIR"
if [ ! -d "$APP_DIR/venv" ]; then
    sudo -u "$TARGET_USER" python3 -m venv --system-site-packages "$APP_DIR/venv"
fi
sudo -u "$TARGET_USER" "$APP_DIR/venv/bin/pip" install --quiet --upgrade pip
sudo -u "$TARGET_USER" "$APP_DIR/venv/bin/pip" install --quiet \
  adafruit-circuitpython-ssd1306 \
  pillow \
  gpiozero \
  Adafruit-Blinka-Raspberry-Pi-PWM \
  rpi_ws281x \
  'gpiod>=2.2.2,<3'

# --- 4. Write the Python Control Script ---
echo "[4/5] Writing $APP_DIR/oled_menu.py..."
cat << 'EOF' | sudo -u "$TARGET_USER" tee "$APP_DIR/oled_menu.py" > /dev/null
#!/usr/bin/env python3
"""OLED status menu, Power/Activity LEDs, and momentary button daemon for Raspberry Pi 3/4/5."""

import os
import signal
import socket
import subprocess
import threading
import time

import adafruit_ssd1306
import board
import busio
from gpiozero import Button, LED
from PIL import Image, ImageDraw, ImageFont

# --- GPIO & Hardware Configuration (BCM numbering) ---
# Physical Pin 40 -> GPIO 21 (Momentary button; dedicated GND on Pin 39)
# Physical Pin 36 -> GPIO 16 (Power LED anode via 330 Ohm resistor; shared GND on Pin 34)
# Physical Pin 38 -> GPIO 20 (Activity LED anode via 330 Ohm resistor; shared GND on Pin 34)
BUTTON_PIN = 21
POWER_LED_PIN = 16
ACTIVITY_LED_PIN = 20

OLED_WIDTH = 128
OLED_HEIGHT = 32
OLED_ADDR = 0x3C
HOLD_TIME = 2.0      # Seconds to hold button to confirm Reboot/Shutdown
IDLE_TIMEOUT = 60.0  # Seconds before screen blanks to prevent OLED burn-in

# --- Hardware Initialization ---
i2c = busio.I2C(board.SCL, board.SDA)
oled = adafruit_ssd1306.SSD1306_I2C(OLED_WIDTH, OLED_HEIGHT, i2c, addr=OLED_ADDR)
button = Button(BUTTON_PIN, pull_up=True, bounce_time=0.05)
power_led = LED(POWER_LED_PIN)
activity_led = LED(ACTIVITY_LED_PIN)

# Light the Power LED immediately upon service start
power_led.on()

font = ImageFont.load_default()
oled_lock = threading.Lock()
stop_event = threading.Event()

# --- Menu State ---
pages = ["HOST", "IP", "MAC", "REBOOT", "SHUTDOWN"]
current_page = 0
last_activity = time.monotonic()
screen_asleep = False
hold_fired = False


def get_hostname():
    """Return the system hostname."""
    return socket.gethostname()


def get_primary_interface():
    """Return the active default-route interface name, falling back to eth0/wlan0."""
    try:
        out = subprocess.check_output(
            ["ip", "-o", "-4", "route", "show", "to", "default"],
            text=True,
        ).strip()
        if out:
            return out.split()[4]
    except Exception:
        pass
    for iface in ("eth0", "wlan0"):
        try:
            with open(f"/sys/class/net/{iface}/operstate") as f:
                if f.read().strip() == "up":
                    return iface
        except Exception:
            continue
    return "eth0"


def get_ip(iface):
    """Return the primary IPv4 address for the given network interface."""
    try:
        out = subprocess.check_output(
            ["ip", "-4", "-o", "addr", "show", "dev", iface],
            text=True,
        ).strip()
        for part in out.split():
            if "/" in part and "." in part:
                return part.split("/")[0]
    except Exception:
        pass
    return "No IP"


def get_mac(iface):
    """Return the uppercase MAC address for the given network interface."""
    try:
        with open(f"/sys/class/net/{iface}/address") as f:
            return f.read().strip().upper()
    except Exception:
        return "No MAC"


def draw_lines(line1, line2):
    """Render two lines of text onto the 128x32 OLED safely across threads."""
    image = Image.new("1", (OLED_WIDTH, OLED_HEIGHT))
    draw = ImageDraw.Draw(image)
    draw.text((2, 2), line1, font=font, fill=255)
    draw.text((2, 18), line2, font=font, fill=255)
    with oled_lock:
        oled.image(image)
        oled.show()


def blank_screen():
    """Clear all pixels on the OLED to prevent burn-in."""
    with oled_lock:
        oled.fill(0)
        oled.show()


def render_page():
    """Draw the currently selected menu page."""
    page = pages[current_page]
    iface = get_primary_interface()

    if page == "HOST":
        draw_lines("[1/5] HOSTNAME", get_hostname())
    elif page == "IP":
        draw_lines(f"[2/5] IP ({iface})", get_ip(iface))
    elif page == "MAC":
        draw_lines(f"[3/5] MAC ({iface})", get_mac(iface))
    elif page == "REBOOT":
        draw_lines("[4/5] REBOOT", "Hold 2s to confirm")
    elif page == "SHUTDOWN":
        draw_lines("[5/5] SHUTDOWN", "Hold 2s to confirm")


def flash_activity_led():
    """Pulse the Activity LED briefly for tactile button feedback."""
    activity_led.blink(on_time=0.04, off_time=0.04, n=1, background=True)


def read_block_io_total():
    """Sum completed read/write operations across SD, NVMe, and USB storage."""
    total = 0
    for dev in ("mmcblk0", "nvme0n1", "sda"):
        stat_path = f"/sys/block/{dev}/stat"
        if not os.path.exists(stat_path):
            continue
        try:
            with open(stat_path) as f:
                fields = f.read().split()
                if len(fields) >= 5:
                    # fields[0] = reads completed, fields[4] = writes completed
                    total += int(fields[0]) + int(fields[4])
        except Exception:
            continue
    return total


def activity_monitor():
    """Background thread that pulses the Activity LED when disk I/O increments."""
    prev_total = read_block_io_total()
    while not stop_event.is_set():
        stop_event.wait(0.15)
        if stop_event.is_set():
            break
        curr_total = read_block_io_total()
        if curr_total != prev_total:
            prev_total = curr_total
            activity_led.on()
            time.sleep(0.04)
            activity_led.off()


def handle_press():
    """Reset the hold latch on press-down without advancing the page yet."""
    global last_activity, hold_fired
    last_activity = time.monotonic()
    hold_fired = False


def handle_release():
    """Wake the screen or advance pages on short press; ignore if a hold fired."""
    global current_page, last_activity, screen_asleep, hold_fired
    last_activity = time.monotonic()
    if hold_fired:
        hold_fired = False
        return

    if screen_asleep:
        screen_asleep = False
        render_page()
        return

    flash_activity_led()
    current_page = (current_page + 1) % len(pages)
    render_page()


def _execute_power_action(title, subtitle, cmd):
    """Blink the Power LED, show a confirmation message, clean up, and run cmd."""
    power_led.blink(on_time=0.15, off_time=0.15, background=True)
    draw_lines(title, subtitle)
    time.sleep(1.5)
    blank_screen()
    power_led.off()
    activity_led.off()
    subprocess.run(cmd)


def handle_hold():
    """Execute Reboot or Shutdown when the button is held for HOLD_TIME seconds."""
    global last_activity, hold_fired
    last_activity = time.monotonic()
    if hold_fired:
        return
    hold_fired = True
    page = pages[current_page]

    if page == "REBOOT":
        _execute_power_action("REBOOTING...", "Please wait", ["sudo", "reboot"])
    elif page == "SHUTDOWN":
        _execute_power_action("SHUTTING DOWN...", "Safe to unplug soon", ["sudo", "shutdown", "-h", "now"])


def cleanup_and_exit(*_args):
    """Turn off OLED and LEDs cleanly on service stop or interrupt."""
    stop_event.set()
    blank_screen()
    power_led.off()
    activity_led.off()


signal.signal(signal.SIGTERM, lambda *_: stop_event.set())

# Advance pages on release (not press) so holding for 2s doesn't skip past REBOOT/SHUTDOWN
button.hold_time = HOLD_TIME
button.when_pressed = handle_press
button.when_released = handle_release
button.when_held = handle_hold

io_thread = threading.Thread(target=activity_monitor, daemon=True)
io_thread.start()

try:
    render_page()
    while not stop_event.is_set():
        now = time.monotonic()
        if not screen_asleep and (now - last_activity) > IDLE_TIMEOUT:
            blank_screen()
            screen_asleep = True
        elif not screen_asleep and pages[current_page] in ("HOST", "IP", "MAC"):
            render_page()
        stop_event.wait(5)
except KeyboardInterrupt:
    pass
finally:
    cleanup_and_exit()
EOF

sudo chmod +x "$APP_DIR/oled_menu.py"

# --- 5. Configure and Start Systemd Service ---
echo "[5/5] Configuring systemd service (oled-menu.service)..."
cat << EOF | sudo tee /etc/systemd/system/oled-menu.service > /dev/null
[Unit]
Description=OLED Status and Power Menu
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$TARGET_USER
Group=$TARGET_USER
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/oled_menu.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable oled-menu.service
sudo systemctl restart oled-menu.service

echo ""
echo "=== Deployment Complete ==="
if /usr/sbin/i2cdetect -y 1 | grep -q "3c"; then
    echo "[OK] SSD1306 OLED detected on I2C bus 1 at address 0x3C."
else
    echo "[WARN] OLED not yet seen at 0x3C. Check SDA/SCL wiring (Pins 3 & 5) or reboot once to activate I2C."
fi
echo "Service Status: $(systemctl is-active oled-menu.service)"
