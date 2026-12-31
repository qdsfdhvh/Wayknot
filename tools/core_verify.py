"""Runs fixtures through the real core with the tools/wireguard_core_verify crate."""
from pathlib import Path
import os
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / 'tools' / 'wireguard_core_verify'


def resolve_upstream() -> Path:
    arg = sys.argv[sys.argv.index('--upstream') + 1] if '--upstream' in sys.argv else None
    candidates = []
    if arg:
        candidates.append(Path(arg))
    if os.environ.get('UPSTREAM_DIR'):
        candidates.append(Path(os.environ['UPSTREAM_DIR']))
    candidates.extend([
        ROOT / 'upstream',
        ROOT.parent / 'upstream',
        ROOT.parents[1] / 'upstream',
    ])
    for path in candidates:
        if (path / 'crates' / 'engine' / 'Cargo.toml').is_file():
            return path.resolve()
    raise SystemExit('upstream checkout not found; pass --upstream PATH')


def verify(fixtures: Path, name: str) -> None:
    """Fails when the core does not read a case as the fixtures say."""
    crate = ROOT / 'build' / name / 'crate'
    (crate / 'src').mkdir(parents=True, exist_ok=True)
    manifest = (TEMPLATE / 'Cargo.toml.tmpl').read_text(encoding='utf-8')
    manifest = manifest.replace('__UPSTREAM_ROOT__', str(resolve_upstream()).replace('\\', '/'))
    (crate / 'Cargo.toml').write_text(manifest, encoding='utf-8')
    shutil.copy2(TEMPLATE / 'src' / 'main.rs', crate / 'src' / 'main.rs')
    shutil.copy2(TEMPLATE / 'Cargo.lock', crate / 'Cargo.lock')
    env = os.environ.copy()
    env['CARGO_TARGET_DIR'] = str(ROOT / 'build' / 'wg-core-verify-target')
    env.setdefault('CARGO_TERM_COLOR', 'never')
    subprocess.run(['cargo', 'run', '--locked', '--manifest-path', str(crate / 'Cargo.toml'),
                    '--', str(fixtures)], check=True, env=env)
