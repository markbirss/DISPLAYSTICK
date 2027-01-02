<img width="1344" height="756" alt="image" src="https://github.com/user-attachments/assets/5fe43eaf-ede3-445a-83bd-30da1c966a70" />

# User space driver version of DISPLAYSTICK — Linux Virtual Framebuffer (`/dev/fb1`) & Console Guide

Combines a CH347T Board and SPI2HDMI Module to provide a framwbuffer console over USB

<img width="1600" height="1311" alt="image" src="https://github.com/user-attachments/assets/eb199783-334d-4a30-9d1f-c1ea5a4e981a" />

<img width="840" height="917" alt="image" src="https://github.com/user-attachments/assets/2cde6955-bbbe-4f37-a6e2-781265ad52c4" />

<img width="1200" height="998" alt="image" src="https://github.com/user-attachments/assets/b23c66b1-fd68-42a5-bcef-5f18258ce90a" />

<img width="1080" height="500" alt="image" src="https://github.com/user-attachments/assets/99c4f546-541c-4ee3-a3fd-821cedfa2f8f" />

Complete setup guide for **DISPLAYSTICK** — creating a `640x480` 16-bit RGB565 Linux framebuffer (`/dev/fb1`) and streaming it over a **WCH CH347T** in Mode1 USB-to-SPI/GPIO adapter to an **SPI2HDMI** display on Ubuntu (`7.0.0-1022-oem` and other modern kernels where `vfb.ko` is disabled).

---

```
#sudo mount /dev/nvme1n1p2 /mnt #install-live.sh to use my own OS MOK key
sudo apt update && sudo apt install -y fbset

tar -xzf displaystick-v1.0.0.tar.gz -C ~
cd ~/displaystick
./install.sh
./run.sh
```

---

## ⚠️ Disclaimer
> **Warning:** Use of this repository is at your own risk. The project developer accept no liability for hardware damage, malfunctions, or safety hazards resulting from replication.

---

## ☕ Support My Work
If this open hardware project brings utility to you, consider supporting my design pipeline!

[![Buy Me A Coffee](https://img.shields.io/badge/buy_me_a_coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/mark.birss)
