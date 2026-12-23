#!/usr/bin/env python3
"""LifeOS 版本号单一来源（Wave1 发布工具）。

单一来源：app/pubspec.yaml 的 `version: X.Y.Z+N`（语义版本 + build number）。
`--check`：校验下面所有受管位置与 pubspec 一致，不一致逐条列出并 exit 1。
`--set X.Y.Z [--build N]`：把所有受管位置同步改到新版本（build 默认 = 当前 N+1），写完再自检一次。

受管位置（相对仓库根）：
  app/pubspec.yaml                   version: X.Y.Z+N（唯一来源）
  app/lib/utils/app_version.dart     const String kAppVersion = 'X.Y.Z';
                                     const int kAppBuildNumber = N;
  app/test/decor_actions_test.dart   expect(kAppVersion, 'X.Y.Z');（不同步会让 flutter test 失败）
  server/src/app.ts                  version: 'X.Y.Z' 共 4 处（GET /healthz、/api/app/version、/、/api/admin/overview），
                                     另要求 changelog 字段仍在（changelog 正文不带版本号，--set 不改文案/build_date）
  deploy/package.py                  VERSION = 'X.Y.Z'（决定 release/<V>/、归档名与 upgrade-<V>/ 前缀）
  deploy/offline/install.sh          非注释行的全部 x.y.z 版本号（VERSION/ARCHIVE/UPGRADE_DIR、健康检查、pre-<v> 备份名、提示语）
  deploy/offline/rollback.sh         同上（VERSION/UPGRADE_DIR）
  deploy/offline/compose.patch.yml   非注释行的全部 x.y.z 版本号（upgrade-<v>/dist 挂载路径）

说明：
  - install.sh / rollback.sh 注释里的历史版本号（如“1.4.1~1.4.7 覆盖层”“upgrade-1.4.x”）不动；
    注释里与当前版本相同的 token 会跟着改。
  - --set 不碰 README.md、release/ 文档、server/src/app.ts 的 changelog/build_date —— 这些由发布人人工补。
  - --dry-run 配合 --set 只打印将改动的位置，不写盘。
  - --root <dir> 可对另一份仓库副本执行（自测用）。

退出码：0 一致/完成；1 不一致或文件缺失/结构无法识别；2 参数错误。
"""
from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

DEFAULT_ROOT = Path(__file__).resolve().parents[1]

SEMVER_FULL = re.compile(r'^\d+\.\d+\.\d+$')
# 完整 x.y.z token（前后不能紧贴数字或点，避免把 1.4.1.2 / 1.4.x 当成版本；
# 前面是冒号的也不匹配——那是 Docker 镜像 tag，如 install.sh 里的 `lifeos-api:0.1.0`，与 LifeOS 版本无关）
TOKEN = re.compile(r'(?<![\d.:])(\d+\.\d+\.\d+)(?![\d.])')


class VersionError(Exception):
    """文件缺失或结构无法识别。"""


@dataclass
class Hit:
    rel: str
    line: int
    value: str


class Target:
    """一个受管文件；scan 返回所有受管版本位置，rewrite 返回改写后的全文。"""

    rel: str
    min_hits: int = 1

    def read(self, root: Path) -> str:
        path = root / self.rel
        if not path.is_file():
            raise VersionError(f'文件不存在：{self.rel}')
        try:
            return path.read_bytes().decode('utf-8')
        except UnicodeDecodeError as exc:
            raise VersionError(f'{self.rel} 不是 UTF-8 文本：{exc}') from exc

    def write(self, root: Path, text: str) -> None:
        # 用 bytes 写回以保住原有换行（pubspec.yaml / app.ts 是 CRLF）
        (root / self.rel).write_bytes(text.encode('utf-8'))

    def scan(self, text: str) -> list[Hit]:  # pragma: no cover - 子类实现
        raise NotImplementedError

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:  # pragma: no cover
        raise NotImplementedError

    def _require(self, hits: list[Hit]) -> list[Hit]:
        if len(hits) < self.min_hits:
            raise VersionError(f'{self.rel} 只识别到 {len(hits)} 处版本位置（至少应 {self.min_hits} 处），文件结构可能已变化')
        return hits


