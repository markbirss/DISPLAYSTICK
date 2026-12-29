# DISPLAYSTICK — Linux Virtual Framebuffer (`/dev/fb1`) & Console Guide

Combines a CH347T Board and SPI2HDMI Module to provide a framwbuffer console over USB

<img width="1344" height="756" alt="image" src="https://github.com/user-attachments/assets/5fe43eaf-ede3-445a-83bd-30da1c966a70" />

<img width="1600" height="1311" alt="image" src="https://github.com/user-attachments/assets/eb199783-334d-4a30-9d1f-c1ea5a4e981a" />

<img width="840" height="917" alt="image" src="https://github.com/user-attachments/assets/2cde6955-bbbe-4f37-a6e2-781265ad52c4" />

<img width="1200" height="998" alt="image" src="https://github.com/user-attachments/assets/b23c66b1-fd68-42a5-bcef-5f18258ce90a" />

<img width="1080" height="500" alt="image" src="https://github.com/user-attachments/assets/99c4f546-541c-4ee3-a3fd-821cedfa2f8f" />

Complete setup guide for **DISPLAYSTICK** — creating a `640x480` 16-bit RGB565 Linux framebuffer (`/dev/fb1`) and streaming it over a **WCH CH347T** in Mode1 USB-to-SPI/GPIO adapter to an **SPI2HDMI** display on Ubuntu (`7.0.0-1022-oem` and other modern kernels where `vfb.ko` is disabled).

---

