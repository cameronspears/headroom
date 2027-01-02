"""Measure record, save and drain using private synthetic profiles on both revisions."""
import os, pathlib, statistics, subprocess, sys, tempfile

if len(sys.argv) != 3:
    sys.exit('Usage: python3 bench/profiles.py /path/to/baseline /path/to/candidate')

with tempfile.TemporaryDirectory() as root:
    binaries = [pathlib.Path(root) / name for name in ('before', 'after')]
    for binary, source in zip(binaries, sys.argv[1:]):
        core = pathlib.Path(source) / 'Sources/HeadroomCore'
        flags = ['-D', 'BASELINE'] if binary.name == 'before' else []
        subprocess.run(['swiftc', '-O', '-whole-module-optimization', '-parse-as-library',
                        *flags, *core.glob('*.swift'), pathlib.Path(__file__).with_suffix('.swift'),
                        '-o', binary], check=True)
    samples = {'before': [], 'after': []}
    print('build jobs delayed record_ms caller_ms drain_ms elapsed_ms cpu_ms', flush=True)
    for trial in range(3):
        for binary in binaries[::1 if trial % 2 == 0 else -1]:
            with tempfile.TemporaryDirectory() as state:
                env = dict(os.environ, HEADROOM_STATE_DIR=state)
                for line in subprocess.check_output([binary], env=env, text=True).splitlines():
                    print(binary.name, line, flush=True)
                    size, delay, record, caller, drain, elapsed, cpu = map(float, line.split())
                    if delay:
                        samples[binary.name].append(caller + drain)
    if statistics.median(samples['after']) >= statistics.median(samples['before']):
        sys.exit('No reduction in blocking time including next-tick adoption')
