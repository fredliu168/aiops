#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# 星巡 AI 智能运维 - 服务端归档解压脚本（仅标准库，兼容 Python 3.8+）
#
# 用法（在目标 Linux 主机上执行；客户端可把本文件内容通过 stdin 传入）：
#   python3 -I extract_archive.py <archive_path> <target_dir> [--overwrite] [--max-bytes N]
#   python3 -I - <archive_path> <target_dir> [--overwrite] [--max-bytes N]
#
# stdout 协议（客户端逐行解析；进度行最多每 0.5 秒一行并立即 flush）：
#   @@XINGXUN-EXTRACT@@ {"phase":"running","files":3,"bytes":12345}
#   @@XINGXUN-EXTRACT-DONE@@ {"status":"ok","files":12,"bytes":34567,"skipped":2,"dirs":4,"target":"/data/backup"}
#   @@XINGXUN-EXTRACT-DONE@@ {"status":"error","message":"目标文件已存在：a/b.txt"}
#
# 退出码：0 成功；1 解压/格式失败；2 参数非法或归档不存在。
# 关键信息只走 stdout 日志；异常信息放进 DONE 行的 message，不依赖 stderr。

import bz2
import gzip
import json
import lzma
import os
import re
import stat
import sys
import tarfile
import tempfile
import time
import zipfile

PROGRESS_TAG = "@@XINGXUN-EXTRACT@@"
DONE_TAG = "@@XINGXUN-EXTRACT-DONE@@"

PROGRESS_INTERVAL = 0.5
CHUNK_SIZE = 65536
DEFAULT_MAX_BYTES = 68719476736

EXIT_OK = 0
EXIT_FAILURE = 1
EXIT_USAGE = 2

DIR_MODE = 0o755
FILE_DEFAULT_MODE = 0o644
FILE_MODE_MASK = 0o666
MODE_MIN = 0o600
TMP_PREFIX = ".xingxun-extract-tmp-"

TAR_SUFFIXES = (".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz2", ".txz", ".tar")
STREAM_SUFFIXES = (".gz", ".bz2", ".xz")
UNSUPPORTED_HINT = ".zip / .tar.gz / .tgz / .tar.bz2 / .tar.xz / .gz"

_DRIVE_RE = re.compile(r"^[A-Za-z]:")


class ArchiveError(Exception):
    # 可预期的业务错误：message 会原样写进 DONE 行。
    pass


class UsageError(Exception):
    # 参数非法：退出码 2。
    pass


def display_name(name):
    # 把成员名整理成单行、可读、长度可控的展示文本。
    if name is None:
        return "<None>"
    text = str(name).replace("\x00", "<NUL>").replace("\r", " ").replace("\n", " ")
    if len(text) > 120:
        text = text[:120] + "..."
    return text


def member_relpath(raw_name, convert_backslash):
    # 安全校验成员名。返回 (相对路径, 跳过原因)。
    # 相对路径为 None 表示该成员跳过；不安全成员直接抛 ArchiveError（不静默跳过）。
    if raw_name is None:
        return None, "成员名为空"
    if "\x00" in raw_name:
        raise ArchiveError("不安全的成员名（含 NUL 字符），已中止：" + display_name(raw_name))
    name = raw_name
    if convert_backslash:
        # zip 成员名里的反斜杠按 / 处理（Windows 打的包）；tar 不做这个转换。
        name = name.replace("\\", "/")
    if name.strip() == "":
        return None, "成员名为空"
    if name.startswith("/") or name.startswith("\\\\"):
        raise ArchiveError("不安全的成员名（绝对路径），已中止：" + display_name(raw_name))
    if _DRIVE_RE.match(name):
        raise ArchiveError("不安全的成员名（盘符路径），已中止：" + display_name(raw_name))
    parts = []
    for part in name.split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            raise ArchiveError("不安全的成员名（包含 .. 路径组件），已中止：" + display_name(raw_name))
        parts.append(part)
    if not parts:
        return None, "成员名为空"
    return "/".join(parts), None


