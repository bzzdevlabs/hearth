#!/usr/bin/env python3
"""Sample system memory while a local model works. Standard library only.

    python3 scripts/memwatch.py out.csv [interval_seconds]

Columns: t (s), probe_ms (time for a fresh process to allocate and touch 256 MB: how quickly another
app gets memory), pressure (1 normal / 2 warning / 4 critical), free_pct, swap_used_mb,
compressed_mb, swapouts (cumulative pages), ollama_rss_mb (memory held by the model server: Ollama or oMLX processes), hearth_rss_mb, loaded (Ollama models).
Stops when the file <out.csv>.stop exists.
"""
import json, os, re, subprocess, sys, time, urllib.request

def sh(*a):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=10).stdout
    except Exception: return ""

def footprint_mb(pid):
    """Physical footprint of a process as `top` reports it (MEM column)."""
    for line in reversed(sh("top", "-l", "1", "-pid", str(pid), "-stats", "pid,mem").splitlines()):
        m = re.match(r"\s*%s\s+([\d.]+)([KMG])" % pid, line)
        if m: return float(m.group(1)) * {"K": 1 / 1024, "M": 1, "G": 1024}[m.group(2)]
    return 0.0

def sample():
    vm = sh("vm_stat")
    page = int(re.search(r"page size of (\d+)", vm).group(1))
    def pages(label):
        m = re.search(label + r":\s+(\d+)", vm)
        return int(m.group(1)) if m else 0
    total = int(sh("sysctl", "-n", "hw.memsize") or 1)
    free = (pages("Pages free") + pages("Pages inactive") + pages("Pages speculative") + pages("Pages purgeable")) * page
    swap = re.search(r"used = ([\d.,]+)M", sh("sysctl", "-n", "vm.swapusage"))
    pressure = (sh("sysctl", "-n", "kern.memorystatus_vm_pressure_level") or "0").strip()
    oll = hearth = 0.0
    for line in sh("ps", "-axo", "pid=,rss=,command=").splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3: continue
        cmd = parts[2].lower()
        exe = cmd.split()[0] if cmd.split() else ""
        if "memwatch" in cmd or "bench.py" in cmd: continue
        if "ollama" in exe or "llama-server" in exe or "omlx" in cmd.split(" --")[0]:
            rss = int(parts[1]) / 1024
            # Model runners: GPU buffers (MLX) only show in the footprint, mapped weight files only in RSS.
            oll += max(rss, footprint_mb(parts[0])) if rss > 300 else rss
        elif exe.endswith("/hearth"): hearth += int(parts[1]) / 1024
    loaded = ""
    try:
        with urllib.request.urlopen("http://127.0.0.1:11434/api/ps", timeout=3) as r:
            loaded = "+".join(m["name"] for m in json.load(r).get("models", []))
    except Exception: pass
    t = time.perf_counter()
    subprocess.run([sys.executable, "-c", "b=bytearray(268435456)\nfor i in range(0,len(b),16384): b[i]=1"], timeout=120)
    probe = round((time.perf_counter() - t) * 1000)
    return [probe, pressure, round(100 * free / total), swap.group(1).replace(",", ".") if swap else "", round(pages("Pages occupied by compressor") * page / 1048576),
            pages("Swapouts"), round(oll), round(hearth), loaded]

def main():
    out = sys.argv[1]
    every = float(sys.argv[2]) if len(sys.argv) > 2 else 5
    stop = out + ".stop"
    if os.path.exists(stop): os.remove(stop)
    t0 = time.time()
    with open(out, "w") as f:
        f.write("t,probe_ms,pressure,free_pct,swap_used_mb,compressed_mb,swapouts,ollama_rss_mb,hearth_rss_mb,loaded\n")
        while not os.path.exists(stop):
            f.write(",".join(str(x) for x in [round(time.time() - t0)] + sample()) + "\n"); f.flush()
            time.sleep(every)
    os.remove(stop)

if __name__ == "__main__":
    main()
