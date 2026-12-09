#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# 星巡 AI 智能运维 - extract_archive.py 自测脚本（仅标准库）
#
# 运行：
#   /usr/bin/python3 desktop_client/tools/extract_archive_selftest.py
# 也可用环境变量 XINGXUN_SELFTEST_PY 指定被测脚本使用的解释器。
# 全部用例通过退出码 0，任一失败退出码 1（并打印差异）。

import bz2
import gzip
import importlib.util
import io
import json
import lzma
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import traceback
import zipfile

# 自测过程中不生成 __pycache__，避免在工作目录留下被测脚本之外的文件。
sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "extract_archive.py")
PYTHON = os.environ.get("XINGXUN_SELFTEST_PY") or sys.executable

PROGRESS_TAG = "@@XINGXUN-EXTRACT@@"
DONE_TAG = "@@XINGXUN-EXTRACT-DONE@@"

PROGRESS_RE = re.compile(r'^\{"phase":"running","files":\d+,"bytes":\d+\}$')
DONE_OK_RE = re.compile(r'^\{"status":"ok","files":\d+,"bytes":\d+,"skipped":\d+,"dirs":\d+,"target":".*"\}$')
DONE_ERR_RE = re.compile(r'^\{"status":"error","message":".*"\}$')

TMP_ESCAPE = "/tmp/xingxun-escape.txt"


class Case(object):
    def __init__(self, name):
        self.name = name
        self.checks = 0
        self.failures = []

    def check(self, cond, detail):
        self.checks += 1
        if not cond:
            self.failures.append(detail)

    def eq(self, actual, expected, detail):
        self.check(actual == expected, detail + "（期望 " + repr(expected) + "，实际 " + repr(actual) + "）")


class Run(object):
    def __init__(self, returncode, stdout, stderr, cmd):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr
        self.cmd = cmd
        self.lines = [line for line in stdout.splitlines() if line.strip() != ""]
        self.progress = []
        self.done = None
        self.done_count = 0
        self.parse_errors = []
        self._parse()

    def _parse(self):
        for line in self.lines:
            if line.startswith(PROGRESS_TAG):
                text = line[len(PROGRESS_TAG):].strip()
                try:
                    self.progress.append(json.loads(text))
                except ValueError as exc:
                    self.parse_errors.append("进度行不是合法 JSON：" + repr(line) + "（" + str(exc) + "）")
            elif line.startswith(DONE_TAG):
                text = line[len(DONE_TAG):].strip()
                self.done_count += 1
                try:
                    self.done = json.loads(text)
                except ValueError as exc:
                    self.parse_errors.append("DONE 行不是合法 JSON：" + repr(line) + "（" + str(exc) + "）")
            else:
                self.parse_errors.append("无法识别的 stdout 行：" + repr(line))

    def message(self):
        if isinstance(self.done, dict):
            return str(self.done.get("message", ""))
        return ""

    def status(self):
        if isinstance(self.done, dict):
            return self.done.get("status")
        return None


