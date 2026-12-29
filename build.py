#!/usr/bin/env python3
"""一键重新部署 Natty。编译签名后由安装脚本交接会话、替换并启动应用。

用法：python3 build.py（也可从其他目录传入本脚本的绝对路径）。
依赖：macOS、完整 Xcode、xcodegen、make；使用现有 make build 流程。
在 Natty 自身终端中执行时，转为独立进程并将输出写入日志，避免退出应用时中断构建。
"""

import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path


ROOT = Path(__file__).resolve().parent
APP_NAME = "Natty"
BUNDLE_ID = "com.itjun.natty"
INSTALLED_APP = Path("/Applications/Natty.app")
BUILT_APP = ROOT / "build/DerivedData.noindex/Build/Products/Debug/Natty.app"
STAGE_TIMES = []


@contextmanager
def stage(name):
    print(f"==> {name}", flush=True)
    started = time.perf_counter()
    try:
        yield
    finally:
        STAGE_TIMES.append((name, time.perf_counter() - started))


def running_pids(app):
    """只匹配这个应用包的主程序，不匹配 shell 命令或其他应用。"""
    executable = app / "Contents/MacOS" / APP_NAME
    pattern = "^" + re.escape(str(executable)) + "([[:space:]]|$)"
    result = subprocess.run(
        # macOS 默认排除祖先进程；在 Natty 自身终端中运行时也必须找到宿主应用。
        ["/usr/bin/pgrep", "-af", pattern], capture_output=True, text=True, check=False
    )
    if result.returncode == 1:
        return []
    if result.returncode != 0:
        raise RuntimeError(f"查询进程失败：{result.stderr.strip()}")
    return [int(pid) for pid in result.stdout.split()]


def process_parents():
    result = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid=,stat="], capture_output=True, text=True, check=True
    )
    parents = {}
    for line in result.stdout.splitlines():
        pid, parent, state = line.split()
        if not state.startswith("Z"):
            parents[int(pid)] = int(parent)
    return parents


def is_running_inside_app():
    app_pids = set(running_pids(INSTALLED_APP) + running_pids(BUILT_APP))
    if not app_pids:
        return False
    parents = process_parents()
    pid = os.getppid()
    while pid in parents:
        if pid in app_pids:
            return True
        pid = parents[pid]
    return False


def launch_detached_build():
    with tempfile.NamedTemporaryFile(prefix="natty-build-", suffix=".log", delete=False) as log:
        print(f"==> 从 Natty 内启动，构建将在独立进程中继续；日志：{log.name}", flush=True)
        # 独立会话避开应用退出时对整个 PTY 会话的清理；所有标准流也必须脱离终端。
        worker = subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "--worker"], cwd=ROOT,
            stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        print(f"    构建进程 PID：{worker.pid}，完成后将自动启动新应用", flush=True)


