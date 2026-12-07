# Firmware (not included)

Hailo's Hailo-10H firmware is proprietary and is not redistributed here. The add-on
needs one firmware set per Hailo version it can load, matching that driver version
exactly, in this folder as `firmware/<version>/hailo/hailo10h/`:

```
firmware/5.1.1/hailo/hailo10h/{customer_certificate.bin,scu_fw.bin,fitImage,image-fs,u-boot-*.dtb.signed,u-boot-spl.bin}
firmware/5.5.0/hailo/hailo10h/...   (same file names)
```

Where to get them (use them only as Hailo's license permits):

* **5.1.1**: the Raspberry Pi OS package `h10-hailort-pcie-driver` 5.1.1
  (`apt download h10-hailort-pcie-driver=5.1.1` on Raspberry Pi OS Trixie) contains these
  files under `/lib/firmware/hailo/hailo10h/`.
* **5.5.0** and later: Hailo's own download script in
  [hailort-drivers](https://github.com/hailo-ai/hailort-drivers)
  (`download_firmware_hailo10h.sh` at the matching tag) fetches
  `Hailo10H/<version>/FW/hailo10h_fw.tar.gz`; unpack it into
  `firmware/<version>/hailo/hailo10h/`.

The add-on option `hailo_version` picks which set (and which driver module) is loaded.