def run_extract(archive, target, extra=None, timeout=120, via_stdin=False):
    if via_stdin:
        with open(SCRIPT, "rb") as fh:
            script_bytes = fh.read()
        cmd = [PYTHON, "-I", "-", archive, target]
        if extra:
            cmd.extend(extra)
        proc = subprocess.run(
            cmd,
            input=script_bytes,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
    else:
        cmd = [PYTHON, "-I", SCRIPT, archive, target]
        if extra:
            cmd.extend(extra)
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
    stdout = proc.stdout.decode("utf-8", "replace")
    stderr = proc.stderr.decode("utf-8", "replace")
    return Run(proc.returncode, stdout, stderr, cmd)


def write_zip(path, entries):
    # entries: (name, data) 或 (name, data, mode)；data 为 None 表示目录项。
    with zipfile.ZipFile(path, "w") as zf:
        for entry in entries:
            name = entry[0]
            data = entry[1]
            mode = entry[2] if len(entry) > 2 else None
            if data is None:
                info = zipfile.ZipInfo(name)
                info.external_attr = ((0o40755 if mode is None else mode) << 16) | 0o10
                zf.writestr(info, b"")
            else:
                raw = data.encode("utf-8") if isinstance(data, str) else data
                if mode is None:
                    zf.writestr(name, raw)
                else:
                    info = zipfile.ZipInfo(name)
                    info.external_attr = mode << 16
                    zf.writestr(info, raw)


def write_tar(path, entries):
    # entries: (kind, name, payload)；kind: file/dir/sym/hard/fifo/chr。
    # 按文件名后缀选择真实压缩模式，避免把 .tar.gz 写成未压缩 tar。
    name = os.path.basename(path).lower()
    if name.endswith((".tar.gz", ".tgz")):
        mode = "w:gz"
    elif name.endswith((".tar.bz2", ".tbz2")):
        mode = "w:bz2"
    elif name.endswith((".tar.xz", ".txz")):
        mode = "w:xz"
    else:
        mode = "w"
    with tarfile.open(path, mode) as tf:
        for entry in entries:
            kind = entry[0]
            name = entry[1]
            payload = entry[2] if len(entry) > 2 else None
            info = tarfile.TarInfo(name)
            if kind == "file":
                raw = payload.encode("utf-8") if isinstance(payload, str) else payload
                info.size = len(raw)
                info.mode = 0o644
                tf.addfile(info, io.BytesIO(raw))
            elif kind == "dir":
                info.type = tarfile.DIRTYPE
                info.mode = 0o755
                tf.addfile(info)
            elif kind == "sym":
                info.type = tarfile.SYMTYPE
                info.linkname = payload
                info.mode = 0o777
                tf.addfile(info)
            elif kind == "hard":
                info.type = tarfile.LNKTYPE
                info.linkname = payload
                info.mode = 0o644
                tf.addfile(info)
            elif kind == "fifo":
                info.type = tarfile.FIFOTYPE
                info.mode = 0o644
                tf.addfile(info)
            elif kind == "chr":
                info.type = tarfile.CHRTYPE
                info.devmajor = 1
                info.devminor = 3
                info.mode = 0o666
                tf.addfile(info)
            else:
                raise ValueError("未知 tar 成员类型：" + kind)


def read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


def write_bytes(path, data):
    with open(path, "wb") as fh:
        fh.write(data)


def modes(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def out_target(work, name="out"):
    return os.path.join(work, name)


# ---------------- 用例 1-10：题目要求覆盖 ----------------


def test_01_zip_normal(case, work):
    archive = os.path.join(work, "sample.zip")
    content_cn = "第一行：星巡 AI 智能运维\n第二行：中文文件名内容\n"
    write_zip(
        archive,
        [
            ("pkg/", None),
            ("pkg/子目录/", None),
            ("pkg/子目录/中文名.txt", content_cn),
            ("pkg/readme.md", "hello xingxun\n"),
            ("pkg/data/", None),
            ("pkg/data/nested.bin", b"\x00\x01\x02abc\xff"),
        ],
    )
    target = os.path.join(work, "out", "deep", "nested", "target")
    run = run_extract(archive, target)
    case.eq(run.returncode, 0, "zip 正常解压退出码")
    case.eq(run.status(), "ok", "zip 正常解压 DONE.status")
    case.eq(run.done.get("files") if run.done else None, 3, "zip 正常解压文件计数")
    case.check(run.done.get("dirs", 0) >= 3, "zip 正常解压目录计数应 >= 3")
    case.eq(run.parse_errors, [], "stdout 协议解析")
    cn_path = os.path.join(target, "pkg", "子目录", "中文名.txt")
    case.check(os.path.isdir(os.path.join(target, "pkg", "子目录")), "多级子目录应存在")
    case.check(os.path.isfile(cn_path), "中文文件名应存在")
    case.eq(read_bytes(cn_path).decode("utf-8"), content_cn, "中文文件内容一致")
    case.eq(read_bytes(os.path.join(target, "pkg", "readme.md")).decode("utf-8"), "hello xingxun\n", "readme 内容一致")
    case.eq(read_bytes(os.path.join(target, "pkg", "data", "nested.bin")), b"\x00\x01\x02abc\xff", "二进制内容一致")
    case.eq(run.done.get("target") if run.done else None, target, "DONE.target 为规范化绝对路径")
    case.check(os.path.isdir(os.path.join(work, "out", "deep")), "多级父目录应被创建")


def test_02_tar_gz_and_tgz(case, work):
    content = "tar 成员内容：星巡\n"
    entries = [
        ("dir", "app"),
        ("dir", "app/conf"),
        ("file", "app/conf/app.conf", content),
        ("file", "app/run.sh", "#!/bin/sh\necho xingxun\n"),
    ]
    archives = [("sample.tar.gz", os.path.join(work, "out_gz")), ("sample.tgz", os.path.join(work, "out_tgz"))]
    for name, target in archives:
        archive = os.path.join(work, name)
        write_tar(archive, entries)
        run = run_extract(archive, target)
        case.eq(run.returncode, 0, name + " 退出码")
        case.eq(run.status(), "ok", name + " DONE.status")
        case.eq(run.done.get("files") if run.done else None, 2, name + " 文件计数")
        conf = os.path.join(target, "app", "conf", "app.conf")
        case.check(os.path.isfile(conf), name + " 目录结构应还原")
        case.eq(read_bytes(conf).decode("utf-8"), content, name + " 内容一致")
        case.eq(read_bytes(os.path.join(target, "app", "run.sh")).decode("utf-8"), "#!/bin/sh\necho xingxun\n", name + " run.sh 内容")
        case.eq(modes(conf), 0o644, name + " 文件权限 0644")
        case.eq(modes(os.path.join(target, "app", "conf")), 0o755, name + " 目录权限 0755")


def test_03_single_gz(case, work):
    plain = "单文件压缩流内容\nline2\n".encode("utf-8")
    archive = os.path.join(work, "notes.txt.gz")
    with gzip.open(archive, "wb") as fh:
        fh.write(plain)
    target = os.path.join(work, "out")
    run = run_extract(archive, target)
    case.eq(run.returncode, 0, ".gz 退出码")
    case.eq(run.status(), "ok", ".gz DONE.status")
    case.eq(run.done.get("files") if run.done else None, 1, ".gz 文件计数")
    dest = os.path.join(target, "notes.txt")
    case.check(os.path.isfile(dest), ".gz 应解压成 <target>/<去掉扩展名的文件名>")
    case.eq(read_bytes(dest), plain, ".gz 内容一致")
    case.check(not os.path.lexists(os.path.join(target, "notes.txt.gz")), "不应保留 .gz 后缀名")


def test_04_zip_traversal(case, work):
    archive = os.path.join(work, "traversal.zip")
    write_zip(archive, [("safe.txt", "safe\n"), ("../escape.txt", "PWNED\n")])
    target = os.path.join(work, "out", "target")
    run = run_extract(archive, target)
    case.check(run.returncode != 0, "../ 成员必须失败（实际退出码 " + str(run.returncode) + "）")
    case.eq(run.status(), "error", "../ 成员 DONE.status 应为 error")
    case.check("不安全" in run.message(), "../ 报错信息应说明不安全成员名，实际：" + run.message())
    case.check(".." in run.message(), "../ 报错信息应包含 .. 组件，实际：" + run.message())
    case.check(not os.path.lexists(os.path.join(work, "out", "escape.txt")), "target 的父目录不应出现 escape.txt")
    case.check(not os.path.lexists(os.path.join(work, "escape.txt")), "work 目录不应出现 escape.txt")
    case.check(not os.path.lexists(os.path.join(target, "escape.txt")), "target 里不应出现 escape.txt")
    case.check(not os.path.lexists(os.path.join(target, "safe.txt")), "已写出的 safe.txt 应被回滚删除")
    case.check("回滚" in run.message(), "报错信息应说明回滚，实际：" + run.message())


def test_05_zip_absolute_member(case, work):
    if os.path.lexists(TMP_ESCAPE):
        os.unlink(TMP_ESCAPE)
    archive = os.path.join(work, "absolute.zip")
    write_zip(archive, [("/tmp/xingxun-escape.txt", "PWNED\n")])
    target = os.path.join(work, "out")
    run = run_extract(archive, target)
    case.check(run.returncode != 0, "绝对路径成员必须失败（实际退出码 " + str(run.returncode) + "）")
    case.eq(run.status(), "error", "绝对路径成员 DONE.status 应为 error")
    case.check("不安全" in run.message() or "绝对路径" in run.message(), "报错信息应说明绝对路径成员，实际：" + run.message())
    case.check(not os.path.lexists(TMP_ESCAPE), "/tmp/xingxun-escape.txt 不应被创建")
    case.check(not os.path.lexists(os.path.join(target, "tmp")), "不应在 target 下模拟出 tmp 目录")


def test_06_tar_special_members_skipped(case, work):
    archive = os.path.join(work, "special.tar")
    write_tar(
        archive,
        [
            ("dir", "pkgdir"),
            ("file", "pkgdir/real.txt", "real content\n"),
            ("sym", "pkgdir/link-to-passwd", "/etc/passwd"),
            ("sym", "pkgdir/link-up", "../outside.txt"),
            ("hard", "pkgdir/hardlink.txt", "pkgdir/real.txt"),
            ("fifo", "pkgdir/fifo"),
            ("chr", "pkgdir/chardev"),
        ],
    )
    target = os.path.join(work, "out")
    run = run_extract(archive, target)
    case.eq(run.returncode, 0, "含特殊成员的 tar 应成功（这些成员只跳过）")
    case.eq(run.status(), "ok", "特殊成员用例 DONE.status")
    case.eq(run.done.get("skipped") if run.done else None, 5, "skipped 应为 5（2 软链 + 1 硬链 + 1 FIFO + 1 字符设备）")
    case.eq(run.done.get("files") if run.done else None, 1, "只应写出真实常规文件")
    for name in ("link-to-passwd", "link-up", "hardlink.txt", "fifo", "chardev"):
        path = os.path.join(target, "pkgdir", name)
        case.check(not os.path.lexists(path), "特殊成员绝不应被创建：" + name)
    case.eq(read_bytes(os.path.join(target, "pkgdir", "real.txt")).decode("utf-8"), "real content\n", "常规文件内容一致")
    case.check(not os.path.lexists(os.path.join(work, "outside.txt")), "软链接指向的 ../outside.txt 不应被创建")
    with open("/etc/passwd", "rb") as fh:
        case.check(len(fh.read()) > 0, "/etc/passwd 应保持可读（没有被误写）")


def test_07_existing_file_overwrite(case, work):
    archive = os.path.join(work, "replace.zip")
    write_zip(archive, [("sub/a.txt", "NEW-CONTENT"), ("sub/b.txt", "B-CONTENT")])
    target = os.path.join(work, "out")
    os.makedirs(os.path.join(target, "sub"))
    existing = os.path.join(target, "sub", "a.txt")
    write_bytes(existing, b"OLD-CONTENT")
    run1 = run_extract(archive, target)
    case.check(run1.returncode != 0, "无 --overwrite 时必须失败（实际退出码 " + str(run1.returncode) + "）")
    case.eq(run1.status(), "error", "无 --overwrite 时 DONE.status 应为 error")
    case.check("已存在" in run1.message(), "报错信息应说明目标文件已存在，实际：" + run1.message())
    case.eq(read_bytes(existing), b"OLD-CONTENT", "失败后原文件内容必须不变")
    case.check(not os.path.lexists(os.path.join(target, "sub", "b.txt")), "失败时应回滚本次写出的 b.txt")
    run2 = run_extract(archive, target, ["--overwrite"])
    case.eq(run2.returncode, 0, "--overwrite 应成功")
    case.eq(run2.status(), "ok", "--overwrite DONE.status")
    case.eq(read_bytes(existing), b"NEW-CONTENT", "--overwrite 后内容应被替换")
    case.eq(read_bytes(os.path.join(target, "sub", "b.txt")), b"B-CONTENT", "--overwrite 后新文件应写出")


def test_08_max_bytes_rollback(case, work):
    archive = os.path.join(work, "bomb.zip")
    write_zip(archive, [("big.txt", "A" * 200), ("sub/", None), ("sub/big2.txt", "B" * 200)])
    target = os.path.join(work, "out", "target")
    run = run_extract(archive, target, ["--max-bytes", "10"])
    case.check(run.returncode != 0, "--max-bytes 超限必须失败（实际退出码 " + str(run.returncode) + "）")
    case.eq(run.status(), "error", "--max-bytes 超限 DONE.status")
    case.check("上限" in run.message(), "报错信息应说明上限，实际：" + run.message())
    case.check("10" in run.message(), "报错信息应包含上限值 10，实际：" + run.message())
    case.check(not os.path.lexists(os.path.join(target, "big.txt")), "超限后 big.txt 必须被回滚删除")
    case.check(not os.path.lexists(os.path.join(target, "sub", "big2.txt")), "超限后 big2.txt 必须被回滚删除")
    case.check(os.path.isdir(target), "目标目录本身应保留")
    ok_run = run_extract(archive, target, ["--max-bytes", "100000"])
    case.eq(ok_run.returncode, 0, "上限放宽后应成功")
    case.eq(read_bytes(os.path.join(target, "big.txt")), b"A" * 200, "上限放宽后内容正确")
    case.eq(ok_run.done.get("bytes") if ok_run.done else None, 400, "bytes 计数应为 400")


def test_09_unsupported_format(case, work):
    for ext in (".rar", ".7z"):
        archive = os.path.join(work, "sample" + ext)
        write_bytes(archive, b"this is not a real archive")
        target = os.path.join(work, "out" + ext.replace(".", "_"))
        run = run_extract(archive, target)
        case.check(run.returncode != 0, ext + " 必须失败")
        case.eq(run.status(), "error", ext + " DONE.status 应为 error")
        case.check("不支持" in run.message(), ext + " 报错信息应含不支持，实际：" + run.message())
        case.check(ext in run.message(), ext + " 报错信息应含扩展名，实际：" + run.message())
        case.check("不支持" in run.stdout, ext + " 中文应原样输出（ensure_ascii=False）")
        payload = run.lines[-1][len(DONE_TAG):].strip()
        case.check(bool(DONE_ERR_RE.match(payload)), ext + " 失败 DONE 行应严格符合文档格式：" + repr(run.lines[-1]))
        case.check(not os.path.isdir(target), ext + " 不应创建目标目录（未开始解压）")


def test_10_stdout_protocol(case, work):
    archive = os.path.join(work, "proto.zip")
    write_zip(archive, [("a.txt", "A"), ("d/", None), ("d/b.txt", "B" * 5000)])
    target = os.path.join(work, "out")
    run = run_extract(archive, target)
    case.eq(run.parse_errors, [], "所有 stdout 行都应是合法 JSON 协议行")
    case.eq(run.done_count, 1, "DONE 行必须唯一")
    case.check(len(run.lines) >= 2, "应至少有进度行与 DONE 行")
    case.check(run.lines[-1].startswith(DONE_TAG), "最后一行必须是 DONE 行")
    case.check(len(run.progress) >= 1, "应至少有一行 @@XINGXUN-EXTRACT@@ 进度行")
    for raw_line in run.lines:
        if raw_line.startswith(PROGRESS_TAG):
            payload = raw_line[len(PROGRESS_TAG):].strip()
            case.check(bool(PROGRESS_RE.match(payload)), "进度行应严格符合文档格式：" + repr(raw_line))
        elif raw_line.startswith(DONE_TAG):
            payload = raw_line[len(DONE_TAG):].strip()
            case.check(bool(DONE_OK_RE.match(payload)), "成功 DONE 行应严格符合文档格式：" + repr(raw_line))
    for item in run.progress:
        case.check(item.get("phase") == "running", "进度行 phase 应为 running")
        case.check(isinstance(item.get("files"), int), "进度行 files 应为整数")
        case.check(isinstance(item.get("bytes"), int), "进度行 bytes 应为整数")
        case.eq(sorted(item.keys()), ["bytes", "files", "phase"], "进度行字段集合")
    done = run.done or {}
    case.eq(done.get("status"), "ok", "DONE.status")
    case.eq(sorted(done.keys()), ["bytes", "dirs", "files", "skipped", "status", "target"], "DONE 行字段集合")
    case.check(isinstance(done.get("bytes"), int), "DONE.bytes 应为整数")
    case.eq(done.get("files"), 2, "DONE.files")
    case.eq(done.get("bytes"), 5001, "DONE.bytes 应等于写出总字节")
    case.check(run.stderr.strip() == "", "stderr 应为空（关键信息只走 stdout），实际：" + repr(run.stderr[:200]))
    case.check("Traceback" not in run.stdout, "stdout 不应出现 Traceback")


# ---------------- 追加用例：边界与实现细节 ----------------


def test_11_other_tar_formats(case, work):
    content = "其他压缩格式内容\n"
    entries = [("dir", "x"), ("file", "x/f.txt", content)]
    suffixes = [".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".tar"]
    for suffix in suffixes:
        archive = os.path.join(work, "pack" + suffix)
        write_tar(archive, entries)
        target = os.path.join(work, "out" + suffix.replace(".", "_"))
        run = run_extract(archive, target)
        case.eq(run.returncode, 0, suffix + " 退出码")
        case.eq(run.status(), "ok", suffix + " DONE.status")
        case.eq(read_bytes(os.path.join(target, "x", "f.txt")).decode("utf-8"), content, suffix + " 内容一致")


def test_12_single_stream_formats(case, work):
    plain = "流式解压内容\n".encode("utf-8")
    cases = [
        (".bz2", bz2.open),
        (".xz", lzma.open),
        (".gz", gzip.open),
    ]
    for suffix, opener in cases:
        archive = os.path.join(work, "plain.bin" + suffix)
        with opener(archive, "wb") as fh:
            fh.write(plain)
        target = os.path.join(work, "stream" + suffix.replace(".", "_"))
        run = run_extract(archive, target)
        case.eq(run.returncode, 0, suffix + " 退出码")
        case.eq(run.status(), "ok", suffix + " DONE.status")
        dest = os.path.join(target, "plain.bin")
        case.check(os.path.isfile(dest), suffix + " 应解压成 plain.bin")
        case.eq(read_bytes(dest), plain, suffix + " 内容一致")
        case.eq(modes(dest), 0o644, suffix + " 单文件流权限 0644")


def test_13_zip_backslash_and_dot_names(case, work):
    archive = os.path.join(work, "windows.zip")
    write_zip(archive, [("win\\dir\\file.txt", "win content\n"), ("./dotted/./x.txt", "dot content\n")])
    target = os.path.join(work, "out")
    run = run_extract(archive, target)
    case.eq(run.returncode, 0, "反斜杠成员名应成功")
    case.eq(run.status(), "ok", "反斜杠成员名 DONE.status")
    win = os.path.join(target, "win", "dir", "file.txt")
    case.check(os.path.isfile(win), "zip 反斜杠应按 / 处理")
    case.check(not os.path.lexists(os.path.join(target, "win\\dir\\file.txt")), "不应创建带反斜杠的字面文件名")
    case.eq(read_bytes(win).decode("utf-8"), "win content\n", "反斜杠成员内容一致")
    dotted = os.path.join(target, "dotted", "x.txt")
    case.check(os.path.isfile(dotted), "./ 组件应被规范化")
    case.eq(read_bytes(dotted).decode("utf-8"), "dot content\n", "./ 成员内容一致")


def test_14_usage_errors(case, work):
    archive = os.path.join(work, "any.zip")
    write_zip(archive, [("a.txt", "A")])
    cases = [
        ([], "无参数"),
        ([archive], "只有归档路径"),
        ([archive, os.path.join(work, "t1")], "缺少归档文件"),
        ([archive, os.path.join(work, "t2"), "--max-bytes", "abc"], "非法上限值"),
        ([archive, os.path.join(work, "t3"), "--max-bytes", "0"], "上限为 0"),
        ([archive, os.path.join(work, "t4"), "--foo"], "未知参数"),
        ([archive, os.path.join(work, "t5"), "--max-bytes"], "缺少上限值"),
    ]
    for argv, label in cases:
        if label == "缺少归档文件":
            cmd = [PYTHON, "-I", SCRIPT, os.path.join(work, "not-exist.zip"), argv[1]]
        else:
            cmd = [PYTHON, "-I", SCRIPT] + argv
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
        run = Run(proc.returncode, proc.stdout.decode("utf-8", "replace"), proc.stderr.decode("utf-8", "replace"), cmd)
        case.eq(run.returncode, 2, label + " 退出码应为 2")
        case.eq(run.status(), "error", label + " DONE.status 应为 error")
        case.check(run.done_count == 1, label + " 应输出唯一 DONE 行")
        case.check(run.lines[-1].startswith(DONE_TAG), label + " DONE 行应是最后一行")
        if label == "缺少归档文件":
            case.check("不存在" in run.message(), label + " 报错信息应说明归档不存在，实际：" + run.message())
        else:
            case.check(len(run.message()) > 0, label + " 应给出错误说明")


def test_15_permissions_and_no_setuid(case, work):
    zip_archive = os.path.join(work, "modes.zip")
    write_zip(
        zip_archive,
        [
            ("dir777/", None, 0o40777),
            ("dir777/setuid.sh", "echo hi\n", 0o104755),
            ("dir777/exec.bin", "x", 0o100755),
            ("dir777/plain.txt", "y", 0o100644),
        ],
    )
    target = os.path.join(work, "out")
    run = run_extract(zip_archive, target)
    case.eq(run.returncode, 0, "权限用例（zip）退出码")
    case.eq(modes(os.path.join(target, "dir777")), 0o755, "目录权限强制 0755")
    case.eq(modes(os.path.join(target, "dir777", "setuid.sh")), 0o644, "setuid 位必须被去掉（0o4755 -> 0o644）")
    case.eq(modes(os.path.join(target, "dir777", "exec.bin")), 0o644, "0o755 成员 -> 0o644（掩码 0o666）")
    case.eq(modes(os.path.join(target, "dir777", "plain.txt")), 0o644, "0o644 成员保持 0o644")
    tar_archive = os.path.join(work, "modes.tar")
    write_tar(tar_archive, [("dir", "tdir"), ("file", "tdir/setuid.sh", "echo hi\n")])
    # 手工追加一个 0o4755 的常规成员（write_tar 固定 0o644）。
    tf = tarfile.open(tar_archive, "a")
    info = tarfile.TarInfo("tdir/setgid.bin")
    raw = b"z"
    info.size = len(raw)
    info.mode = 0o2755
    tf.addfile(info, io.BytesIO(raw))
    tf.close()
    target2 = os.path.join(work, "out2")
    run2 = run_extract(tar_archive, target2)
    case.eq(run2.returncode, 0, "权限用例（tar）退出码")
    case.eq(modes(os.path.join(target2, "tdir", "setgid.bin")), 0o644, "setgid 位必须被去掉（0o2755 -> 0o644）")
    case.check(modes(os.path.join(target2, "tdir", "setgid.bin")) & 0o7000 == 0, "不应残留任何 setuid/setgid/sticky 位")


def test_16_empty_archive_and_symlink_escape(case, work):
    empty_zip = os.path.join(work, "empty.zip")
    write_zip(empty_zip, [])
    target = os.path.join(work, "out")
    run = run_extract(empty_zip, target)
    case.eq(run.returncode, 0, "空 zip 应成功")
    case.eq(run.done.get("files") if run.done else None, 0, "空 zip 文件计数为 0")
    case.check(os.path.isdir(target), "空 zip 也应创建目标目录")

    # 已存在的软链接目录指向 target 之外：父目录 realpath 校验必须拦住。
    outside = os.path.join(work, "outside")
    os.makedirs(outside)
    target2 = os.path.join(work, "out2")
    os.makedirs(target2)
    os.symlink(outside, os.path.join(target2, "linkdir"))
    archive = os.path.join(work, "escape2.zip")
    write_zip(archive, [("linkdir/pwned.txt", "PWNED\n")])
    run2 = run_extract(archive, target2)
    case.check(run2.returncode != 0, "通过已存在软链接逃逸必须失败（实际退出码 " + str(run2.returncode) + "）")
    case.eq(run2.status(), "error", "软链接逃逸 DONE.status 应为 error")
    case.check("越界" in run2.message() or "逃逸" in run2.message(), "报错信息应说明越界，实际：" + run2.message())
    case.check(not os.path.lexists(os.path.join(outside, "pwned.txt")), "target 之外绝不应出现文件")
    case.check(os.path.islink(os.path.join(target2, "linkdir")), "已存在的软链接本身不应被删除")


def test_17_stdin_invocation(case, work):
    archive = os.path.join(work, "stdin.zip")
    content = "通过 stdin 执行的脚本\n"
    write_zip(archive, [("d/", None), ("d/s.txt", content)])
    target = os.path.join(work, "out")
    run = run_extract(archive, target, via_stdin=True)
    case.eq(run.returncode, 0, "python3 -I - 方式退出码")
    case.eq(run.status(), "ok", "stdin 方式 DONE.status")
    case.eq(read_bytes(os.path.join(target, "d", "s.txt")).decode("utf-8"), content, "stdin 方式内容一致")
    case.check(run.lines[-1].startswith(DONE_TAG), "stdin 方式最后一行应是 DONE")


def test_18_member_relpath_unit(case, work):
    spec = importlib.util.spec_from_file_location("xingxun_extract_archive", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    def rejects(raw, convert):
        try:
            rel, skip = module.member_relpath(raw, convert)
        except module.ArchiveError:
            return True
        return False

    def relpath(raw, convert):
        return module.member_relpath(raw, convert)[0]

    case.check(rejects("a/../../b.txt", True), ".. 组件应被拒绝")
    case.check(rejects("..", True), "裸 .. 应被拒绝")
    case.check(rejects("/etc/passwd", True), "绝对路径应被拒绝")
    case.check(rejects("/tmp/x", False), "tar 绝对路径应被拒绝")
    case.check(rejects("C:\\Windows\\evil", True), "盘符路径应被拒绝")
    case.check(rejects("C:/Windows/evil", True), "盘符路径（正斜杠）应被拒绝")
    case.check(rejects("a\x00b.txt", True), "含 NUL 的成员名应被拒绝")
    case.check(rejects("a\x00b.txt", False), "tar 含 NUL 的成员名应被拒绝")
    case.check(rejects("\\\\server\\share\\x", True), "UNC 路径应被拒绝")
    case.check(relpath("", True) is None, "空成员名应跳过")
    case.check(relpath("./", True) is None, "目录项 ./ 应跳过")
    case.eq(relpath("win\\dir\\file.txt", True), "win/dir/file.txt", "zip 反斜杠转 /")
    case.eq(relpath("keep\\name.txt", False), "keep\\name.txt", "tar 不做反斜杠转换")
    case.eq(relpath("./dotted/./x.txt", True), "dotted/x.txt", "./ 与重复 / 规范化")
    case.eq(module.file_mode(0o4755), 0o644, "file_mode 去掉 setuid 并加 0o600")
    case.eq(module.file_mode(0o777), 0o666, "file_mode 掩码 0o666")
    case.eq(module.file_mode(0), 0o600, "file_mode 无模式信息时最小 0o600")
    case.check(module.file_mode(0o777) & 0o7000 == 0, "file_mode 不应保留特殊位")


TESTS = [
    test_01_zip_normal,
    test_02_tar_gz_and_tgz,
    test_03_single_gz,
    test_04_zip_traversal,
    test_05_zip_absolute_member,
    test_06_tar_special_members_skipped,
    test_07_existing_file_overwrite,
    test_08_max_bytes_rollback,
    test_09_unsupported_format,
    test_10_stdout_protocol,
    test_11_other_tar_formats,
    test_12_single_stream_formats,
    test_13_zip_backslash_and_dot_names,
    test_14_usage_errors,
    test_15_permissions_and_no_setuid,
    test_16_empty_archive_and_symlink_escape,
    test_17_stdin_invocation,
    test_18_member_relpath_unit,
]


def main():
    print("被测脚本：" + SCRIPT)
    print("被测解释器：" + PYTHON + "（" + sys.version.split()[0] + "）")
    if not os.path.isfile(SCRIPT):
        print("找不到被测脚本：" + SCRIPT)
        return 1
    root = tempfile.mkdtemp(prefix="xingxun-selftest-")
    print("临时工作目录：" + root)
    print("")
    results = []
    try:
        for fn in TESTS:
            case = Case(fn.__name__)
            work = os.path.join(root, fn.__name__)
            os.makedirs(work)
            try:
                fn(case, work)
            except Exception as exc:
                case.failures.append("用例抛出异常：" + type(exc).__name__ + ": " + str(exc))
                traceback.print_exc()
            results.append(case)
            if case.failures:
                print("[FAIL] " + case.name + "（检查 " + str(case.checks) + " 项，失败 " + str(len(case.failures)) + " 项）")
                for item in case.failures:
                    print("        - " + item)
            else:
                print("[PASS] " + case.name + "（检查 " + str(case.checks) + " 项）")
    finally:
        if os.path.lexists(TMP_ESCAPE):
            os.unlink(TMP_ESCAPE)
        shutil.rmtree(root, ignore_errors=True)

    failed = [c for c in results if c.failures]
    total_checks = sum(c.checks for c in results)
    print("")
    print("合计：用例 " + str(len(results)) + " 个，检查 " + str(total_checks) + " 项，失败 " + str(len(failed)) + " 个")
    if failed:
        for case in failed:
            for item in case.failures:
                print("差异：" + case.name + " -> " + item)
        print("结果：失败")
        return 1
    print("结果：全部通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
