#!/bin/bash
set -e

DIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$DIR/src"
mkdir -p "$SRC"

echo "=== [1/4] Installing dependencies & setting udev permissions ==="
sudo dkms remove -m simple-vfb -v 1.0 --all 2>/dev/null || true
sudo modprobe -r ch34x_mphsi_master 2>/dev/null || true

sudo apt update
sudo apt install -y build-essential linux-headers-$(uname -r) libusb-1.0-0-dev libx11-dev xserver-xephyr console-setup fbset

sudo tee /etc/udev/rules.d/99-ch347-libusb.rules > /dev/null << 'UDEV'
SUBSYSTEM=="usb", ATTR{idVendor}=="1a86", ATTR{idProduct}=="55d*", MODE="0666", GROUP="plugdev", TEST=="power/control", ATTR{power/control}="on"
SUBSYSTEM=="graphics", KERNEL=="fb1", MODE="0666", GROUP="video"
UDEV
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=usb --subsystem-match=graphics

echo "=== [2/4] Compiling simple_vfb (/dev/fb1) for kernel $(uname -r) ==="
cat << 'VFBC' > "$SRC/simple_vfb.c"
#include <linux/module.h>
#include <linux/fb.h>
#include <linux/vmalloc.h>

#define VFB_W 640
#define VFB_H 480
#define VFB_SIZE (VFB_W * VFB_H * 2)

static struct fb_info *vfb_info;
static void *vfb_mem;
static u32 pseudo_pal[16];

static int vfb_setcolreg(unsigned regno, unsigned r, unsigned g, unsigned b,
                         unsigned transp, struct fb_info *info)
{
    if (regno >= 16) return 1;
    ((u32 *)info->pseudo_palette)[regno] = ((r >> 11) << 11) | ((g >> 10) << 5) | (b >> 11);
    return 0;
}

static const struct fb_ops vfb_ops = {
    .owner        = THIS_MODULE,
    .fb_read      = fb_sys_read,
    .fb_write     = fb_sys_write,
    .fb_fillrect  = sys_fillrect,
    .fb_copyarea  = sys_copyarea,
    .fb_imageblit = sys_imageblit,
    .fb_setcolreg = vfb_setcolreg,
};

static int __init vfb_init(void)
{
    vfb_mem = vzalloc(VFB_SIZE);
    if (!vfb_mem) return -ENOMEM;
    vfb_info = framebuffer_alloc(0, NULL);
    if (!vfb_info) { vfree(vfb_mem); return -ENOMEM; }

    strscpy(vfb_info->fix.id, "simple_vfb", sizeof(vfb_info->fix.id));
    vfb_info->fix.smem_len    = VFB_SIZE;
    vfb_info->fix.type        = FB_TYPE_PACKED_PIXELS;
    vfb_info->fix.visual      = FB_VISUAL_TRUECOLOR;
    vfb_info->fix.line_length = VFB_W * 2;

    vfb_info->var.xres = vfb_info->var.xres_virtual = VFB_W;
    vfb_info->var.yres = vfb_info->var.yres_virtual = VFB_H;
    vfb_info->var.bits_per_pixel = 16;
    vfb_info->var.red   = (struct fb_bitfield){11, 5, 0};
    vfb_info->var.green = (struct fb_bitfield){5,  6, 0};
    vfb_info->var.blue  = (struct fb_bitfield){0,  5, 0};

    vfb_info->fbops          = &vfb_ops;
    vfb_info->screen_base    = vfb_mem;
    vfb_info->screen_size    = VFB_SIZE;
    vfb_info->pseudo_palette = pseudo_pal;

    if (register_framebuffer(vfb_info) < 0) {
        framebuffer_release(vfb_info);
        vfree(vfb_mem);
        return -EINVAL;
    }
    return 0;
}

static void __exit vfb_exit(void)
{
    unregister_framebuffer(vfb_info);
    framebuffer_release(vfb_info);
    vfree(vfb_mem);
}

module_init(vfb_init);
module_exit(vfb_exit);
MODULE_LICENSE("GPL");
VFBC

cat << 'MK' > "$SRC/Makefile"
obj-m += simple_vfb.o
KDIR ?= /lib/modules/$(shell uname -r)/build
all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules
clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean
MK

cd "$SRC"
make clean >/dev/null
make