def file_mode(member_mode):
    # 文件权限 = member_mode & 0o777 & 0o666，再 OR 0o600；
    # 因此不会保留 setuid/setgid/sticky 位，也不会有组/其他人可写位。
    mode = 0 if member_mode is None else int(member_mode)
    return (mode & 0o777 & FILE_MODE_MASK) | MODE_MIN


class Reporter(object):
    # stdout 协议输出器：进度行限流，DONE 行保证只输出一次且为最后一行。
    def __init__(self):
        self.files = 0
        self.bytes = 0
        self.skipped = 0
        self.dirs = 0
        self.last_progress = None
        self.done_emitted = False

    def write_line(self, line):
        sys.stdout.write(line + "\n")
        try:
            sys.stdout.flush()
        except Exception:
            pass

    def progress(self, force=False, phase="running"):
        if self.done_emitted:
            return
        now = time.monotonic()
        if not force and self.last_progress is not None:
            if now - self.last_progress < PROGRESS_INTERVAL:
                return
        self.last_progress = now
        payload = json.dumps(
            {"phase": phase, "files": self.files, "bytes": self.bytes},
            ensure_ascii=False,
            separators=(",", ":"),
        )
        self.write_line(PROGRESS_TAG + " " + payload)

    def success(self, target):
        if self.done_emitted:
            return
        self.done_emitted = True
        payload = json.dumps(
            {
                "status": "ok",
                "files": self.files,
                "bytes": self.bytes,
                "skipped": self.skipped,
                "dirs": self.dirs,
                "target": target,
            },
            ensure_ascii=False,
            separators=(",", ":"),
        )
        self.write_line(DONE_TAG + " " + payload)

    def failure(self, message):
        if self.done_emitted:
            return
        self.done_emitted = True
        payload = json.dumps(
            {"status": "error", "message": message},
            ensure_ascii=False,
            separators=(",", ":"),
        )
        self.write_line(DONE_TAG + " " + payload)