@dataclass
class PubspecTarget(Target):
    rel: str = 'app/pubspec.yaml'
    min_hits: int = 1
    PAT = re.compile(r'(?m)^version:[ \t]*(\d+\.\d+\.\d+)\+(\d+)[ \t]*(\r?)$')

    def parse(self, text: str) -> tuple[str, int]:
        found = list(self.PAT.finditer(text))
        if len(found) != 1:
            raise VersionError(f'{self.rel} 中应恰有 1 行 `version: X.Y.Z+N`，实际 {len(found)} 行')
        return found[0].group(1), int(found[0].group(2))

    def scan(self, text: str) -> list[Hit]:
        version, _build = self.parse(text)
        line_no = text.count('\n', 0, self.PAT.search(text).start()) + 1
        return [Hit(self.rel, line_no, version)]

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:
        self.parse(text)  # 结构校验
        return self.PAT.sub(lambda m: f'version: {new_version}+{new_build}{m.group(3)}', text, count=1)


@dataclass
class RegexTarget(Target):
    """单处正则目标：第 2 组是版本号，改写时替换该组。"""

    rel: str = ''
    min_hits: int = 1
    pattern: str = ''

    def _compiled(self) -> re.Pattern[str]:
        return re.compile(self.pattern)

    def scan(self, text: str) -> list[Hit]:
        hits: list[Hit] = []
        for m in self._compiled().finditer(text):
            hits.append(Hit(self.rel, text.count('\n', 0, m.start(2)) + 1, m.group(2)))
        return self._require(hits)

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:
        pat = self._compiled()
        if len(list(pat.finditer(text))) != len(self.scan(text)):
            raise VersionError(f'{self.rel} 结构无法识别')
        return pat.sub(lambda m: m.group(1) + new_version + ''.join(m.group(i) or '' for i in range(3, pat.groups + 1)), text)


@dataclass
class BuildNumberTarget(Target):
    """App 内展示的构建号，必须与 pubspec 的 `version: X.Y.Z+N` 保持一致。"""

    rel: str = 'app/lib/utils/app_version.dart'
    min_hits: int = 1
    pattern: str = r'(?m)^(const int kAppBuildNumber = )(\d+)(;)'

    def _compiled(self) -> re.Pattern[str]:
        return re.compile(self.pattern)

    def scan(self, text: str) -> list[Hit]:
        hits: list[Hit] = []
        for m in self._compiled().finditer(text):
            hits.append(Hit(self.rel, text.count('\n', 0, m.start(2)) + 1, m.group(2)))
        return self._require(hits)

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:
        if len(list(self._compiled().finditer(text))) != len(self.scan(text)):
            raise VersionError(f'{self.rel} 的 kAppBuildNumber 结构无法识别')
        return self._compiled().sub(lambda m: m.group(1) + str(new_build) + m.group(3), text)


