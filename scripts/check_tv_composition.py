"""Read QuickScreen hardware composition from a single Android SurfaceFlinger dump.

Run while the desired scene is visible. Exit 0 requires DEVICE composition with
a full UHD buffer, unscaled source crop and full UHD destination. This does not
infer scanout from a display mode, a submitted frame or an unrelated overlay.
"""
import argparse
import re
import subprocess
import sys
from dataclasses import dataclass

UHD = (3840, 2160)
FULL_FRAME = (0, 0, *UHD)


@dataclass(frozen=True)
class Layer:
    number: int
    buffer: tuple
    mode: str
    source: tuple
    destination: tuple


@dataclass
class Result:
    framebuffer: tuple
    layers: list

    @property
    def direct_uhd(self):
        return any(
            layer.mode == "DEVICE" and layer.buffer == UHD
            and layer.source == layer.destination == FULL_FRAME
            for layer in self.layers
        )


def inspect_layers(dump, uid):
    # On Android 14 embedded views can be anonymous (#123). Match the owning
    # UID and numeric layer ID, never an adjacent activity or a shared prefix.
    buffers = {}
    current = None
    framebuffer = ()
    active = False
    previous = ""
    layers = []
    for line in dump.splitlines():
        if line.startswith("+ Layer "):
            match = re.search(r"#(\d+)\) uid=(\d+)\b", line)
            current = int(match[1]) if match and int(match[2]) == uid else None
        elif current is not None and "activeBuffer=" in line:
            match = re.search(r"activeBuffer=\[\s*(\d+)x\s*(\d+):", line)
            if match:
                buffers[current] = tuple(map(int, match.groups()))
            current = None
        if not framebuffer and "framebufferSpace=" in line:
            match = re.search(r"bounds=Rect\(0, 0, (\d+), (\d+)\)", line)
            if match:
                framebuffer = tuple(map(int, match.groups()))
        if "HWC layers:" in line:
            active = "(active)" in line
        elif active and not line.strip():
            active = False
        elif active and line.lstrip().startswith("rel "):
            number = re.search(r"#(\d+)\s*$", previous)
            parts = [field.strip() for field in line.split("|")]
            if number and len(parts) >= 6:
                try:
                    source = tuple(map(float, parts[5].split()))
                    dest = tuple(map(int, parts[4].split()))
                except ValueError:
                    continue
                layers.append((int(number[1]), parts[2], source, dest))
        previous = line
    return Result(framebuffer, [
        Layer(n, buffers[n], mode, src, dest)
        for n, mode, src, dest in layers if n in buffers
    ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    device = parser.add_mutually_exclusive_group(required=True)
    device.add_argument("-t", "--transport-id", type=int)
    device.add_argument("-s", "--serial")
    args = parser.parse_args()
    target = ["-s", args.serial] if args.serial else ["-t", str(args.transport_id)]

    def dumpsys(*args):
        return subprocess.check_output(
            ["adb", *target, "shell", "dumpsys", *args],
            timeout=15, text=True, errors="replace",
        )

    try:
        package = dumpsys("package", "com.quickscreen.tv")
        uid = re.search(r"\b(?:appId|userId)=(\d+)\b", package)
        if not uid:
            parser.error("无法核对 QuickScreen 应用 UID")
        result = inspect_layers(dumpsys("SurfaceFlinger"), int(uid[1]))
    except (OSError, subprocess.SubprocessError) as exc:
        print(exc, file=sys.stderr)
        return 2
    if not result.layers:
        print("未找到可核对的 QuickScreen 图层，请确认应用在前台且系统支持该输出格式。")
        return 2
    print("系统合成缓冲区", result.framebuffer or "未知")
    for layer in result.layers:
        print(f"#{layer.number} {layer.mode} 缓冲区 {layer.buffer} 源区域 {layer.source} 输出区域 {layer.destination}")
    print("检测到硬件直接合成的全屏 4K 图层" if result.direct_uhd else "未验证全屏 4K 硬件直出")
    return 0 if result.direct_uhd else 1


if __name__ == "__main__":
    sys.exit(main())