class Extractor(object):
    def __init__(self, target_dir, overwrite, max_bytes, reporter):
        self.target = os.path.abspath(target_dir)
        self.target_real = os.path.realpath(self.target)
        self.overwrite = overwrite
        self.max_bytes = max_bytes
        self.reporter = reporter
        self.created_files = set()
        self.created_dirs = []
        self.temp_files = []

    # ---------- 目录与路径 ----------

    def display(self, path):
        try:
            rel = os.path.relpath(path, self.target_real)
        except ValueError:
            rel = path
        return display_name(rel)

    def ensure_target(self):
        if os.path.lexists(self.target) and not os.path.isdir(self.target):
            raise ArchiveError("目标路径已存在且不是目录：" + self.target)
        missing = []
        cur = self.target
        while not os.path.isdir(cur):
            missing.append(cur)
            parent = os.path.dirname(cur)
            if parent == cur or parent == "":
                break
            cur = parent
        # 目标目录自身与其外部父目录不记录进回滚集合，失败时保留。
        for path in reversed(missing):
            try:
                os.mkdir(path, DIR_MODE)
            except FileExistsError:
                if not os.path.isdir(path):
                    raise ArchiveError("无法创建目标目录，路径被同名文件占用：" + path)
                continue
            except OSError as exc:
                raise ArchiveError("无法创建目标目录：" + path + "（" + str(exc) + "）")
            # 显式 chmod，不受 umask 影响。
            try:
                os.chmod(path, DIR_MODE)
            except OSError:
                pass
        if not os.path.isdir(self.target):
            raise ArchiveError("无法创建目标目录：" + self.target)

    def _mkdirs_record(self, path):
        missing = []
        cur = path
        while not os.path.isdir(cur):
            missing.append(cur)
            parent = os.path.dirname(cur)
            if parent == cur or parent == "":
                break
            cur = parent
        for created in reversed(missing):
            try:
                os.mkdir(created, DIR_MODE)
            except FileExistsError:
                if not os.path.isdir(created):
                    raise ArchiveError("目标路径被同名文件占用：" + self.display(created))
                continue
            except OSError as exc:
                raise ArchiveError("无法创建目录：" + self.display(created) + "（" + str(exc) + "）")
            try:
                os.chmod(created, DIR_MODE)
            except OSError:
                pass
            self.created_dirs.append(created)
            self.reporter.dirs += 1

    def make_dirs(self, path):
        # 先创建父目录，再用 realpath 校验它仍落在 target 的 realpath 之内，
        # 防止通过目标目录里已存在的符号链接逃逸。返回该目录的 realpath。
        self._mkdirs_record(path)
        real = os.path.realpath(path)
        root = self.target_real
        if not (real == root or real.startswith(root.rstrip(os.sep) + os.sep)):
            raise ArchiveError("目标路径越界（疑似通过已存在的符号链接逃逸）：" + self.display(path))
        return real

    def dest_path(self, rel_path):
        return os.path.join(self.target_real, *rel_path.split("/"))

    # ---------- 写入 ----------

    def make_temp(self, directory):
        fd, path = tempfile.mkstemp(prefix=TMP_PREFIX, dir=directory)
        os.close(fd)
        return path

    def remove_path(self, path):
        try:
            if os.path.lexists(path):
                os.unlink(path)
                return True
        except OSError:
            return False
        return False

    def write_stream(self, rel_path, member_mode, read_chunk):
        # 文件写入：临时文件 + os.replace，保证不会留下半截文件。
        dest = self.dest_path(rel_path)
        parent_real = self.make_dirs(os.path.dirname(dest))
        final_path = os.path.join(parent_real, os.path.basename(dest))
        if os.path.lexists(final_path):
            if not self.overwrite:
                raise ArchiveError("目标文件已存在：" + rel_path)
            if os.path.isdir(final_path) and not os.path.islink(final_path):
                raise ArchiveError("目标已存在同名目录，无法写入文件：" + rel_path)
        tmp_path = self.make_temp(parent_real)
        self.created_files.add(tmp_path)
        self.temp_files.append(tmp_path)
        try:
            with open(tmp_path, "wb") as out:
                while True:
                    chunk = read_chunk()
                    if not chunk:
                        break
                    out.write(chunk)
                    self.reporter.bytes += len(chunk)
                    if self.reporter.bytes > self.max_bytes:
                        raise ArchiveError(
                            "解压写出字节数超过 --max-bytes 上限 "
                            + str(self.max_bytes)
                            + " 字节，已中止（防止压缩炸弹）"
                        )
                    self.reporter.progress()
            os.chmod(tmp_path, file_mode(member_mode))
            os.replace(tmp_path, final_path)
        except Exception:
            self.remove_path(tmp_path)
            self.created_files.discard(tmp_path)
            if tmp_path in self.temp_files:
                self.temp_files.remove(tmp_path)
            raise
        self.created_files.discard(tmp_path)
        if tmp_path in self.temp_files:
            self.temp_files.remove(tmp_path)
        self.created_files.add(final_path)
        self.reporter.files += 1
        return True

    def rollback(self):
        # 尽力删除本次创建的文件（含临时文件），并尝试移除本次创建的空目录。
        # 目标目录本身保留。
        removed = 0
        for path in list(self.temp_files):
            if self.remove_path(path):
                removed += 1
        self.temp_files = []
        for path in list(self.created_files):
            if self.remove_path(path):
                removed += 1
        self.created_files = set()
        for path in sorted(list(self.created_dirs), key=len, reverse=True):
            try:
                os.rmdir(path)
            except OSError:
                pass
        self.created_dirs = []
        return removed

    # ---------- zip ----------

    def extract_zip(self, path):
        try:
            zf = zipfile.ZipFile(path, "r")
        except Exception as exc:
            raise ArchiveError(
                "不是有效的 zip 归档：" + display_name(os.path.basename(path))
                + "（" + type(exc).__name__ + ": " + str(exc) + "）"
            )
        try:
            for info in zf.infolist():
                self.handle_zip_member(zf, info)
        finally:
            zf.close()

    def handle_zip_member(self, zf, info):
        rel_path, skip_reason = member_relpath(info.filename, True)
        if rel_path is None:
            self.reporter.skipped += 1
            self.reporter.progress()
            return
        mtype = (info.external_attr >> 16) & 0o170000
        if info.is_dir() or mtype == stat.S_IFDIR:
            self.make_dirs(self.dest_path(rel_path))
            self.reporter.progress()
            return
        if mtype != 0 and mtype != stat.S_IFREG:
            # 软链接/硬链接/块字符设备/FIFO/socket 一律跳过，绝不创建。
            self.reporter.skipped += 1
            self.reporter.progress()
            return
        member_mode = (info.external_attr >> 16) & 0o777
        try:
            with zf.open(info, "r") as src:
                self.write_stream(rel_path, member_mode, lambda: src.read(CHUNK_SIZE))
        except ArchiveError:
            raise
        except Exception as exc:
            raise ArchiveError(
                "读取 zip 成员失败：" + display_name(info.filename)
                + "（" + type(exc).__name__ + ": " + str(exc) + "）"
            )
        self.reporter.progress()

    # ---------- tar ----------

    def extract_tar(self, path, suffix):
        try:
            tf = tarfile.open(path, "r:*")
        except Exception as exc:
            raise ArchiveError(
                "无法打开 tar 归档：" + display_name(os.path.basename(path))
                + "（" + type(exc).__name__ + ": " + str(exc) + "）"
            )
        try:
            self.extract_from_tar(tf)
        finally:
            tf.close()

    def try_tar_open(self, path):
        # .gz/.bz2/.xz：先按 tar 试开，打不开再走单文件流解压。
        try:
            tf = tarfile.open(path, "r:*")
        except Exception:
            return None
        return tf

    def extract_from_tar(self, tf):
        for member in tf:
            self.handle_tar_member(tf, member)

    def handle_tar_member(self, tf, member):
        rel_path, skip_reason = member_relpath(member.name, False)
        if rel_path is None:
            self.reporter.skipped += 1
            self.reporter.progress()
            return
        if member.isdir():
            self.make_dirs(self.dest_path(rel_path))
            self.reporter.progress()
            return
        if member.isreg():
            mode_bits = 0 if member.mode is None else member.mode
            try:
                src = tf.extractfile(member)
            except Exception as exc:
                raise ArchiveError(
                    "读取 tar 成员失败：" + display_name(member.name)
                    + "（" + type(exc).__name__ + ": " + str(exc) + "）"
                )
            if src is None:
                self.reporter.skipped += 1
                self.reporter.progress()
                return
            try:
                with src:
                    self.write_stream(rel_path, mode_bits, lambda: src.read(CHUNK_SIZE))
            except ArchiveError:
                raise
            except Exception as exc:
                raise ArchiveError(
                    "读取 tar 成员失败：" + display_name(member.name)
                    + "（" + type(exc).__name__ + ": " + str(exc) + "）"
                )
            self.reporter.progress()
            return
        # 软链接、硬链接、块/字符设备、FIFO、socket、其它非常规类型：跳过并计数。
        self.reporter.skipped += 1
        self.reporter.progress()

    # ---------- 单文件压缩流 ----------

    def extract_stream(self, path, suffix):
        openers = {".gz": gzip.open, ".bz2": bz2.open, ".xz": lzma.open}
        opener = openers.get(suffix)
        if opener is None:
            raise ArchiveError("内部错误：未知压缩流后缀 " + suffix)
        base = os.path.basename(path)
        if suffix and base.lower().endswith(suffix):
            base = base[: -len(suffix)]
        if base.strip() == "":
            base = "uncompressed"
        src = None
        try:
            src = opener(path, "rb")
            self.write_stream(base, FILE_DEFAULT_MODE, lambda: src.read(CHUNK_SIZE))
        except ArchiveError:
            raise
        except Exception as exc:
            raise ArchiveError(
                "解压单文件压缩流失败：" + display_name(os.path.basename(path))
                + "（" + type(exc).__name__ + ": " + str(exc) + "）"
            )
        finally:
            if src is not None:
                try:
                    src.close()
                except Exception:
                    pass

    # ---------- 入口 ----------

    def run(self, archive_path, kind, suffix):
        self.ensure_target()
        if kind == "zip":
            self.extract_zip(archive_path)
        elif kind == "tar":
            self.extract_tar(archive_path, suffix)
        elif kind == "stream":
            tf = self.try_tar_open(archive_path)
            if tf is None:
                self.extract_stream(archive_path, suffix)
            else:
                try:
                    self.extract_from_tar(tf)
                finally:
                    tf.close()
        else:
            raise ArchiveError("内部错误：未知归档类型 " + str(kind))


