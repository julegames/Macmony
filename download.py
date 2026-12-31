"""Resumable, bounded Huawei CDN transfer. Only complete ranges are committed."""
import concurrent.futures
import fcntl
from collections import deque
import threading
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import zipfile
from firmware import Remote

# Small ranges spend most of their time on new connections.
CHUNK = 16 << 20
CONNECTIONS = 12


def ordered_ranges(read, starts, connections=CONNECTIONS):
    """Keep a bounded set of ranges in flight, always commit in byte order."""
    starts = iter(starts)
    with concurrent.futures.ThreadPoolExecutor(connections) as pool:
        pending = deque()
        def submit():
            offset = next(starts, None)
            if offset is not None:
                pending.append(pool.submit(read, offset))
        for _ in range(connections):
            submit()
        try:
            while pending:
                data = pending.popleft().result()
                submit()
                yield data
        finally:
            for job in pending:
                job.cancel()


class TransferMeter:
    """Include in-flight curl writes, counting each range exactly once."""
    def __init__(self, initial, total):
        self.initial, self.total = initial,total
        self.active = {}
        self.done = initial
        self.history = deque([(time.monotonic(), initial)])
        self.lock = threading.Lock()
        self.stop = threading.Event()

    def sample(self, now):
        with self.lock:
            n = self.done
            for path in self.active.values():
                try:
                    n += path.stat().st_size
                except FileNotFoundError:
                    pass
        while len(self.history)>1 and now-self.history[1][0]>=12:
            self.history.popleft()
        t,previous = self.history[0]
        self.history.append((now,n))
        rate = max(0,int((n-previous)/(now-t))) if now-t>=1 else -1
        return min(n,self.total),rate

    def report(self):
        while not self.stop.wait(1):
            n,rate=self.sample(time.monotonic())
            print(f'@download {n} {self.total} {rate}', flush=True)


def download(device, limit=None):
    remote = Remote(device)
    folder = Path('devices') / device / 'downloads'
    folder.mkdir(parents=True, exist_ok=True)
    with (folder/'.lock').open('a+b') as lock:
        try:
            fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError('这台设备的固件正在下载，请勿重复启动') from error
        return transfer(folder,remote,limit)


def transfer(folder, remote, limit):
    dest = folder / f'{remote.size}.zip'
    if dest.exists() and dest.stat().st_size == remote.size and zipfile.is_zipfile(dest):
        return dest
    partial = folder / (str(remote.size)+'.partial')
    if partial.exists() and partial.stat().st_size > remote.size:
        raise ValueError('下载缓存与版本不符')
    def read(start):
        for attempt in range(6):
            try:
                return fetch(start)
            except (OSError,subprocess.CalledProcessError):
                if attempt==5:
                    raise
                time.sleep(2**attempt)

    def fetch(start):
        end = min(remote.size, start + CHUNK) - 1
        count = end-start+1
        with tempfile.TemporaryDirectory(dir=folder) as tmp:
            headers = Path(tmp)/'headers'
            segment = Path(tmp)/'data'
            with meter.lock:
                meter.active[start] = segment
            subprocess.run(['/usr/bin/curl','-q','-fsSL','--proto','=https','--proto-redir','=https','--retry','0',
                '--connect-timeout','12','--max-time','420','--speed-limit','8192','--speed-time','45','--max-filesize',str(count),
                '-D',str(headers),'-o',str(segment),'-r',f'{start}-{end}',remote.url],check=True)
            data = segment.read_bytes()
            expected = f'content-range: bytes {start}-{end}/{remote.size}'
            if len(data)!=count or expected not in headers.read_text('latin1').lower().strip().split('\n\n')[-1].splitlines():
                raise IOError('服务器返回的固件分段不匹配')
            with meter.lock:
                meter.done += count
                meter.active.pop(start,None)
            return data
    with partial.open('ab') as out:
        start = out.tell()
        if shutil.disk_usage(folder).free < remote.size-start+1024**3:
            raise OSError('磁盘剩余空间不足')
        meter = TransferMeter(start,remote.size)
        print(f'@download {start} {remote.size} -1',flush=True)
        thread=threading.Thread(target=meter.report,daemon=True)
        thread.start()
        try:
            starts = range(start, min(limit or remote.size,remote.size), CHUNK)
            for data in ordered_ranges(read, starts):
                if os.fstat(out.fileno()).st_size != out.tell():
                    raise IOError('缓存被其他进程修改，已停止写入')
                out.write(data)
                out.flush()
                os.fsync(out.fileno())
        finally:
            meter.stop.set()
            thread.join()
        print(f'@download {out.tell()} {remote.size} -1',flush=True)
    if limit and partial.stat().st_size < remote.size:
        return partial
    if not zipfile.is_zipfile(partial):
        raise ValueError('ZIP 无效，请清除下载缓存后重试')
    partial.replace(dest)
    return dest