KVER=$(uname -r)
if [ -f /mnt/var/lib/shim-signed/mok/MOK.priv ] && [ -f /mnt/var/lib/shim-signed/mok//MOK.der ]; then
    sudo "/usr/src/linux-headers-$KVER/scripts/sign-file" sha256 \
        /mnt/var/lib/shim-signed/mok/MOK.priv /mnt/var/lib/shim-signed/mok//MOK.der simple_vfb.ko
fi

sudo mkdir -p "/lib/modules/$KVER/extra"
sudo cp simple_vfb.ko "/lib/modules/$KVER/extra/"
sudo depmod -a
sudo modprobe fb_sys_fops sysfillrect syscopyarea sysimgblt 2>/dev/null || true
sudo modprobe simple_vfb

echo "=== [3/4] Compiling Pure-Userspace libusb Bridge, Calibration Test & X11 Mirror ==="
cat << 'BRIDGE' > "$SRC/bridge.c"
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <immintrin.h>
#include <sys/ioctl.h>
#include <linux/fb.h>
#include <libusb-1.0/libusb.h>

#define CH347_VID      0x1A86
#define CH347_PID      0x55DB
#define EP_OUT         0x06
#define EP_IN          0x86
#define USB_TIMEOUT_MS 1000
#define MAX_USB_CHUNK  4080

static libusb_device_handle *devh = NULL;

static int bulk_out(const uint8_t *buf, int len) {
    int xfer = 0;
    return libusb_bulk_transfer(devh, EP_OUT, (unsigned char *)buf, len, &xfer, USB_TIMEOUT_MS);
}

static int bulk_in(uint8_t *buf, int max_len) {
    int xfer = 0;
    int r = libusb_bulk_transfer(devh, EP_IN, buf, max_len, &xfer, USB_TIMEOUT_MS);
    return (r == 0) ? xfer : r;
}

static void set_dc(int high) {
    uint8_t pkt[11] = {0xCC, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0};
    pkt[9] = high ? 0xF8 : 0xF0;
    if (bulk_out(pkt, 11) == 0) { uint8_t ack[64]; bulk_in(ack, sizeof(ack)); }
}

static void set_cs(int assert_low) {
    uint8_t pkt[13] = {0xC1, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
    pkt[3] = assert_low ? 0x80 : 0xC0;
    bulk_out(pkt, 13);
}

static int init_60mhz(void) {
    uint8_t get_cfg[4] = {0xCA, 1, 0, 1}, cfg_resp[64] = {0}, init_pkt[29];
    if (bulk_out(get_cfg, 4) < 0 || bulk_in(cfg_resp, sizeof(cfg_resp)) < 29) return -1;
    memcpy(init_pkt, cfg_resp, 29);
    init_pkt[0] = 0xC0; init_pkt[1] = 26; init_pkt[2] = 0;
    init_pkt[9] = init_pkt[10] = init_pkt[11] = init_pkt[12] = 0;
    init_pkt[15] = init_pkt[16] = init_pkt[17] = init_pkt[18] = 0;
    init_pkt[24] &= ~0x80;
    if (bulk_out(init_pkt, 29) < 0) return -1;
    uint8_t ack[64] = {0};
    int n = bulk_in(ack, sizeof(ack));
    return (n >= 4 && ack[0] == 0xC0 && ack[3] == 0) ? 0 : -1;
}

static void spi_write(const uint8_t *data, size_t len) {
    static uint8_t pkt[3 + MAX_USB_CHUNK], rx_pkt[3 + MAX_USB_CHUNK];
    set_cs(1);
    for (size_t off = 0; off < len; off += MAX_USB_CHUNK) {
        size_t sz = (len - off > MAX_USB_CHUNK) ? MAX_USB_CHUNK : (len - off);
        pkt[0] = 0xC2; pkt[1] = sz & 0xFF; pkt[2] = (sz >> 8) & 0xFF;
        memcpy(pkt + 3, data + off, sz);
        if (bulk_out(pkt, 3 + sz) == 0) {
            int got = 0;
            while (got < (int)(3 + sz)) {
                int r = bulk_in(rx_pkt + got, (3 + sz) - got);
                if (r <= 0) break;
                got += r;
            }
        }
    }
    set_cs(0);
}

static void send_cmd(uint8_t cmd, const uint8_t *params, size_t plen) {
    set_dc(0); spi_write(&cmd, 1);
    if (params && plen > 0) { set_dc(1); spi_write(params, plen); }
}

static void bswap16_buf(uint16_t *dst, const uint16_t *src, size_t count) {
    size_t i = 0;
#ifdef __AVX2__
    __m256i mask = _mm256_setr_epi8(1,0,3,2,5,4,7,6,9,8,11,10,13,12,15,14,1,0,3,2,5,4,7,6,9,8,11,10,13,12,15,14);
    for (; i + 16 <= count; i += 16) {
        __m256i v = _mm256_loadu_si256((const __m256i *)(src + i));
        _mm256_storeu_si256((__m256i *)(dst + i), _mm256_shuffle_epi8(v, mask));
    }
#endif
    for (; i < count; i++) dst[i] = __builtin_bswap16(src[i]);
}

int main(void) {
    libusb_init(NULL);
    devh = libusb_open_device_with_vid_pid(NULL, CH347_VID, CH347_PID);
    if (!devh) { fprintf(stderr, "CH347 1a86:55db not found\n"); return 1; }
    libusb_set_auto_detach_kernel_driver(devh, 1);
    if (libusb_claim_interface(devh, 2) < 0 || init_60mhz() < 0) return 1;

    int fb_fd = open("/dev/fb1", O_RDONLY);
    if (fb_fd < 0) { perror("open /dev/fb1"); return 1; }
    struct fb_var_screeninfo vinfo;
    ioctl(fb_fd, FBIOGET_VSCREENINFO, &vinfo);
    int w = vinfo.xres, h = vinfo.yres;
    size_t fb_bytes = w * h * 2;
    uint16_t *fb_map = malloc(fb_bytes), *prev = calloc(w * h, 2), *tx_buf = malloc(fb_bytes);
    if (!fb_map || !prev || !tx_buf) return 1;

    uint8_t colmod = 0x55, madctl = 0x00;
    send_cmd(0x11, NULL, 0); usleep(120000);
    send_cmd(0x3A, &colmod, 1); send_cmd(0x36, &madctl, 1); send_cmd(0x29, NULL, 0);
    memset(prev, 0xFF, fb_bytes);

    while (1) {
        if (pread(fb_fd, fb_map, fb_bytes, 0) != (ssize_t)fb_bytes) { usleep(2000); continue; }
        int y = 0, any_dirty = 0;
        while (y < h) {
            if (memcmp(fb_map + y * w, prev + y * w, w * 2) == 0) { y++; continue; }
            any_dirty = 1;
            int y0 = y, clean_run = 0;
            while (y < h && clean_run < 6) {
                if (memcmp(fb_map + y * w, prev + y * w, w * 2) == 0) clean_run++;
                else clean_run = 0;
                y++;
            }
            int y1 = y - clean_run - 1, x0 = w, x1 = -1;
            for (int r = y0; r <= y1; r++) {
                const uint16_t *cur = fb_map + r * w; uint16_t *prv = prev + r * w;
                for (int x = 0; x < w; x++) if (cur[x] != prv[x]) { if (x < x0) x0 = x; if (x > x1) x1 = x; }
            }
            if (x1 >= x0) {
                int rw = x1 - x0 + 1; size_t out_idx = 0;
                for (int r = y0; r <= y1; r++) {
                    memcpy(prev + r * w + x0, fb_map + r * w + x0, rw * 2);
                    bswap16_buf(tx_buf + out_idx, fb_map + r * w + x0, rw);
                    out_idx += rw;
                }
                uint8_t ca[4] = {x0 >> 8, x0 & 0xFF, x1 >> 8, x1 & 0xFF};
                uint8_t ra[4] = {y0 >> 8, y0 & 0xFF, y1 >> 8, y1 & 0xFF};
                send_cmd(0x2A, ca, 4); send_cmd(0x2B, ra, 4); send_cmd(0x2C, (uint8_t *)tx_buf, out_idx * 2);
            }
        }
        if (!any_dirty) usleep(2000);
    }
    return 0;
}
BRIDGE

cat << 'X11C' > "$SRC/x11_mirror.c"
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>

#define WIDTH 640
#define HEIGHT 480
#define FB_BYTES (WIDTH * HEIGHT * 2)

int main(void) {
    Display *dpy = XOpenDisplay(":99");
    if (!dpy) return 1;
    int ffd = open("/dev/fb1", O_RDWR);
    if (ffd < 0) return 1;
    uint16_t *fb = mmap(NULL, FB_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, ffd, 0);
    Window root = DefaultRootWindow(dpy);
    while (1) {
        XImage *img = XGetImage(dpy, root, 0, 0, WIDTH, HEIGHT, AllPlanes, ZPixmap);
        if (img) {
            if (img->bits_per_pixel == 16) memcpy(fb, img->data, FB_BYTES);
            else {
                for (int y = 0; y < HEIGHT; y++)
                    for (int x = 0; x < WIDTH; x++) {
                        unsigned long px = XGetPixel(img, x, y);
                        fb[y * WIDTH + x] = (((px >> 16) & 0xF8) << 8) | (((px >> 8) & 0xFC) << 3) | ((px & 0xFF) >> 3);
                    }
            }
            XDestroyImage(img);
        }
        usleep(16666);
    }
    return 0;
}
X11C

gcc -O3 -march=native -mtune=native -flto -funroll-loops -fomit-frame-pointer \
    -fno-plt -DNDEBUG "$SRC/bridge.c" -lusb-1.0 -o "$DIR/spi2hdmi_bridge"
gcc -O3 -march=native "$SRC/x11_mirror.c" -lX11 -o "$DIR/x11_mirror"

[ -f "$SRC/calib_test.c" ] && gcc -O3 -march=native "$SRC/calib_test.c" -lm -lusb-1.0 -o "$DIR/calib_test"

echo "=== [4/4] Creating simple menu runner $DIR/run.sh ==="
cat << 'RUNSH' > "$DIR/run.sh"
#!/bin/bash
DIR="$(cd "$(dirname "$0")" && pwd)"

ensure_fb1() {
    if [ ! -c /dev/fb1 ]; then
        echo "Building simple_vfb for kernel $(uname -r)..."
        "$DIR/install2.sh"
    fi
}

stop_all() {
    pkill -f "$DIR/spi2hdmi_bridge" 2>/dev/null || true
    pkill -f "$DIR/x11_mirror" 2>/dev/null || true
    pkill -f "Xephyr :99" 2>/dev/null || true
}

start_bridge() {
    ensure_fb1
    pgrep -f "$DIR/spi2hdmi_bridge" >/dev/null || "$DIR/spi2hdmi_bridge" &
    sleep 0.4
}

echo "=========================================="
echo " DisplayStick (640x480 @ 60MHz Userspace)"
echo " Kernel: $(uname -r)"
echo "=========================================="
echo " 1) Run RGB & Sharpness Calibration Test"
echo " 2) Start HDMI Console (tty3, Terminus16)"
echo " 3) Play Freedoom (640x480)"
echo " 4) Play Luanti / Minetest (640x480)"
echo " 5) Stop Bridge & Game Mirrors"
echo "=========================================="
read -p "Choose [1-5]: " choice

case "$choice" in
    1)
        stop_all
        sleep 0.2
        "$DIR/calib_test"
        ;;
    2)
        start_bridge
        sudo modprobe fbcon 2>/dev/null || true
        sudo con2fbmap 3 1
        sudo systemctl restart getty@tty3.service
        sleep 0.3
        sudo setfont -C /dev/tty3 /usr/share/consolefonts/Lat15-Terminus16.psf.gz 2>/dev/null || true
        echo "Console ready! Press Ctrl+Alt+F3 for HDMI (Ctrl+Alt+F1 or F2 to return)."
        ;;
    3)
        start_bridge
        pkill -f "$DIR/x11_mirror" 2>/dev/null || true
        pkill -f "Xephyr :99" 2>/dev/null || true
        Xephyr :99 -ac -dpi 96 -screen 640x480 -title "DisplayStick - Freedoom" &
        XPID=$!; sleep 0.4
        "$DIR/x11_mirror" &
        MPID=$!
        DISPLAY=:99 SDL_VIDEO_WINDOW_POS="0,0" chocolate-doom \
            -iwad /usr/share/games/doom/freedoom1.wad -window -noborder -geometry 640x480+0+0
        kill $MPID $XPID 2>/dev/null || true
        ;;
    4)
        start_bridge
        pkill -f "$DIR/x11_mirror" 2>/dev/null || true
        pkill -f "Xephyr :99" 2>/dev/null || true
        Xephyr :99 -ac -dpi 96 -screen 640x480 -title "DisplayStick - Luanti" &
        XPID=$!; sleep 0.4
        "$DIR/x11_mirror" &
        MPID=$!
        DISPLAY=:99 /usr/bin/luanti --config ~/.minetest/minetest.conf
        kill $MPID $XPID 2>/dev/null || true
        ;;
    5)
        stop_all
        echo "All DisplayStick processes stopped."
        ;;
    *)
        echo "Invalid option."
        ;;
esac
RUNSH

chmod +x "$DIR/install2.sh" "$DIR/run.sh"
echo "=== Install complete! Run $DIR/run.sh anytime ==="