def detect_kind(path):
    # 返回 (类型, 后缀)。类型：zip / tar / stream / unsupported。
    name = os.path.basename(path).lower()
    for suffix in TAR_SUFFIXES:
        if name.endswith(suffix):
            return "tar", suffix
    if name.endswith(".zip"):
        return "zip", ".zip"
    for suffix in STREAM_SUFFIXES:
        if name.endswith(suffix):
            return "stream", suffix
    ext = os.path.splitext(name)[1]
    if ext == "":
        ext = "(无扩展名)"
    return "unsupported", ext


def parse_max_bytes(text):
    try:
        value = int(text, 10)
    except (TypeError, ValueError):
        raise UsageError("--max-bytes 必须是十进制正整数，收到：" + display_name(text))
    if value <= 0:
        raise UsageError("--max-bytes 必须大于 0，收到：" + display_name(text))
    return value


def parse_args(argv):
    positional = []
    overwrite = False
    max_bytes = DEFAULT_MAX_BYTES
    index = 0
    while index < len(argv):
        arg = argv[index]
        if arg == "--overwrite":
            overwrite = True
            index += 1
        elif arg == "--max-bytes":
            if index + 1 >= len(argv):
                raise UsageError("--max-bytes 缺少参数值")
            max_bytes = parse_max_bytes(argv[index + 1])
            index += 2
        elif arg.startswith("--max-bytes="):
            max_bytes = parse_max_bytes(arg[len("--max-bytes="):])
            index += 1
        elif arg.startswith("-") and arg != "-":
            raise UsageError("未知参数：" + display_name(arg))
        else:
            positional.append(arg)
            index += 1
    if len(positional) != 2:
        raise UsageError(
            "参数数量不正确，需要：extract_archive.py <archive_path> <target_dir> "
            "[--overwrite] [--max-bytes N]（收到 " + str(len(positional)) + " 个位置参数）"
        )
    return positional[0], positional[1], overwrite, max_bytes


