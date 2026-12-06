"""chelly run の前に、agent が mount する clone の依存を別のコンテナで用意する。

clone から依存を決めるファイルを網の無いコンテナで採取し、本人が承認した集合と同じときだけ
準備のコンテナに渡す。違えば差分を出して起動を止め、承認は `chelly prepare approve HASH` で行う。
設定は Nix の wrapper が CHELLY_PREPARE_* で渡す。次の入口には渡さない。
  CHELLY_PREPARE_NEXT        次の入口
  CHELLY_PREPARE_PODMAN      podman
  CHELLY_PREPARE_WORKSPACES  専用領域。この中の clone だけを扱う
  CHELLY_PREPARE_STATE       承認の置き場所。VM に共有しない
  CHELLY_PREPARE_MOUNTS      chelly の設定の additional_mounts (カンマ区切り)
  CHELLY_PREPARE_COLLECT     採取のシェル
  CHELLY_PREPARE_SCRIPT      準備のシェル。$1 に集合の hash、標準入力に集合の tar を受ける
  CHELLY_PREPARE_RUN_ARGS    準備のコンテナの podman run 引数 (改行区切り)
  CHELLY_PREPARE_HOST_ARGS   採取と準備の両方に付ける podman run 引数 (改行区切り)
  CHELLY_PREPARE_IMAGE       採取と準備に使う image (既定 chelly:latest)
"""

import difflib
import hashlib
import io
import os
import re
import sys
import tarfile
from pathlib import Path, PurePosixPath
import subprocess

GHQ = "/home/warashi/ghq/"
HASH = re.compile(r"[0-9a-f]{64}")


def fail(message):
    print(f"chelly: {message}", file=sys.stderr)
    sys.exit(1)


class Config:
    def __init__(self, env):
        self.next = env.pop("CHELLY_PREPARE_NEXT")
        self.podman = env.pop("CHELLY_PREPARE_PODMAN")
        self.workspaces = Path(env.pop("CHELLY_PREPARE_WORKSPACES"))
        self.state = Path(env.pop("CHELLY_PREPARE_STATE"))
        self.mounts = env.pop("CHELLY_PREPARE_MOUNTS")
        self.collect = Path(env.pop("CHELLY_PREPARE_COLLECT")).read_text()
        self.script = Path(env.pop("CHELLY_PREPARE_SCRIPT")).read_text()
        self.run_args = [a for a in env.pop("CHELLY_PREPARE_RUN_ARGS").split("\n") if a]
        self.host_args = [a for a in env.pop("CHELLY_PREPARE_HOST_ARGS", "").split("\n") if a]
        self.image = env.pop("CHELLY_PREPARE_IMAGE", "chelly:latest")


def clone_of(path, root):
    """path を含む clone (root から下りて最初に .git を持つディレクトリ) を返す。"""
    try:
        relative = path.relative_to(root)
    except ValueError:
        return None
    current = root
    for part in relative.parts:
        current = current / part
        if (current / ".git").exists():
            return current
    return None


def project_of(clone, root):
    """承認の単位。chelly-handoff の clone は <ghq の path>/<ID> なので ID を除く。"""
    parts = clone.relative_to(root).parts
    return "/".join(parts[:-1] if len(parts) > 2 else parts)


def sources(config):
    root = config.workspaces.resolve()
    found = []
    candidates = [Path.cwd().resolve()]
    mounts = os.environ.get("CHELLY_ADDITIONAL_MOUNTS", config.mounts)
    for mount in filter(None, mounts.split(",")):
        source, _, rest = mount.partition(":")
        if source.startswith("/") and rest.startswith(GHQ):
            candidates.append(Path(source).resolve())
    for candidate in candidates:
        clone = clone_of(candidate, root)
        if clone and clone not in found:
            found.append(clone)
    return [(clone, project_of(clone, root)) for clone in found]


