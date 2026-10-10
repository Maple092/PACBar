"""User-invoked PAC recovery. Importing this module never changes the network."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import time
from datetime import datetime
from urllib.request import build_opener, ProxyHandler

ROOT = Path(__file__).resolve().parent
STATE = ROOT / 'state'
NET = '/usr/sbin/networksetup'
URL = 'http://127.0.0.1:18792/gpt-v2-http.pac'
MODES = {'http': ('-getwebproxy', '-setwebproxystate'),
         'https': ('-getsecurewebproxy', '-setsecurewebproxystate'),
         'socks': ('-getsocksfirewallproxy', '-setsocksfirewallproxystate'),
         'auto': ('-getautoproxyurl', '-setautoproxystate'),
         'discovery': ('-getproxyautodiscovery', '-setproxyautodiscovery')}


def run(args):
    result = subprocess.run(args, text=True, capture_output=True,
                            env={**os.environ, 'LC_ALL': 'C'}, timeout=60)
    if result.returncode or 'Error:' in result.stdout:
        raise RuntimeError((result.stderr or result.stdout).strip() or '命令未成功')
    return result.stdout.strip()


def fields(text):
    return dict(line.split(': ', 1) for line in text.splitlines() if ': ' in line)


def enabled(text):
    parsed = fields(text)
    value = parsed.get('Enabled')
    if value is None and parsed.get('Auto Proxy Discovery') in ('On', 'Off'):
        value = 'Yes' if parsed['Auto Proxy Discovery'] == 'On' else 'No'
    if value not in ('Yes', 'No'):
        raise RuntimeError('无法识别代理状态，已停止，未修改网络。')
    return value == 'Yes'


def snapshot(service):
    data = {'service': service, 'time': datetime.now().astimezone().isoformat()}
    for key, (getter, _) in MODES.items():
        raw = run([NET, getter, service])
        data[key] = {'enabled': enabled(raw), 'raw': raw}
    data['auto']['url'] = fields(data['auto']['raw']).get('URL', '')
    if data['auto']['enabled'] and data['auto']['url'] in ('', '(null)'):
        raise RuntimeError('原 PAC 地址无法识别，停止以确保可以恢复。')
    return data


def desired(data):
    return (data['auto']['enabled'] and data['auto']['url'] == URL
            and all(not data[k]['enabled'] for k in ('http', 'https', 'socks', 'discovery')))


def command(*args):
    return shlex.join([NET, *args])


def restore_lines(data):
    service = data['service']
    lines = []
    old_url = data['auto']['url']
    if old_url and old_url != '(null)':
        lines.append(command('-setautoproxyurl', service, old_url))
    for key, (_, setter) in MODES.items():
        lines.append(command(setter, service, 'on' if data[key]['enabled'] else 'off'))
    return lines


def apply_lines(service):
    return [command('-setautoproxyurl', service, URL),
            command('-setautoproxystate', service, 'on')] + [
                command(MODES[k][1], service, 'off')
                for k in ('http', 'https', 'socks', 'discovery')]


def elevated_transaction(lines, original):
    # Only toggles proxy state/PAC URL; DNS, bypass domains and fixed proxy addresses stay intact.
    rollback = '\n'.join(restore_lines(original))
    script = ('set -e\nrollback() {\nset +e\n' + rollback +
              '\n}\ntrap rollback EXIT\n' + '\n'.join(lines) + '\ntrap - EXIT\n')
    applescript = 'do shell script ' + json.dumps(script, ensure_ascii=False) + ' with administrator privileges'
    run(['/usr/bin/osascript', '-e', applescript])


def fetch_pac():
    # Explicitly ignore shell proxy variables and macOS proxy discovery for loopback checks.
    with build_opener(ProxyHandler({})).open(URL, timeout=3) as response:
        if response.status != 200:
            raise RuntimeError('PAC 服务未返回 200。')
        return response.read(65537)


def ensure_server():
    expected = (ROOT / 'gpt-v2-http.pac').read_bytes()
    try:
        actual = fetch_pac()
    except Exception:
        # Never terminate or replace an unrelated listener.
        try:
            with socket.create_connection(('127.0.0.1', 18792), timeout=1):
                raise RuntimeError('18792 端口已被占用，且未能读取预期 PAC。请检查原服务；未修改网络。')
        except OSError:
            pass
        with (STATE / 'server.log').open('ab') as log:
            proc = subprocess.Popen([sys.executable, str(ROOT / 'serve-pac.py')],
                                    stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                    start_new_session=True, cwd=ROOT)
        for _ in range(30):
            if proc.poll() is not None:
                raise RuntimeError('PAC 服务启动失败，请查看 state/server.log；未修改网络。')
            try:
                actual = fetch_pac()
                break
            except Exception:
                time.sleep(0.1)
        else:
            raise RuntimeError('PAC 服务未就绪，未修改网络。')
    if actual != expected:
        raise RuntimeError('现有 PAC 服务的文件与项目版本不一致。请先停止旧服务，再重试；未修改网络。')


def choose_service():
    names = [line.strip() for line in run([NET, '-listallnetworkservices']).splitlines()
             if line.strip() and not line.startswith('An asterisk') and not line.startswith('*')]
    if not names:
        raise RuntimeError('没有找到可用网络服务。')
    items = ', '.join(json.dumps(n, ensure_ascii=False) for n in names)
    script = ('set selectedService to choose from list {' + items +
              '} with prompt "请选择当前上网使用的网络服务（通常是 Wi-Fi）" '
              'with title "恢复 GPT PAC"\n'
              'if selectedService is false then return ""\n'
              'return item 1 of selectedService')
    chosen = run(['/usr/bin/osascript', '-e', script])
    if chosen not in names:
        raise RuntimeError('已取消，没有修改网络。')
    return chosen


def save_json(path, value):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2))
    temp.chmod(0o600)
    temp.replace(path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['restore-pac', 'undo'])
    args = parser.parse_args()
    STATE.mkdir(mode=0o700, exist_ok=True)
    with (STATE / 'helper.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('另一个恢复操作仍在运行，请稍后重试。')
        latest = STATE / 'last-change.json'
        if args.action == 'restore-pac':
            # Read and verify everything before asking macOS to apply network changes.
            service = choose_service()
            with socket.create_connection(('127.0.0.1', 7892), timeout=3):
                pass
            ensure_server()
            before = snapshot(service)
            if desired(before):
                print('当前网络已使用正确的 HTTP PAC，无需修改。')
                return
            backup = STATE / ('before-' + datetime.now().strftime('%Y%m%d-%H%M%S-%f') + '.json')
            save_json(backup, before)
            print('已备份原代理设置。macOS 接下来可能要求管理员授权。', flush=True)
            elevated_transaction(apply_lines(service), before)
            after = snapshot(service)
            if not desired(after):
                elevated_transaction(restore_lines(before), after)
                raise RuntimeError('验证未通过，已尝试恢复原设置；请核对系统代理页面。')
            save_json(latest, {'backup': backup.name})
            print('已恢复 HTTP PAC：' + URL + '\nHTTP、HTTPS、SOCKS 固定代理已关闭。\n请发送一条新的 GPT 消息验证连接。')
        else:
            if not latest.exists():
                raise RuntimeError('没有可撤销的成功恢复记录。')
            name = json.loads(latest.read_text())['backup']
            if Path(name).name != name:
                raise RuntimeError('备份记录无效。')
            before = json.loads((STATE / name).read_text())
            current = snapshot(before['service'])
            if before['auto']['enabled'] and before['auto']['url'].startswith('http://127.0.0.1:18792/'):
                ensure_server()
            elevated_transaction(restore_lines(before), current)
            restored = snapshot(before['service'])
            if any(restored[k]['enabled'] != before[k]['enabled'] for k in MODES):
                raise RuntimeError('恢复状态验证未通过，请按备份核对系统设置。')
            if before['auto']['enabled'] and restored['auto']['url'] != before['auto']['url']:
                raise RuntimeError('恢复 PAC 地址验证未通过，请核对系统设置。')
            latest.rename(STATE / ('undone-' + datetime.now().strftime('%Y%m%d-%H%M%S-%f') + '.json'))
            print('已恢复上次点击按钮前的代理配置。PAC 服务保留运行。')


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print('操作未完成：' + str(exc), file=sys.stderr)
        sys.exit(1)