def wait_for_exit(app, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not running_pids(app):
            return True
        time.sleep(0.1)
    return not running_pids(app)


def require_handoff_support(app):
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleIdentifier") != BUNDLE_ID or info.get("CFBundleExecutable") != APP_NAME:
        raise RuntimeError(f"应用身份不匹配，已停止安装 {app}")
    if type(info.get("NattyInstallationHandoff")) is not int or info["NattyInstallationHandoff"] != 1:
        raise RuntimeError(f"{app} 不支持确认保留会话。未发送退出请求，请在终端任务结束并退出旧版后再安装")


def validate_receipt(receipt, action):
    if (not isinstance(receipt, dict) or receipt.get("action") != action
            or type(receipt.get("pid")) is not int or receipt["pid"] <= 1
            or not isinstance(receipt.get("sessions"), dict)):
        raise RuntimeError(f"Natty 会话交接回执无效（{action}）")
    for session, pair in receipt["sessions"].items():
        if (not re.fullmatch(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}#[0-9]+", session)
                or not isinstance(pair, dict)
                or any(type(pair.get(key)) is not int or pair[key] <= 1 for key in ("helper", "shell"))):
            raise RuntimeError("会话交接回执缺少有效的会话 ID 或进程号")


def request_handoff(app, pid, action):
    require_handoff_support(app)
    result = subprocess.run(
        [str(app / "Contents/MacOS" / APP_NAME), "--installation-handoff", action, str(pid)],
        capture_output=True, text=True, timeout=15,
    )
    if result.returncode:
        raise RuntimeError(f"Natty 未确认会话交接（{action}，PID {pid}，退出码 {result.returncode}）")
    receipt = json.loads(result.stdout)
    validate_receipt(receipt, action)
    if receipt["pid"] != pid:
        raise RuntimeError(f"回执并非来自目标 Natty（{action}，PID {pid}）")
    return receipt


def check_session_processes(sessions):
    if not sessions:
        return
    parents = process_parents()
    for session, pair in sessions.items():
        if pair["helper"] not in parents or parents.get(pair["shell"]) != pair["helper"]:
            raise RuntimeError(f"会话 {session} 的原托管进程或终端进程已退出（{pair}）")


def prepare_installation(app):
    pids = running_pids(app)
    if not pids:
        return None
    if len(pids) != 1:
        raise RuntimeError(f"{app} 同时有多个实例，无法安全交接会话")
    receipt = request_handoff(app, pids[0], "prepare")
    if not wait_for_exit(app, timeout=15):
        raise RuntimeError(f"{app} 未完成会话保存和退出，已停止安装")
    # 在替换应用包之前，先确认后台进程没有随旧窗口一起退出。
    check_session_processes(receipt["sessions"])
    return receipt


def verify_installation(app, before):
    pids = running_pids(app)
    if len(pids) != 1:
        raise RuntimeError(f"无法确认新应用已启动 {app}")
    if before is None:
        return
    validate_receipt(before, "prepare")
    if before["pid"] == pids[0]:
        raise RuntimeError(f"旧应用尚未退出 {app}")
    after = request_handoff(app, pids[0], "verify")
    for session, expected in before["sessions"].items():
        actual = after["sessions"].get(session)
        if actual != expected:
            raise RuntimeError(f"会话 {session} 未接回原进程，安装前 {expected}，安装后 {actual}")
    check_session_processes(before["sessions"])
    print(f"已核对 {len(before['sessions'])} 个终端，托管进程和终端进程 PID 均保留", flush=True)


def verify_running_build():
    with (INSTALLED_APP / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise RuntimeError("安装后的应用包标识不正确")
    # Debug 主程序负责加载 dylib，因此也核对实际包含应用代码的文件。
    for name in (APP_NAME, f"{APP_NAME}.debug.dylib"):
        source = BUILT_APP / "Contents/MacOS" / name
        if not source.is_file():
            if name == APP_NAME:
                raise RuntimeError(f"缺少构建产物：{source}")
            continue
        installed = INSTALLED_APP / "Contents/MacOS" / name
        if hashlib.sha256(source.read_bytes()).digest() != hashlib.sha256(installed.read_bytes()).digest():
            raise RuntimeError(f"安装后的 {name} 与本次构建不一致")
    pids = running_pids(INSTALLED_APP)
    if not pids:
        raise RuntimeError("新安装的 Natty 未运行")
    print(f"==> 新构建已安装并运行，PID：{', '.join(map(str, pids))}", flush=True)


def main():
    if sys.platform != "darwin":
        raise RuntimeError("Natty 当前仅支持在 macOS 上构建和运行")
    if sys.argv[1:] in (["--check-build"], ["--prepare-installation"]):
        if running_pids(BUILT_APP):
            raise RuntimeError("构建目录中的 Natty 仍在运行，请使用 python3 build.py 先交接会话")
        if sys.argv[1] == "--prepare-installation":
            print(json.dumps(prepare_installation(INSTALLED_APP)))
        elif running_pids(INSTALLED_APP):
            require_handoff_support(INSTALLED_APP)
        return
    if sys.argv[1:] == ["--verify-installation"]:
        verify_installation(INSTALLED_APP, json.load(sys.stdin))
        return
    if sys.argv[1:] not in ([], ["--worker"]):
        raise RuntimeError("未知构建参数")
    missing = [tool for tool in ("make", "xcodegen", "xcodebuild") if not shutil.which(tool)]
    if missing:
        raise RuntimeError(f"缺少构建工具：{', '.join(missing)}")
    if sys.argv[1:] != ["--worker"] and is_running_inside_app():
        launch_detached_build()
        return
    # 只有构建副本会在编译前被清除。已安装的实例由 install-app.sh 在编译成功后处理。
    before = None
    if running_pids(BUILT_APP):
        if running_pids(INSTALLED_APP):
            raise RuntimeError("安装版和构建副本同时运行，已停止安装")
        with stage("交接构建副本的终端会话"):
            before = prepare_installation(BUILT_APP)
    with stage("重新编译、签名、安装并启动"):
        subprocess.run(["make", "build"], cwd=ROOT, check=True)
    if before:
        verify_installation(INSTALLED_APP, before)
    verify_running_build()
    print("\n阶段耗时：", flush=True)
    for name, seconds in STAGE_TIMES:
        print(f"    {name}：{seconds:.1f}s", flush=True)
    print(f"    总计：{sum(seconds for _, seconds in STAGE_TIMES):.1f}s", flush=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n构建已取消", file=sys.stderr)
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print(f"\n构建失败：{error}", file=sys.stderr)
        sys.exit(1)
