#!/usr/bin/env python3
"""Side-by-side idle + 10 s UI resize stress benchmark for whatsapp-fast vs WhatsApp."""
import argparse, json, os, re, statistics, subprocess, tempfile, threading, time
from pathlib import Path

AX_SWIFT = r"""
import ApplicationServices
import CoreGraphics
import Foundation
guard CommandLine.arguments.count >= 4, let pid = Int32(CommandLine.arguments[1]),
      let steps = Int(CommandLine.arguments[2]), let dur = Double(CommandLine.arguments[3]) else { exit(2) }
let app = AXUIElementCreateApplication(pid)
func getSize(_ el: AXUIElement) -> CGSize? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success,
          let av = v, CFGetTypeID(av) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero; return AXValueGetValue(av as! AXValue, .cgSize, &s) ? s : nil
}
func setSize(_ el: AXUIElement, _ size: CGSize) -> AXError {
    var s = size; guard let av = AXValueCreate(.cgSize, &s) else { return .failure }
    return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, av)
}
func findWindow() -> AXUIElement? {
    var v: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &v) == .success, let w = v {
        let el = w as! AXUIElement; if let s = getSize(el), s.width >= 200 && s.height >= 150 { return el }
    }
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
       let arr = v as? [AXUIElement] {
        return arr.first { (getSize($0)?.width ?? 0) >= 200 } ?? arr.first
    }
    return nil
}
guard let win = findWindow(), let orig = getSize(win) else { fputs("No resizable window\n", stderr); exit(3) }
let interval = dur / Double(max(steps, 1))
var ms: [Double] = []; let tStart = ProcessInfo.processInfo.systemUptime
for i in 0..<steps {
    let p = Double(i) / Double(max(steps - 1, 1)) * 2.0 * .pi * 3.0
    let t0 = ProcessInfo.processInfo.systemUptime
    if setSize(win, CGSize(width: round(1080 + 180 * sin(p)), height: round(740 + 100 * cos(p)))) == .success {
        ms.append((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
    }
    let rem = tStart + Double(i + 1) * interval - ProcessInfo.processInfo.systemUptime
    if rem > 0 { Thread.sleep(forTimeInterval: rem) }
}
_ = setSize(win, orig); ms.sort()
let med = ms.isEmpty ? 0.0 : ms[ms.count / 2]
let p95 = ms.isEmpty ? 0.0 : ms[min(ms.count - 1, Int(Double(ms.count) * 0.95))]
print(String(format: "{\"ok_steps\":%d,\"median_ms\":%.2f,\"p95_ms\":%.2f}", ms.count, med, p95))
"""

def pids_for(app: Path) -> list[int]:
    prefix = str(app.resolve()) + "/Contents/"
    out = subprocess.check_output(["ps", "-axo", "pid=,command="], text=True)
    return sorted({int(l.split(None, 1)[0]) for l in out.splitlines()
                   if l.strip() and ".appex/" not in l and prefix in l})

def main_pid(app: Path) -> int | None:
    prefix = str(app.resolve()) + "/Contents/MacOS/"
    out = subprocess.check_output(["ps", "-axo", "pid=,command="], text=True)
    for l in out.splitlines():
        if prefix in l and not any(k in l for k in (".appex/", "Helper", "wa-bridge", "mikro-driver")):
            return int(l.split(None, 1)[0])
    ps = pids_for(app)
    return ps[0] if ps else None

def footprint_mib(pids: list[int]) -> float:
    kb = 0.0
    scale = {"B": 1 / 1024.0, "KB": 1.0, "MB": 1024.0, "GB": 1024.0 * 1024.0}
    for pid in pids:
        out = subprocess.run(["footprint", "-p", str(pid)], capture_output=True, text=True).stdout
        m = re.search(r"phys_footprint:\s+([0-9.]+)\s*(B|KB|MB|GB)", out)
        if m:
            kb += float(m.group(1)) * scale[m.group(2)]
    return round(kb / 1024.0, 1)

def gpu_ns(pids: set[int]) -> int:
    out = subprocess.check_output(["ioreg", "-c", "AGXDeviceUserClient", "-r", "-w0"], text=True)
    total, cur = 0, None
    for line in out.splitlines():
        m = re.search(r'"IOUserClientCreator"\s*=\s*"pid\s+(\d+),', line)
        if m:
            cur = int(m.group(1))
        elif cur in pids and '"AppUsage"' in line:
            total += sum(int(x) for x in re.findall(r'"accumulatedGPUTime"\s*=\s*(\d+)', line))
    return total

def bench(ax_bin: Path, name: str, app: Path, steps: int, duration: float, keep: bool) -> dict:
    was_running = bool(pids_for(app))
    subprocess.run(["open", "-g", "-a", str(app)], check=True)
    for _ in range(75):
        mp = main_pid(app)
        if mp and subprocess.run([str(ax_bin), str(mp), "1", "0.05"], capture_output=True).returncode == 0:
            break
        time.sleep(0.2)
    time.sleep(2.0 if was_running else 4.0)
    mp = main_pid(app)
    p0 = set(pids_for(app))
    g0 = gpu_ns(p0)
    cpu, mem, stop = [], [], threading.Event()
    def sample():
        i = 0
        while not stop.is_set():
            ps = pids_for(app)
            if ps:
                out = subprocess.run(["ps", "-o", "pcpu=", "-p", ",".join(map(str, ps))], capture_output=True, text=True).stdout
                cpu.append(sum(float(x) for x in out.split() if x.replace(".", "", 1).isdigit()))
                if i % 8 == 0:
                    mem.append(footprint_mib(ps))
            i += 1
            time.sleep(0.5)
    th = threading.Thread(target=sample, daemon=True)
    th.start()
    ax = subprocess.run([str(ax_bin), str(mp), str(steps), str(duration)], capture_output=True, text=True)
    stop.set(); th.join(timeout=3)
    p1 = set(pids_for(app))
    mem.append(footprint_mib(sorted(p1)))
    info = json.loads(ax.stdout) if ax.returncode == 0 and ax.stdout.strip() else {}
    if not keep and not was_running:
        subprocess.run(["osascript", "-e", f'tell application "{app}" to quit'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return {
        "name": name, "processes": len(p1),
        "stress_peak_mem_mib": round(max(mem), 1) if mem else None,
        "stress_mean_cpu_pct": round(statistics.mean(cpu), 1) if cpu else None,
        "stress_peak_cpu_pct": round(max(cpu), 1) if cpu else None,
        "stress_gpu_ms": round(max(0, gpu_ns(p0 | p1) - g0) / 1e6, 1),
        "resize_median_ms": info.get("median_ms"), "resize_p95_ms": info.get("p95_ms"),
    }

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fast", default=os.path.expanduser("~/Applications/whatsapp-fast.app"))
    ap.add_argument("--official", default="/Applications/WhatsApp.app")
    ap.add_argument("--steps", type=int, default=120)
    ap.add_argument("--duration", type=float, default=10.0)
    args = ap.parse_args()
    with tempfile.TemporaryDirectory() as td:
        src, binp = Path(td) / "ax.swift", Path(td) / "ax"
        src.write_text(AX_SWIFT)
        subprocess.run(["swiftc", "-O", str(src), "-o", str(binp)], check=True)
        rows = [bench(binp, "whatsapp-fast", Path(args.fast), args.steps, args.duration, keep=True)]
        if args.official and Path(args.official).exists():
            rows.append(bench(binp, "WhatsApp", Path(args.official), args.steps, args.duration, keep=False))
        print(json.dumps(rows, indent=2))

if __name__ == "__main__":
    main()
