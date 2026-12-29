#!/usr/bin/env python3
"""隔离验证开发安装交接和正常退出。需要已有 Debug 产物、macOS 图形会话和 paramiko。"""

import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest
import uuid

import paramiko


ROOT = Path(__file__).resolve().parents[1]
BUILT = ROOT / "build/DerivedData.noindex/Build/Products/Debug/Natty.app"


def wait_for(predicate, label, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError(f"等待超时 {label}")


def is_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


class LoopbackSSH(paramiko.ServerInterface):
    """只接受本次临时密钥和一个 PTY。没有远程命令执行功能。"""

    def __init__(self):
        self.key = paramiko.ECDSAKey.generate()
        self.ready = threading.Event()

    def check_auth_publickey(self, username, key):
        return paramiko.AUTH_SUCCESSFUL if key == self.key else paramiko.AUTH_FAILED

    def get_allowed_auths(self, username):
        return "publickey"

    def check_channel_request(self, kind, chanid):
        return paramiko.OPEN_SUCCEEDED if kind == "session" else paramiko.OPEN_FAILED_ADMINISTRATIVELY_PROHIBITED

    def check_channel_pty_request(self, *args):
        return True

    def check_channel_window_change_request(self, *args):
        return True

    def check_channel_shell_request(self, channel):
        self.channel = channel
        self.ready.set()
        return True


class InstallationTests(unittest.TestCase):
    def setUp(self):
        # 路径要短，OpenSSH 创建 ControlPath 时还会追加随机后缀。
        temp = tempfile.TemporaryDirectory(dir="/private/tmp", prefix="ns.")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "h"
        self.mux = self.home / ".ssh" / ("ghostty-" + "3" * 40)
        self.mux.parent.mkdir(mode=0o700, parents=True)
        self.env = dict(HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), ZDOTDIR=str(self.home),
                        USER=os.environ["USER"], LOGNAME=os.environ["USER"], SHELL="/bin/zsh",
                        PATH="/usr/bin:/bin:/usr/sbin:/sbin", TMPDIR=str(self.home) + "/", LANG="en_US.UTF-8")
        nonce = uuid.uuid4().hex
        self.domain = "local.nattycheck." + nonce
        self.app = self.root / "Applications" / f"NattyProbe-{nonce}.app"
        self.app.parent.mkdir()
        self.source = self.root / "staged.app"
        subprocess.run(["ditto", BUILT, self.source], check=True)
        plist = self.source / "Contents/Info.plist"
        info = plistlib.loads(plist.read_bytes())
        info.update(CFBundleIdentifier=self.domain, CFBundleName=self.app.stem)
        for key in ("CFBundleURLTypes", "CFBundleDocumentTypes", "NSServices"):
            info.pop(key, None)
        plist.write_bytes(plistlib.dumps(info))
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", self.source], check=True)
        subprocess.run(["ditto", self.source, self.app], check=True)

        self.ids = [str(uuid.uuid4()).upper() for _ in range(2)]
        local, remote = self.ids
        snapshot = dict(version=2, selected=local, localGroup=[local], ungrouped=[remote], tabs=[
            dict(id=local, generation=0, isAttachOnly=True, directory=str(self.home)),
            dict(id=remote, generation=0, isAttachOnly=True, alias="natty-test.invalid"),
        ])
        defaults = {"session.openTabs": json.dumps(snapshot).encode(), "SUEnableAutomaticChecks": False,
                    "SUHasLaunchedBefore": True, "terminal.loginEnvironment": {"PATH": self.env["PATH"]}}
        subprocess.run(["defaults", "import", self.domain, "-"], input=plistlib.dumps(defaults), check=True)
        self.addCleanup(self.cleanup_defaults)
        self.folders = [Path(f"/tmp/1a-term-v1-{os.getuid()}/{key}-0") for key in self.ids]
        self.start_session(0, "/bin/zsh", "-f", "-c", 'sleep 180 & print $! > "$HOME/worker"; wait')
        self.start_ssh()
        self.worker = int((self.home / "worker").read_text())
        self.before = self.session_pids()
        print(f"本地和 SSH 会话 {self.before}，本地任务 {self.worker}，共享连接 {self.master.pid}", flush=True)

    def cleanup_defaults(self):
        subprocess.run(["defaults", "delete", self.domain], check=True)
        # 部分 macOS 版本在删除独立测试域后仍会留下一个空字典。
        path = Path.home() / "Library/Preferences" / (self.domain + ".plist")
        if path.is_file() and not path.is_symlink() and plistlib.loads(path.read_bytes()) == {}:
            path.unlink()

    def start_session(self, index, *args):
        folder = self.folders[index]
        folder.mkdir(mode=0o700, parents=True)
        self.addCleanup(self.cleanup_session, folder)
        subprocess.run([self.app / "Contents/Helpers/NattySessionHost", folder, "100", "34", "16000000", *args],
                       cwd=self.home, env=self.env, check=True, timeout=10)

    def cleanup_session(self, folder):
        # 失败时只清理本次创建的 UUID。正常退出的断言在清理之前完成。
        if (folder / "s").exists():
            with socket.socket(socket.AF_UNIX) as client:
                client.settimeout(1)
                client.connect(str(folder / "s"))
                client.sendall(b"K\0\0\0\0")
            wait_for(lambda: not (folder / "s").exists(), "清理临时会话")
        shutil.rmtree(folder, ignore_errors=True)

    def start_ssh(self):
        self.server = LoopbackSSH()
        key = self.root / "id"
        self.server.key.write_private_key_file(str(key))
        host = paramiko.ECDSAKey.generate()
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(10)
            port = listener.getsockname()[1]
            known = self.root / "known_hosts"
            known.write_text(f"[127.0.0.1]:{port} {host.get_name()} {host.get_base64()}\n")
            self.master = subprocess.Popen([
                "/usr/bin/ssh", "-F", "/dev/null", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={known}",
                "-o", "GlobalKnownHostsFile=/dev/null", "-MN", "-S", self.mux, "-p", str(port),
                "-i", key, "user@127.0.0.1",
            ], env=self.env, cwd=self.home)
            self.addCleanup(stop, self.master)
            client, _ = listener.accept()
        self.transport = paramiko.Transport(client)
        self.addCleanup(self.transport.close)
        self.transport.add_server_key(host)
        self.transport.start_server(server=self.server)
        wait_for(self.mux.exists, "SSH 共享连接")
        self.start_session(1, "/usr/bin/ssh", "-F", "/dev/null", "-o", "ProxyCommand=/usr/bin/false",
                           "-S", str(self.mux), "-tt", "user@127.0.0.1")
        self.assertTrue(self.server.ready.wait(10))
        self.server.channel.settimeout(5)

    def session_pids(self):
        pairs = []
        for folder, executable in zip(self.folders, ("/bin/zsh", "/usr/bin/ssh")):
            with socket.socket(socket.AF_UNIX) as status:
                status.settimeout(2)
                status.connect(str(folder / "p"))
                kind, size, pid = struct.unpack("!cII", status.recv(9, socket.MSG_WAITALL))
            self.assertEqual((kind, size), (b"S", 12))
            output = subprocess.check_output(["ps", "-p", str(pid), "-o", "ppid=,comm="], text=True)
            parent, name = output.strip().split(None, 1)
            self.assertEqual(name, executable)
            pairs.append((int(parent), pid))
        return pairs

    def launch(self):
        home = json.dumps(str(Path.home()))
        ssh = json.dumps(str(Path.home() / ".ssh"))
        rules = (f'(version 1)(allow default)(deny file-write* (subpath {home})(subpath "/Applications"))'
                 f'(deny file-read* (subpath {ssh}))(deny network-outbound (remote ip "*:*"))')
        self.gui = subprocess.Popen(["/usr/bin/sandbox-exec", "-p", rules, self.app / "Contents/MacOS/Natty"],
                                    cwd=self.home, env=self.env)
        self.addCleanup(stop, self.gui)

    def defaults(self):
        return plistlib.loads(subprocess.check_output(["defaults", "export", self.domain, "-"]))

    def assert_continuity(self, launches):
        def is_attached():
            self.assertIsNone(self.gui.poll())
            history = json.loads(self.defaults().get("ssh.connectionHistory", b"[]"))
            return sum(e["event"] == "attached" and e["tab"] == self.ids[1] for e in history) >= launches

        wait_for(is_attached, "新窗口接回 SSH")
        self.assertEqual(self.session_pids(), self.before)
        self.assertTrue(is_alive(self.worker))
        self.assertIsNone(self.master.poll())
        self.assertTrue(self.transport.is_authenticated())
        # 从原通道询问光标位置，验证重启后的终端仍能双向收发。
        self.server.channel.sendall(b"\033[6n")
        self.assertRegex(self.server.channel.recv(256), rb"\033\[\d+;\d+R")
        print(f"第 {launches} 次启动，GUI {self.gui.pid}，终端 PID 未变，SSH 原通道应答正常", flush=True)

    def make_installer(self):
        # 只替换目标路径、身份与系统的注册/启动入口，保持真实安装脚本和构建程序的交接逻辑。
        program = (ROOT / "build.py").read_text().replace("com.itjun.natty", self.domain)
        program = program.replace("/Applications/Natty.app", str(self.app))
        self.assertIn(f'INSTALLED_APP = Path("{self.app}")', program)
        (self.root / "build.py").write_text(program)
        script = (ROOT / "scripts/install-app.sh").read_text().replace("com.itjun.natty", self.domain)
        script = script.replace("/Applications", str(self.app.parent))
        script = re.sub(r"^APP_BUNDLE=.*$", f'APP_BUNDLE="{self.app.name}"', script, flags=re.MULTILINE)
        script = re.sub(r"^LSREGISTER=.*$", 'LSREGISTER="/usr/bin/true"', script, flags=re.MULTILINE)
        self.assertNotIn("/Applications/", (program + script).replace(str(self.app.parent), ""))
        self.assertNotIn("com.itjun.natty", program + script)
        self.assertIn('LSREGISTER="/usr/bin/true"', script)
        self.installer = self.root / "scripts/install-app.sh"
        self.installer.parent.mkdir()
        self.installer.write_text(script)
        launcher = self.root / "open"
        launcher.write_text(f'#!/bin/sh\n[ "$1" = "{self.app}" ] || exit 1\ntouch "$HOME/relaunch"\n')
        launcher.chmod(0o700)

    def start_installer(self, stderr=None):
        installer = subprocess.Popen(["/bin/bash", self.installer, self.source], cwd=self.root,
                                     env=dict(self.env, PATH=str(self.root) + ":" + self.env["PATH"]),
                                     stderr=stderr, text=True)
        self.addCleanup(stop, installer)
        return installer

    def test_no_reply_leaves_app_running(self):
        self.make_installer()
        self.launch()
        self.assert_continuity(1)
        original = self.app.stat().st_ino
        self.gui.send_signal(signal.SIGSTOP)
        try:
            installer = self.start_installer(stderr=subprocess.PIPE)
            _, error = installer.communicate(timeout=25)
            self.assertNotEqual(installer.returncode, 0)
            self.assertIn("未确认会话交接", error)
            self.assertEqual(self.app.stat().st_ino, original)
            self.assertFalse((self.home / "relaunch").exists())
        finally:
            self.gui.send_signal(signal.SIGCONT)
        # 超时后恢复窗口，先前的延迟通知也不能再触发退出。
        self.assert_continuity(1)
        self.quit_and_check()

    def test_cold_legacy_quit_with_preservation_flag(self):
        self.launch()
        self.assert_continuity(1)
        self.quit_app("quit preserving terminal sessions true")
        self.assert_saved_tabs(True)
        self.assertEqual(self.session_pids(), self.before)
        self.launch()
        self.assert_continuity(2)
        self.quit_and_check()

    def test_install_restart_and_quit(self):
        self.make_installer()
        self.launch()
        self.assert_continuity(1)
        for launches in (2, 3):
            marker = self.home / "relaunch"
            installer = self.start_installer()
            wait_for(lambda: installer.poll() is not None or marker.exists(), "替换应用", timeout=35)
            self.assertIsNone(installer.poll())
            self.assertEqual(self.gui.wait(5), 0)
            marker.unlink()
            self.assertEqual(self.session_pids(), self.before)
            self.assert_saved_tabs(True)
            self.launch()
            self.assertEqual(installer.wait(25), 0)
            self.assert_continuity(launches)

        self.quit_and_check()

    def quit_app(self, command):
        self.assertEqual(self.app.parent.parent, self.root)
        subprocess.run(["osascript", "-e", f'tell application "{self.app}" to {command}'], check=True, timeout=20)
        self.assertEqual(self.gui.wait(15), 0)

    def quit_and_check(self):
        # 普通 quit 走与应用菜单相同的退出判断，不带保留参数。
        self.quit_app("quit")
        self.master.wait(5)
        pids = [self.worker] + [pid for pair in self.before for pid in pair]
        wait_for(lambda: not any(map(is_alive, pids)) and not self.transport.is_active(), "退出后进程清理")
        self.assertFalse(self.mux.exists())
        for folder in self.folders:
            self.assertFalse((folder / "s").exists())
        self.assert_saved_tabs(False)

    def assert_saved_tabs(self, is_preserved):
        tabs = json.loads(self.defaults()["session.openTabs"])["tabs"]
        self.assertCountEqual([tab["id"] for tab in tabs], self.ids)
        for tab in tabs:
            self.assertIs(tab.get("isAttachOnly"), is_preserved)


if __name__ == "__main__":
    unittest.main()