def main(argv):
    reporter = Reporter()
    # 起始进度行：让客户端立刻看到任务已开始（后续进度行仍按 0.5 秒限流）。
    reporter.progress(force=True)

    try:
        archive_path, target_dir, overwrite, max_bytes = parse_args(argv)
    except UsageError as exc:
        reporter.failure("参数错误：" + str(exc))
        return EXIT_USAGE

    archive_path = os.path.abspath(archive_path)
    target_dir = os.path.abspath(target_dir)

    if not os.path.lexists(archive_path):
        reporter.failure("归档不存在：" + archive_path)
        return EXIT_USAGE
    if not os.path.isfile(archive_path):
        reporter.failure("归档路径不是普通文件：" + archive_path)
        return EXIT_USAGE

    kind, suffix = detect_kind(archive_path)
    if kind == "unsupported":
        reporter.failure("不支持的压缩格式：" + suffix + "，请用 " + UNSUPPORTED_HINT)
        return EXIT_FAILURE

    extractor = Extractor(target_dir, overwrite, max_bytes, reporter)
    try:
        extractor.run(archive_path, kind, suffix)
    except ArchiveError as exc:
        removed = extractor.rollback()
        message = str(exc)
        if removed > 0:
            message += "；已回滚删除本次创建的 " + str(removed) + " 个文件（目录可能保留）"
        else:
            message += "；本次没有需要回滚删除的文件"
        reporter.failure(message)
        return EXIT_FAILURE
    except Exception as exc:
        removed = extractor.rollback()
        message = "解压失败：" + type(exc).__name__ + ": " + display_name(str(exc))
        if removed > 0:
            message += "；已回滚删除本次创建的 " + str(removed) + " 个文件（目录可能保留）"
        else:
            message += "；本次没有需要回滚删除的文件"
        reporter.failure(message)
        return EXIT_FAILURE

    reporter.success(extractor.target)
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
