"""Run in a disposable directory, no upstream, no live collection."""
import argparse
import json
import platform
import threading
import time
from pathlib import Path
from tempfile import TemporaryDirectory
import psutil
from app.auth import password_hash
from app.synthetic import seed
from app.service import Settings, Service

def measure(count):
    proc = psutil.Process()
    peak = [0]
    done = threading.Event()
    def sample():
        while not done.wait(.02):
            peak[0] = max(peak[0], proc.memory_info().rss)
    watcher = threading.Thread(target=sample, daemon=True)
    watcher.start()
    with TemporaryDirectory() as temp:
        root = Path(temp) / "replica-fixture"
        settings = Settings(root, password_hash("only-for-benchmark"))
        cpu = time.process_time()
        start = time.perf_counter()
        seed(root, count)
        seeded = time.perf_counter()
        service = Service(settings)
        opened = time.perf_counter()
        cursor, until, cards, pages = 0, None, 0, 0
        while True:
            page = service.ledger.page(after=cursor, until=until, limit=80, bootstrap=True)
            cards += sum(item["kind"] == "card" for item in page["items"])
            cursor, until = page["cursor"], page["until"]
            pages += 1
            if not page["more"]:
                break
        paged = time.perf_counter()
        assert cards == count
        service.sync()
        assert service.ledger.page(after=cursor)["items"] == []
        rescanned = time.perf_counter()
        service.close()
        done.set()
        watcher.join()
        return dict(system=platform.system(), architecture=platform.machine(),
                    python=platform.python_version(), cards=cards, pages=pages,
                    seed_s=round(seeded-start,3), startup_index_s=round(opened-seeded,3),
                    bootstrap_read_s=round(paged-opened,3), no_change_scan_s=round(rescanned-paged,3),
                    process_cpu_s=round(time.process_time()-cpu,3),
                    peak_sampled_rss_bytes=peak[0],
                    files_bytes=sum(p.stat().st_size for p in root.rglob("*") if p.is_file()))

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--count",type=int,default=10000)
    print(json.dumps(measure(parser.parse_args().count)))
