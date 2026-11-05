"""Verify native PAC replacement without stopping the listener (isolated port)."""
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.request
import urllib.parse
import urllib.error

root = Path(__file__).resolve().parents[1]
exe = root / "outputs/PAC菜单栏/PAC 管理.app/Contents/MacOS/PACBar"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
with tempfile.TemporaryDirectory() as directory:
    first = Path(directory) / "first.pac"
    second = Path(directory) / "配置 新 #?.pac"
    first.write_text("function FindProxyForURL(url, host) { return 'DIRECT'; }")
    second.write_text("function FindProxyForURL(url, host) { return 'PROXY 127.0.0.1:7892'; }")
    edited = Path(directory) / "edited.pac"
    edited.write_bytes(second.read_bytes().replace(b":7892", b":10809"))
    process = subprocess.Popen([str(exe), "--server-test", str(first), str(second), str(edited)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        observed = set()
        first_url = "http://127.0.0.1:18793/first.pac"
        second_url = "http://127.0.0.1:18793/" + urllib.parse.quote(second.name)
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError(process.communicate()[0].decode())
            try:
                with opener.open(first_url, timeout=0.3) as response:
                    observed.add(response.read())
            except OSError:
                time.sleep(0.1)
                continue
            try:
                with opener.open(second_url, timeout=0.3) as response:
                    observed.add(response.read())
            except OSError:
                pass
            if second.read_bytes() in observed:
                break
            time.sleep(0.1)
        assert observed == {first.read_bytes(), second.read_bytes()}, observed
        with opener.open(urllib.request.Request(second_url, method="HEAD"), timeout=1) as response:
            assert int(response.headers["Content-Length"]) == len(second.read_bytes())
        with opener.open(first_url, timeout=1) as response:
            assert response.read() == first.read_bytes()
        try:
            opener.open("http://127.0.0.1:18793/unknown.pac", timeout=1)
            raise AssertionError("Unknown PAC should return 404")
        except urllib.error.HTTPError as error:
            assert error.code == 404
        deadline = time.monotonic() + 7
        edited_seen = False
        while time.monotonic() < deadline:
            try:
                with opener.open(second_url, timeout=0.5) as response:
                    edited_seen |= response.read() == edited.read_bytes()
            except urllib.error.HTTPError as error:
                assert error.code == 404 and edited_seen
                break
            time.sleep(0.1)
        else:
            raise AssertionError("Expected edited content, then removal of its route")
        for _ in range(2):
            request = urllib.request.Request(first_url + "?do-not-log-this=1", headers={"User-Agent": "PACBar-visible-client"})
            with opener.open(request, timeout=1) as response:
                assert response.read() == first.read_bytes()
        request = urllib.request.Request(first_url, headers={"User-Agent": "PACBar-health"})
        with opener.open(request, timeout=1) as response:
            assert response.read() == first.read_bytes()
        print("PASS: selected filename route, Unicode/space/reserved characters, HEAD, old route preservation unknown route 404, edited content at same URL, and deletion")
    finally:
        process.terminate()
        output = process.communicate(timeout=3)[0].decode("utf-8")
    assert output.count("UA: PACBar-visible-client") == 2, output
    assert "UA: PACBar-health" not in output and "do-not-log-this" not in output, output
    assert "[请求] GET /first.pac · HTTP 200" in output, output
    print("PASS: real requests retained, internal probes and query strings omitted")