@dataclass
class AppTsTarget(Target):
    rel: str = 'server/src/app.ts'
    min_hits: int = 4
    # v2.3 起 server/src/app.ts 收敛为单一 `const APP_VERSION = 'X.Y.Z';` 并由 4 处响应引用；
    # 仍兼容旧版 4 处字面量 `version: '...'` 写法。
    CONST_PAT = re.compile(r"(?m)^(const APP_VERSION = ')([^']*)(')")
    PAT = re.compile(r"(?m)^([ \t]*version:[ \t]*')([^']*)(')")
    EXPECTED = 4

    def scan(self, text: str) -> list[Hit]:
        consts = list(self.CONST_PAT.finditer(text))
        if consts:
            hits = [Hit(self.rel, text.count('\n', 0, m.start(2)) + 1, m.group(2)) for m in consts]
            refs = len(re.findall(r"version:\s*APP_VERSION", text))
            if refs < self.EXPECTED:
                raise VersionError(f'{self.rel} 中 version: APP_VERSION 引用应不少于 {self.EXPECTED} 处，实际 {refs} 处')
            if 'changelog:' not in text:
                raise VersionError(f'{self.rel} 丢失 changelog 字段（/api/app/version 响应）')
            return hits
        hits: list[Hit] = []
        for m in self.PAT.finditer(text):
            hits.append(Hit(self.rel, text.count('\n', 0, m.start(2)) + 1, m.group(2)))
        if len(hits) != self.EXPECTED:
            raise VersionError(f'{self.rel} 中应恰有 {self.EXPECTED} 处 `version: \'...\'`，实际 {len(hits)} 处')
        if 'changelog:' not in text:
            raise VersionError(f'{self.rel} 丢失 changelog 字段（/api/app/version 响应）')
        return hits

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:
        self.scan(text)
        if list(self.CONST_PAT.finditer(text)):
            return self.CONST_PAT.sub(lambda m: m.group(1) + new_version + m.group(3), text, count=1)
        return self.PAT.sub(lambda m: m.group(1) + new_version + m.group(3), text)


@dataclass
class TokenTarget(Target):
    """shell / compose 文件：非注释行的全部完整 x.y.z token 都是版本号；注释内只改与旧版本相同的 token。"""

    rel: str = ''
    min_hits: int = 1

    def scan(self, text: str) -> list[Hit]:
        hits: list[Hit] = []
        for idx, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith('#'):
                continue
            for m in TOKEN.finditer(line):
                hits.append(Hit(self.rel, idx, m.group(1)))
        return self._require(hits)

    def rewrite(self, text: str, old_version: str, new_version: str, new_build: int) -> str:
        out: list[str] = []
        for line in text.splitlines(keepends=True):
            if line.lstrip().startswith('#'):
                out.append(line.replace(old_version, new_version))
            else:
                out.append(TOKEN.sub(new_version, line))
        return ''.join(out)


def build_targets() -> list[Target]:
    return [
        PubspecTarget(),
        RegexTarget(
            rel='app/lib/utils/app_version.dart',
            pattern=r"(const String kAppVersion = ')([^']*)(')(;)",
        ),
        BuildNumberTarget(),
        RegexTarget(
            rel='app/test/decor_actions_test.dart',
            pattern=r"(expect\(kAppVersion, ')([^']*)('\))",
        ),
        AppTsTarget(),
        RegexTarget(
            rel='deploy/package.py',
            pattern=r"(?m)^(VERSION = ')([^']*)(')[ \t]*(\r?)$",
        ),
        TokenTarget(rel='deploy/offline/install.sh', min_hits=9),
        TokenTarget(rel='deploy/offline/rollback.sh', min_hits=2),
        TokenTarget(rel='deploy/offline/compose.patch.yml', min_hits=1),
    ]


def read_current(root: Path) -> tuple[str, int]:
    pubspec = PubspecTarget()
    return pubspec.parse(pubspec.read(root))


def check(root: Path) -> tuple[int, list[str]]:
    """返回 (退出码, 报告行)。"""
    lines: list[str] = []
    try:
        version, build = read_current(root)
    except VersionError as exc:
        return 1, [f'FAIL  {exc}']
    if not version or not SEMVER_FULL.match(version):
        return 1, [f'FAIL  app/pubspec.yaml 的版本 {version!r} 不是 X.Y.Z']
    if build < 1:
        return 1, [f'FAIL  app/pubspec.yaml 的 build number {build} 非法']

    problems: list[str] = []
    total = 0
    for target in build_targets():
        try:
            text = target.read(root)
            hits = target.scan(text)
        except VersionError as exc:
            problems.append(f'FAIL  {exc}')
            lines.append(f'FAIL  {exc}')
            continue
        for hit in hits:
            total += 1
            expected = str(build) if isinstance(target, BuildNumberTarget) else version
            ok = hit.value == expected
            lines.append(f'{"OK  " if ok else "DIFF"}  {hit.rel}:{hit.line}  {hit.value}')
            if not ok:
                problems.append(f'{hit.rel}:{hit.line} 为 {hit.value}，期望 {expected}')
    if problems:
        lines.append('')
        lines.append(f'版本号不一致（基准 app/pubspec.yaml = {version}+{build}），共 {len(problems)} 处：')
        lines.extend(f'  - {p}' for p in problems)
        lines.append('修复：python deploy/versions.py --set ' + version + f' --build {build}（或逐处改成基准版本）')
        return 1, lines
    lines.append('')
    lines.append(f'OK：共 {total} 处版本位置全部一致 —— {version}（app build {build}）')
    return 0, lines


