#!/usr/bin/env python3
"""用临时进程和交接回执验证构建脚本，不退出或构建真实的 Natty。"""
import importlib.util
import json
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import uuid


ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform == "darwin", "使用 macOS 的 pgrep 语义")
class BuildProcessTests(unittest.TestCase):
    def test_build_recognizes_its_host_application(self):
        with tempfile.TemporaryDirectory(prefix="natty-build-测试 空格-") as directory:
            app = Path(directory) / "Natty.app"
            executable = app / "Contents/MacOS/Natty"
            executable.parent.mkdir(parents=True)
            executable.symlink_to("/bin/sh")
            # 用应用路径启动真实父进程，复现从 Natty 的终端调用脚本。
            probe = f"""
import importlib.util
import json
import os
from pathlib import Path
spec = importlib.util.spec_from_file_location("natty_build", {str(ROOT / 'build.py')!r})
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)
build.INSTALLED_APP = Path({str(app)!r})
build.BUILT_APP = Path({str(app / 'missing')!r})
pids = build.running_pids(build.INSTALLED_APP)
assert os.getppid() in pids, (os.getppid(), pids)
assert build.is_running_inside_app(), "未识别宿主应用"
print(json.dumps(pids))
"""
            result = subprocess.run(
                [str(executable), "-c", shlex.join([sys.executable, "-B", "-c", probe]) + "; exit $?"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(json.loads(result.stdout))

    def test_external_terminal_stays_in_foreground(self):
        spec = importlib.util.spec_from_file_location("natty_build", ROOT / "build.py")
        build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(build)
        with tempfile.TemporaryDirectory(prefix="natty-build-external-") as directory:
            app = Path(directory) / "Natty.app"
            executable = app / "Contents/MacOS/Natty"
            executable.parent.mkdir(parents=True)
            executable.symlink_to("/bin/sleep")
            build.INSTALLED_APP = app
            build.BUILT_APP = app / "missing"
            with subprocess.Popen([str(executable), "10"]) as process:
                try:
                    self.assertIn(process.pid, build.running_pids(app))
                    self.assertFalse(build.is_running_inside_app())
                finally:
                    process.terminate()


class InstallationHandoffTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("natty_build", ROOT / "build.py")
        self.build = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.build)
        temp = tempfile.TemporaryDirectory(prefix="natty-install-")
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name) / "Natty.app"
        self.build.INSTALLED_APP = self.app
        self.build.BUILT_APP = self.app.parent / "build/Natty.app"
        self.session = str(uuid.uuid4()).upper() + "#1"
        self.before = dict(pid=10, action="prepare", sessions={self.session: dict(helper=11, shell=12)})

    def test_legacy_version_receives_no_quit_or_fallback(self):
        info = dict(CFBundleIdentifier=self.build.BUNDLE_ID, CFBundleExecutable="Natty")
        (self.app / "Contents").mkdir(parents=True)
        (self.app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        self.build.running_pids = mock.Mock(return_value=[10])
        with mock.patch.object(subprocess, "run") as command:
            with self.assertRaisesRegex(RuntimeError, "不支持确认"):
                self.build.prepare_installation(self.app)
            command.assert_not_called()

    def test_missing_or_wrong_acknowledgement_stops_install(self):
        self.build.running_pids = mock.Mock(return_value=[10])
        self.build.require_handoff_support = mock.Mock()
        self.build.wait_for_exit = mock.Mock()
        for receipt in (None, {}, dict(self.before, pid=8), dict(self.before, action="verify"),
                        dict(self.before, sessions={self.session: dict(helper=11)})):
            response = subprocess.CompletedProcess([], 75 if receipt is None else 0, json.dumps(receipt))
            with self.subTest(receipt=receipt), mock.patch.object(subprocess, "run", return_value=response) as run:
                with self.assertRaises(RuntimeError):
                    self.build.prepare_installation(self.app)
                self.assertEqual(run.call_count, 1)
                self.assertEqual(run.call_args.args[0][1:], ["--installation-handoff", "prepare", "10"])
        self.build.wait_for_exit.assert_not_called()

    def test_refuse_replacement_if_gui_stays_open_or_child_dies(self):
        self.build.running_pids = mock.Mock(return_value=[10])
        self.build.request_handoff = mock.Mock(return_value=self.before)
        self.build.wait_for_exit = mock.Mock(return_value=False)
        with self.assertRaisesRegex(RuntimeError, "未完成会话保存"):
            self.build.prepare_installation(self.app)
        self.build.wait_for_exit.return_value = True
        self.build.process_parents = mock.Mock(return_value={11: 1, 12: 1})
        with self.assertRaisesRegex(RuntimeError, "进程已退出"):
            self.build.prepare_installation(self.app)

    def test_restored_tab_alone_does_not_count_as_a_preserved_session(self):
        self.build.running_pids = mock.Mock(return_value=[20])
        for sessions in ({}, {self.session: dict(helper=11, shell=22)}, {self.session: dict(helper=21, shell=12)}):
            with self.subTest(sessions=sessions):
                self.build.request_handoff = mock.Mock(return_value=dict(pid=20, action="verify", sessions=sessions))
                with self.assertRaisesRegex(RuntimeError, "未接回原进程"):
                    self.build.verify_installation(self.app, self.before)


if __name__ == "__main__":
    unittest.main()