def read_set(data):
    """採取した tar を検め、通常ファイルだけを path 順の (path, bytes) にする。"""
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        for member in archive:
            name = PurePosixPath(member.name)
            if not member.isfile() or name.is_absolute() or ".." in name.parts:
                fail(f"unexpected entry in collected files: {member.name}")
            files[name.as_posix()] = archive.extractfile(member).read()
    return dict(sorted(files.items()))


def digest(files):
    h = hashlib.sha256()
    for name, content in files.items():
        for part in (name.encode(), content):
            h.update(len(part).to_bytes(8, "big"))
            h.update(part)
    return h.hexdigest()


def write_set(files):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for name, content in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(content)
            info.mode = 0o644
            archive.addfile(info, io.BytesIO(content))
    return buffer.getvalue()


def collect(config, clone):
    result = subprocess.run(
        [config.podman, "run", "--rm", "--pull=never", "--network=none", "--userns=keep-id",
         "--label=chelly-prepare=collect", *config.host_args, "--workdir=/src", f"--volume={clone}:/src:ro",
         "--entrypoint=bash", config.image, "-c", config.collect],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
    )
    if result.returncode != 0:
        fail(f"cannot collect dependency files from {clone}")
    return read_set(result.stdout)


def diff(project, old, new):
    lines = []
    for name in sorted(set(old) | set(new)):
        before = old.get(name, b"").decode(errors="replace").splitlines(keepends=True)
        after = new.get(name, b"").decode(errors="replace").splitlines(keepends=True)
        lines += difflib.unified_diff(
            before, after,
            f"{project}/{name}" if name in old else "/dev/null",
            f"{project}/{name}" if name in new else "/dev/null",
        )
    return "".join(line if line.endswith("\n") else line + "\n" for line in lines)


def check(config, clone, project):
    """承認済みなら集合を返す。違えば差分を出して承認待ちに置き、None を返す。"""
    files = collect(config, clone)
    if not files:
        return {}
    directory = config.state / project
    approved_path = directory / "approved.tar"
    approved = read_set(approved_path.read_bytes()) if approved_path.exists() else {}
    if approved_path.exists() and digest(approved) == digest(files):
        return files
    directory.mkdir(parents=True, exist_ok=True)
    pending = directory / "pending.tar"
    pending.write_bytes(write_set(files))
    sys.stderr.write(diff(project, approved, files))
    print(f"chelly: dependency files of {project} are not approved; after review run:", file=sys.stderr)
    print(f"  chelly prepare approve {digest(files)}", file=sys.stderr)
    return None


def prepare(config, project, files):
    result = subprocess.run(
        [config.podman, "run", "--rm", "--pull=never", "--interactive",
         "--label=chelly-prepare=prepare", *config.host_args, *config.run_args,
         "--entrypoint=bash", config.image, "-c", config.script, "chelly-prepare", digest(files)],
        input=write_set(files), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    if result.returncode != 0:
        sys.stderr.write(result.stdout.decode(errors="replace"))
        fail(f"preparation for {project} failed")


def approve(config, wanted):
    if not HASH.fullmatch(wanted):
        fail("usage: chelly prepare approve HASH")
    for pending in config.state.rglob("pending.tar"):
        if digest(read_set(pending.read_bytes())) == wanted:
            pending.replace(pending.with_name("approved.tar"))
            print(f"chelly: approved {pending.parent.relative_to(config.state).as_posix()}", file=sys.stderr)
            return
    fail(f"no pending dependency files with hash {wanted}; run chelly again to see the current diff")


def main(argv):
    env = dict(os.environ)
    config = Config(env)
    os.environ.clear()
    os.environ.update(env)
    if argv[:2] == ["prepare", "approve"]:
        approve(config, argv[2] if len(argv) == 3 else "")
        return
    if argv[:1] == ["run"]:
        checked = [(project, check(config, clone, project)) for clone, project in sources(config)]
        if any(files is None for _, files in checked):
            sys.exit(1)
        for project, files in checked:
            if files:
                prepare(config, project, files)
    os.execv(config.next, [config.next, *argv])


if __name__ == "__main__":
    main(sys.argv[1:])