## Table of Contents
- [Hardware & Pinout](#hardware--pinout)
- [Features](#features)
- [1. Install Required Packages](#1-install-required-packages)
- [2. Build, Sign & Load `vfb_simple.ko`](#2-build-sign--load-vfb_simpleko)
- [3. Compile the `spi2hdmi_fb1` Userspace Bridge](#3-compile-the-spi2hdmi_fb1-userspace-bridge)
- [4. Start the Bridge & Bind `tty8` Console (`80x60`)](#4-start-the-bridge--bind-tty8-console-80x60)
- [5. Usage Examples (`tmux`, `ffmpeg`, SDL2)](#5-usage-examples-tmux-ffmpeg-sdl2)
- [6. Auto-Start at Boot (`systemd`)](#6-auto-start-at-boot-systemd)
- [Troubleshooting](#troubleshooting)

---

## Hardware & Pinout

| Signal | CH347T Pin | Linux Device / Offset | Notes |
| :--- | :--- | :--- | :--- |
| **MOSI / SCK / CS0** | SPI Bus | `/dev/spidev2.0` | `SPI_MODE_0`, `30 MHz` |
| **D/C (Data/Command)** | `GP1` (UART1 CTS) | `/dev/gpiochip2` offset `1` | Controlled via `libgpiod` v2 |
| **RST (Reset)** | *Not connected* | `-1` (disabled) | Software reset (`0x01`) used |
| **VCC / GND** | `3.3V` / `GND` | — | Power supply |

---

## Features
- **Out-of-Tree Virtual Framebuffer (`vfb_simple.ko`)**: Provides a native `640x480` 16-bit `RGB565` `/dev/fb1` device without requiring `CONFIG_FB_VIRTUAL` or `CONFIG_FB_SYS_FOPS`.
- **Dirty-Rectangle Delta Sync (`spi2hdmi_fb1`)**: Memory-maps `/dev/fb1` and compares each frame against a shadow buffer at `30 FPS`, transmitting only the modified bounding box via `0x2A`/`0x2B`/`0x2C`.
- **Compact `80x60` Linux Console (`tty8`)**: Uses `Lat15-VGA8.psf.gz` (`8x8` bitmap font) on `/dev/tty8` for full terminal readability on `640x480`.

---

## 1. Install Required Packages

Install the compiler, kernel headers, `libgpiod` v2 headers, console fonts, and framebuffer tools:

```bash
sudo apt update
sudo apt install -y build-essential linux-headers-$(uname -r) libgpiod-dev gpiod fbset console-setup-linux
```

---

## 2. Build, Sign & Load `vfb_simple.ko`

Create the out-of-tree kernel module directory and source files:

```bash
mkdir -p ~/DISPLAYSTICK/vfb_mod && cd ~/DISPLAYSTICK/vfb_mod

cat << 'EOF' > Makefile
obj-m += vfb_simple.o

all:
	make -C /lib/modules/$(shell uname -r)/build M=$(PWD) modules

clean:
	make -C /lib/modules/$(shell uname -r)/build M=$(PWD) clean
EOF

cat << 'EOF' > vfb_simple.c
#include <linux/module.h>
#include <linux/fb.h>
#include <linux/vmalloc.h>
#include <linux/mm.h>

#define VFB_WIDTH  640
#define VFB_HEIGHT 480
#define VFB_BPP    16
#define VFB_SIZE   PAGE_ALIGN(VFB_WIDTH * VFB_HEIGHT * (VFB_BPP / 8))

static struct fb_info *info;
static void *vmem;
static u32 pseudo_palette[16];

static struct fb_var_screeninfo vfb_var = {
    .xres = VFB_WIDTH,
    .yres = VFB_HEIGHT,
    .xres_virtual = VFB_WIDTH,
    .yres_virtual = VFB_HEIGHT,
    .bits_per_pixel = VFB_BPP,
    .red   = { .offset = 11, .length = 5 },
    .green = { .offset = 5,  .length = 6 },
    .blue  = { .offset = 0,  .length = 5 },
    .activate = FB_ACTIVATE_NOW,
};

static struct fb_fix_screeninfo vfb_fix = {
    .id = "displaystick_fb",
    .type = FB_TYPE_PACKED_PIXELS,
    .visual = FB_VISUAL_TRUECOLOR,
    .line_length = VFB_WIDTH * (VFB_BPP / 8),
    .smem_len = VFB_SIZE,
    .accel = FB_ACCEL_NONE,
};

static int vfb_setcolreg(unsigned regno, unsigned red, unsigned green,
                         unsigned blue, unsigned transp, struct fb_info *fb) {
    if (regno >= 16)
        return -EINVAL;
    ((u32 *)fb->pseudo_palette)[regno] =
        ((red >> 11) << 11) | ((green >> 10) << 5) | (blue >> 11);
    return 0;
}

static int vfb_mmap(struct fb_info *fb, struct vm_area_struct *vma) {
    return remap_vmalloc_range(vma, (void *)fb->screen_base, vma->vm_pgoff);
}

static const struct fb_ops vfb_ops = {
    .owner        = THIS_MODULE,
    .fb_read      = fb_io_read,
    .fb_write     = fb_io_write,
    .fb_setcolreg = vfb_setcolreg,
    .fb_fillrect  = cfb_fillrect,
    .fb_copyarea  = cfb_copyarea,
    .fb_imageblit = cfb_imageblit,
    .fb_mmap      = vfb_mmap,
};

static int __init vfb_init(void) {
    vmem = vmalloc_user(VFB_SIZE);
    if (!vmem)
        return -ENOMEM;

    info = framebuffer_alloc(0, NULL);
    if (!info) {
        vfree(vmem);
        return -ENOMEM;
    }

    info->screen_base = (char __iomem *)vmem;
    info->screen_size = VFB_SIZE;
    info->fbops = &vfb_ops;
    info->var = vfb_var;
    info->fix = vfb_fix;
    info->pseudo_palette = pseudo_palette;

    if (register_framebuffer(info) < 0) {
        framebuffer_release(info);
        vfree(vmem);
        return -EINVAL;
    }

    pr_info("DISPLAYSTICK: registered /dev/fb%d (%dx%d RGB565)\n",
            info->node, VFB_WIDTH, VFB_HEIGHT);
    return 0;
}

static void __exit vfb_exit(void) {
    unregister_framebuffer(info);
    framebuffer_release(info);
    vfree(vmem);
}

module_init(vfb_init);
module_exit(vfb_exit);
MODULE_LICENSE("GPL");
EOF
```

Compile, sign with your MOK key (required when Secure Boot is enabled), and insert the module:

```bash
make

sudo /usr/src/linux-headers-$(uname -r)/scripts/sign-file sha256     /var/lib/shim-signed/mok/MOK.priv     /var/lib/shim-signed/mok/MOK.der     vfb_simple.ko

sudo insmod vfb_simple.ko
cat /proc/fb
```

Expected output:
```text
0 xedrmfb
1 displaystick_fb
```

---

## 3. Compile the `spi2hdmi_fb1` Userspace Bridge

Create `spi2hdmi_fb1.c` and build it against `libgpiod`:

```bash
mkdir -p ~/DISPLAYSTICK/fb && cd ~/DISPLAYSTICK/fb

cat << 'EOF' > spi2hdmi_fb1.c
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <gpiod.h>
#include <linux/fb.h>
#include <linux/spi/spidev.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

/* Hardware Configuration — CH347T defaults */
#define SPI_DEV         "/dev/spidev2.0"
#define SPI_SPEED_HZ    30000000U
#define SPI_CHUNK_SIZE  4096U

#define GPIO_CHIP       "/dev/gpiochip2"
#define DC_OFFSET       1   /* GP1 = UART1 CTS */
#define RST_OFFSET      -1  /* No RST pin connected */

#define WIDTH           640
#define HEIGHT          480
#define TARGET_FPS      30

static volatile sig_atomic_t running = 1;

static void handle_sig(int sig) {
    (void)sig;
    running = 0;
}

static void msleep(unsigned int ms) {
    struct timespec ts = {
        .tv_sec = ms / 1000,
        .tv_nsec = (ms % 1000) * 1000000L
    };
    nanosleep(&ts, NULL);
}

static int gpio_set(struct gpiod_line_request *req, unsigned int offset, int val) {
    return gpiod_line_request_set_value(
        req, offset, val ? GPIOD_LINE_VALUE_ACTIVE : GPIOD_LINE_VALUE_INACTIVE);
}

static int spi_write_bytes(int spi_fd, const uint8_t *buf, size_t len) {
    size_t offset = 0;
    while (offset < len) {
        size_t chunk = len - offset;
        if (chunk > SPI_CHUNK_SIZE) chunk = SPI_CHUNK_SIZE;

        struct spi_ioc_transfer tr = {
            .tx_buf = (uintptr_t)(buf + offset),
            .rx_buf = 0,
            .len = (uint32_t)chunk,
            .speed_hz = SPI_SPEED_HZ,
            .bits_per_word = 8,
        };
        if (ioctl(spi_fd, SPI_IOC_MESSAGE(1), &tr) < 0) {
            perror("SPI_IOC_MESSAGE");
            return -1;
        }
        offset += chunk;
    }
    return 0;
}

static int send_cmd(int spi_fd, struct gpiod_line_request *gpio, uint8_t cmd) {
    gpio_set(gpio, DC_OFFSET, 0);
    return spi_write_bytes(spi_fd, &cmd, 1);
}

static int send_data(int spi_fd, struct gpiod_line_request *gpio, const uint8_t *data, size_t len) {
    gpio_set(gpio, DC_OFFSET, 1);
    return spi_write_bytes(spi_fd, data, len);
}

static int spi2hdmi_init(int spi_fd, struct gpiod_line_request *gpio, bool has_rst) {
    if (has_rst) {
        gpio_set(gpio, RST_OFFSET, 1);
        msleep(20);
        gpio_set(gpio, RST_OFFSET, 0);
        msleep(50);
        gpio_set(gpio, RST_OFFSET, 1);
        msleep(120);
    }

    if (send_cmd(spi_fd, gpio, 0x01) < 0) return -1;
    msleep(120);
    if (send_cmd(spi_fd, gpio, 0x11) < 0) return -1;
    msleep(120);

    uint8_t pixfmt = 0x55;
    if (send_cmd(spi_fd, gpio, 0x3A) < 0) return -1;
    if (send_data(spi_fd, gpio, &pixfmt, 1) < 0) return -1;

    uint8_t madctl = 0x00;
    if (send_cmd(spi_fd, gpio, 0x36) < 0) return -1;
    if (send_data(spi_fd, gpio, &madctl, 1) < 0) return -1;

    if (send_cmd(spi_fd, gpio, 0x29) < 0) return -1;
    msleep(20);

    return 0;
}

static int push_rect_rgb565(int spi_fd, struct gpiod_line_request *gpio,
                            const uint16_t *fb, uint16_t x0, uint16_t y0,
                            uint16_t x1, uint16_t y1, uint8_t *tx_buf) {
    uint8_t caset[4] = {
        (uint8_t)(x0 >> 8), (uint8_t)(x0 & 0xFF),
        (uint8_t)(x1 >> 8), (uint8_t)(x1 & 0xFF)
    };
    uint8_t raset[4] = {
        (uint8_t)(y0 >> 8), (uint8_t)(y0 & 0xFF),
        (uint8_t)(y1 >> 8), (uint8_t)(y1 & 0xFF)
    };

    if (send_cmd(spi_fd, gpio, 0x2A) < 0) return -1;
    if (send_data(spi_fd, gpio, caset, 4) < 0) return -1;

    if (send_cmd(spi_fd, gpio, 0x2B) < 0) return -1;
    if (send_data(spi_fd, gpio, raset, 4) < 0) return -1;

    if (send_cmd(spi_fd, gpio, 0x2C) < 0) return -1;

    size_t idx = 0;
    for (uint16_t y = y0; y <= y1; y++) {
        const uint16_t *row = fb + (size_t)y * WIDTH;
        for (uint16_t x = x0; x <= x1; x++) {
            uint16_t px = row[x];
            tx_buf[idx++] = (uint8_t)(px >> 8);
            tx_buf[idx++] = (uint8_t)(px & 0xFF);
        }
    }

    return send_data(spi_fd, gpio, tx_buf, idx);
}

int main(int argc, char **argv) {
    const char *fb_path = (argc > 1) ? argv[1] : "/dev/fb1";
    const char *spi_path = (argc > 2) ? argv[2] : SPI_DEV;
    const char *chip_path = (argc > 3) ? argv[3] : GPIO_CHIP;

    signal(SIGINT, handle_sig);
    signal(SIGTERM, handle_sig);

    int fb_fd = open(fb_path, O_RDWR);
    if (fb_fd < 0) {
        perror("open framebuffer");
        return 1;
    }

    struct fb_var_screeninfo vinfo;
    struct fb_fix_screeninfo finfo;
    if (ioctl(fb_fd, FBIOGET_VSCREENINFO, &vinfo) < 0 ||
        ioctl(fb_fd, FBIOGET_FSCREENINFO, &finfo) < 0) {
        perror("FBIOGET_*SCREENINFO");
        close(fb_fd);
        return 1;
    }

    if (vinfo.xres != WIDTH || vinfo.yres != HEIGHT || vinfo.bits_per_pixel != 16) {
        fprintf(stderr, "Error: %s is %ux%u %ubpp (expected %dx%d 16bpp)\n",
                fb_path, vinfo.xres, vinfo.yres, vinfo.bits_per_pixel, WIDTH, HEIGHT);
        close(fb_fd);
        return 1;
    }

    size_t fb_bytes = (size_t)WIDTH * HEIGHT * 2;
    uint16_t *fb_mem = mmap(NULL, finfo.smem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fb_fd, 0);
    if (fb_mem == MAP_FAILED) {
        perror("mmap framebuffer");
        close(fb_fd);
        return 1;
    }

    int spi_fd = open(spi_path, O_RDWR);
    if (spi_fd < 0) {
        perror("open spidev");
        munmap(fb_mem, finfo.smem_len);
        close(fb_fd);
        return 1;
    }

    uint8_t mode = SPI_MODE_0;
    uint8_t bits = 8;
    uint32_t speed = SPI_SPEED_HZ;
    ioctl(spi_fd, SPI_IOC_WR_MODE, &mode);
    ioctl(spi_fd, SPI_IOC_WR_BITS_PER_WORD, &bits);
    ioctl(spi_fd, SPI_IOC_WR_MAX_SPEED_HZ, &speed);

    struct gpiod_chip *chip = gpiod_chip_open(chip_path);
    if (!chip) {
        perror("gpiod_chip_open");
        close(spi_fd);
        munmap(fb_mem, finfo.smem_len);
        close(fb_fd);
        return 1;
    }

    struct gpiod_line_settings *settings = gpiod_line_settings_new();
    gpiod_line_settings_set_direction(settings, GPIOD_LINE_DIRECTION_OUTPUT);
    gpiod_line_settings_set_output_value(settings, GPIOD_LINE_VALUE_INACTIVE);

    struct gpiod_line_config *lcfg = gpiod_line_config_new();
    unsigned int offsets[2] = { DC_OFFSET, (unsigned int)RST_OFFSET };
    bool has_rst = (RST_OFFSET >= 0);
    gpiod_line_config_add_line_settings(lcfg, offsets, has_rst ? 2 : 1, settings);

    struct gpiod_request_config *rcfg = gpiod_request_config_new();
    gpiod_request_config_set_consumer(rcfg, "displaystick_fb1");

    struct gpiod_line_request *gpio = gpiod_chip_request_lines(chip, rcfg, lcfg);
    gpiod_request_config_free(rcfg);
    gpiod_line_config_free(lcfg);
    gpiod_line_settings_free(settings);

    if (!gpio) {
        perror("gpiod_chip_request_lines");
        gpiod_chip_close(chip);
        close(spi_fd);
        munmap(fb_mem, finfo.smem_len);
        close(fb_fd);
        return 1;
    }

    if (spi2hdmi_init(spi_fd, gpio, has_rst) < 0) {
        fprintf(stderr, "Failed to initialize DISPLAYSTICK SPI2HDMI display\n");
        goto cleanup;
    }

    uint16_t *shadow = malloc(fb_bytes);
    uint8_t *tx_buf = malloc(fb_bytes);
    if (!shadow || !tx_buf) {
        perror("malloc");
        free(shadow);
        free(tx_buf);
        goto cleanup;
    }

    memcpy(shadow, fb_mem, fb_bytes);
    push_rect_rgb565(spi_fd, gpio, shadow, 0, 0, WIDTH - 1, HEIGHT - 1, tx_buf);
    printf("DISPLAYSTICK: Bridging %s -> %s (GPIO %s, DC=%d, RST=%d) at %d FPS. Ctrl+C to stop.\n",
           fb_path, spi_path, chip_path, DC_OFFSET, RST_OFFSET, TARGET_FPS);

    const unsigned int frame_ms = 1000 / TARGET_FPS;
    while (running) {
        uint16_t min_x = WIDTH, min_y = HEIGHT;
        uint16_t max_x = 0, max_y = 0;
        bool dirty = false;

        for (uint16_t y = 0; y < HEIGHT; y++) {
            const uint16_t *src_row = fb_mem + (size_t)y * WIDTH;
            uint16_t *shd_row = shadow + (size_t)y * WIDTH;

            if (memcmp(src_row, shd_row, WIDTH * 2) != 0) {
                if (!dirty) {
                    min_y = y;
                    dirty = true;
                }
                max_y = y;

                for (uint16_t x = 0; x < WIDTH; x++) {
                    if (src_row[x] != shd_row[x]) {
                        if (x < min_x) min_x = x;
                        if (x > max_x) max_x = x;
                        shd_row[x] = src_row[x];
                    }
                }
            }
        }

        if (dirty) {
            if (push_rect_rgb565(spi_fd, gpio, shadow, min_x, min_y, max_x, max_y, tx_buf) < 0) {
                break;
            }
        }

        msleep(frame_ms);
    }

    free(shadow);
    free(tx_buf);

cleanup:
    gpiod_line_request_release(gpio);
    gpiod_chip_close(chip);
    close(spi_fd);
    munmap(fb_mem, finfo.smem_len);
    close(fb_fd);
    return 0;
}
EOF

gcc -O2 -Wall spi2hdmi_fb1.c -o spi2hdmi_fb1 -lgpiod
```

---

## 4. Start the Bridge & Bind `tty8` Console (`80x60`)

Start `spi2hdmi_fb1` in **Terminal 1**:

```bash
sudo ./spi2hdmi_fb1
```

In **Terminal 2**, clear `/dev/fb1`, map `tty8` to `/dev/fb1`, start the login prompt, and apply the compact `8x8` font:

```bash
sudo dd if=/dev/zero of=/dev/fb1 bs=4096 count=150 2>/dev/null
sudo con2fbmap 8 1
sudo systemctl start getty@tty8.service
sudo setfont -C /dev/tty8 /usr/share/consolefonts/Lat15-VGA8.psf.gz
```

Verify the updated terminal grid size (`60` rows x `80` columns):

```bash
stty -F /dev/tty8 size
```

- **Switch to the DISPLAYSTICK console:** Press `Ctrl + Alt + F8`
- **Switch back to your desktop:** Press `Ctrl + Alt + F2` (or `F1` / `F7`)

---

## 5. Usage Examples (`tmux`, `ffmpeg`, SDL2)

### Mirror a Desktop Terminal onto `/dev/fb1` via `tmux`
1. Switch to `tty8` (`Ctrl + Alt + F8`), log in, and start a shared session:
   ```bash
   tmux -S /tmp/fb1.sock new -s console
   ```
2. Return to your desktop (`Ctrl + Alt + F2`) and attach anytime from your desktop terminal:
   ```bash
   tmux -S /tmp/fb1.sock attach -t console
   ```

### Stream Video or Images via `ffmpeg`
```bash
ffmpeg -re -i input.mp4 -vf scale=640:480 -pix_fmt rgb565le -f fbdev /dev/fb1
```

### Run SDL2 Applications on `/dev/fb1`
```bash
SDL_VIDEODRIVER=fbcon SDL_FBDEV=/dev/fb1 ./your_sdl_app
```

---

## 6. Auto-Start at Boot (`systemd`)

1. **Install `vfb_simple.ko` into your kernel module tree:**
   ```bash
   sudo mkdir -p /lib/modules/$(uname -r)/extra
   sudo cp ~/DISPLAYSTICK/vfb_mod/vfb_simple.ko /lib/modules/$(uname -r)/extra/
   sudo depmod -a
   echo "vfb_simple" | sudo tee /etc/modules-load.d/vfb_simple.conf
   ```

2. **Install the `spi2hdmi_fb1` binary and create the `systemd` unit:**
   ```bash
   sudo cp ~/DISPLAYSTICK/fb/spi2hdmi_fb1 /usr/local/bin/

   sudo tee /etc/systemd/system/displaystick-fb1.service << 'EOF'
   [Unit]
   Description=DISPLAYSTICK SPI2HDMI Userspace Framebuffer Bridge (/dev/fb1)
   After=systemd-modules-load.service dev-spidev2.0.device
   Wants=dev-spidev2.0.device

   [Service]
   Type=simple
   ExecStartPre=/usr/bin/con2fbmap 8 1
   ExecStart=/usr/local/bin/spi2hdmi_fb1 /dev/fb1 /dev/spidev2.0 /dev/gpiochip2
   ExecStartPost=/usr/bin/systemctl start getty@tty8.service
   ExecStartPost=/usr/bin/setfont -C /dev/tty8 /usr/share/consolefonts/Lat15-VGA8.psf.gz
   Restart=on-failure
   RestartSec=2

   [Install]
   WantedBy=multi-user.target
   EOF

   sudo systemctl daemon-reload
   sudo systemctl enable displaystick-fb1.service
   ```

---

## Requires

https://github.com/i-can-penguin/ch34x_mphsi_master_linux/tree/autoprobe

CH347T Board Set to Mode 1

S1 ON (UP)

S2 OFF

https://www.aliexpress.com/item/1005010430090364.html

SPI2HDMI Module

The current batch is sold out. Stock is expected to be restored around January 10 2027.

https://shop.sipeed.com/store/SPI2HDMI

---

## Further Reading

https://wiki.sipeed.com/hardware/en/modules/spi2hdmi/spi2hdmi.html

---

## Troubleshooting

- **`modprobe: Module vfb not found`**: Modern Ubuntu `-oem` kernels disable `CONFIG_FB_VIRTUAL`. Use `vfb_simple.ko` in Step 2 instead.
- **`Key was rejected by service` on `insmod`**: Secure Boot is active; sign `vfb_simple.ko` with `sign-file` using your MOK key in `/var/lib/shim-signed/mok/`.
- **`ioctl VT_WAITACTIVE: Interrupted system call` frozen on screen**: Avoid running `fbi -T 1` from an SSH or desktop session without switching VTs. Clear the buffer with `sudo dd if=/dev/zero of=/dev/fb1 bs=4096 count=150`.
- **Kernel updates**: Whenever Ubuntu installs a new kernel version, rebuild, re-sign, and reinstall `vfb_simple.ko` into `/lib/modules/$(uname -r)/extra/` followed by `sudo depmod -a`.

---

## ⚠️ Disclaimer
> **Warning:** Use of this repository is at your own risk. The project developer accept no liability for hardware damage, malfunctions, or safety hazards resulting from replication.

---

## ☕ Support My Work
If this open hardware project brings utility to you, consider supporting my design pipeline!

[![Buy Me A Coffee](https://img.shields.io/badge/buy_me_a_coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/mark.birss)