def set_version(root: Path, new_version: str, new_build: int | None, dry_run: bool) -> tuple[int, list[str]]:
    lines: list[str] = []
    if not SEMVER_FULL.match(new_version):
        lines.append(f'FAIL  --set 需要 X.Y.Z 形式的版本号，收到 {new_version!r}')
        return 2, lines
    try:
        old_version, old_build = read_current(root)
    except VersionError as exc:
        lines.append(f'FAIL  {exc}')
        return 1, lines
    build = old_build + 1 if new_build is None else new_build
    if build < 1 or build > 2_100_000_000:
        lines.append(f'FAIL  build number 非法：{build}')
        return 2, lines
    lines.append(f'--set：{old_version}+{old_build}  →  {new_version}+{build}（build {"沿用 --build" if new_build is not None else "自动 = 旧 build + 1"}）')

    planned: dict[str, tuple[Target, str]] = {}
    for target in build_targets():
        try:
            # 版本号与构建号可能共用文件，后一次替换必须基于前一次结果。
            text = planned[target.rel][1] if target.rel in planned else target.read(root)
            new_text = target.rewrite(text, old_version, new_version, build)
        except VersionError as exc:
            lines.append(f'FAIL  {exc}')
            return 1, lines
        if new_text != text:
            planned[target.rel] = (target, new_text)
            lines.append(f'  {"will update" if dry_run else "update     "}  {target.rel}')
        else:
            lines.append(f'  unchanged   {target.rel}')
    if dry_run:
        lines.append('（--dry-run：未写入任何文件）')
        return 0, lines
    for target, new_text in planned.values():
        target.write(root, new_text)
    lines.append('')
    lines.append('自检：')
    code, report = check(root)
    lines.extend(report)
    lines.append('')
    lines.append(
        '完成。仍需人工处理：server/src/app.ts 的 /api/app/version changelog 文案与 build_date、README.md、release/<新版本>/ 文档。'
    )
    return code, lines


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog='versions.py',
        description='LifeOS 版本号单一来源：--check 校验全部版本位置一致；--set 同步修改。',
    )
    parser.add_argument('--root', default=str(DEFAULT_ROOT), help='仓库根目录（默认本脚本上级目录）')
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument('--check', action='store_true', help='只校验所有版本位置是否与 app/pubspec.yaml 一致')
    group.add_argument('--set', metavar='X.Y.Z', help='把全部版本位置改成 X.Y.Z')
    parser.add_argument('--build', type=int, default=None, metavar='N', help='配合 --set：指定 app build number（默认 = 当前 +1）')
    parser.add_argument('--dry-run', action='store_true', help='配合 --set：只打印将改动的位置，不写入')
    args = parser.parse_args(argv)

    root = Path(args.root).resolve()
    if not (root / 'app' / 'pubspec.yaml').is_file():
        print(f'FAIL  {root} 下找不到 app/pubspec.yaml（--root 是否指向 lifeos 仓库根？）', file=sys.stderr)
        return 1
    if args.check:
        if args.build is not None or args.dry_run:
            print('FAIL  --build / --dry-run 只能与 --set 一起使用', file=sys.stderr)
            return 2
        code, lines = check(root)
    else:
        code, lines = set_version(root, args.set, args.build, args.dry_run)
    stream = sys.stdout if code == 0 else sys.stderr
    for line in lines:
        print(line, file=stream)
    return code


if __name__ == '__main__':
    sys.exit(main())
