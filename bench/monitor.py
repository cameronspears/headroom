"""Compare two source trees with live kernel reads, no process control or production state."""
import os, pathlib, statistics, subprocess, sys, tempfile
here = pathlib.Path(__file__).resolve().parent

def build(root, out):
    core = pathlib.Path(root) / 'Sources/HeadroomCore'
    text = (core / 'Governor.swift').read_text()
    # In scan mode keep the real scan, substituting only the jobs it returns.
    for old, new in [
        ('for lite in scanManaged() {', 'let scanned = Self.fixed ? [] : scanManaged(); for lite in Self.fixture ?? scanned {'),
        ('setpriority(PRIO_PROCESS, id_t(lite.pid), 5)', '()'),
        ('Proc.usage(job.pid)', 'Proc.usage(Self.fixture == nil ? job.pid : getpid())')]:
        if text.count(old) != 1:
            sys.exit(f"Cannot safely instrument {root}: expected one {old}")
        text = text.replace(old, new)
    source = out.with_suffix('.swift')
    source.write_text(text + '\n' + (here / 'monitor.swift').read_text())
    subprocess.run(['swiftc', '-O', '-whole-module-optimization', '-parse-as-library',
                    *(p for p in core.glob('*.swift') if p.name != 'Governor.swift'),
                    source, '-o', out], check=True)

if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit("Usage: python3 bench/monitor.py /path/to/baseline /path/to/candidate")
    costs = {'before': [], 'after': []}
    with tempfile.TemporaryDirectory() as temp:
        binaries = [pathlib.Path(temp)/name for name in ('before','after')]
        for root, binary in zip(sys.argv[1:3], binaries):
            build(root, binary)
        print('build mode fixture held jobs cpu_mean cpu_p50 wall_mean wall_p95 interrupt_wakes rss_bytes', flush=True)
        for mode, count, held in [('fixed',24,4), ('fixed',24,0), ('scan',24,4),
                                  ('scan',24,0), ('scan',0,0), ('scan',-1,0)]:
            for trial in range(3):
                for binary in binaries[::1 if trial % 2 == 0 else -1]:
                    with tempfile.TemporaryDirectory() as state:
                        env = dict(os.environ, HEADROOM_STATE_DIR=state)
                        env.pop('HEADROOM_TEST_BUDGET_MB', None)
                        if held:
                            env['HEADROOM_TEST_BUDGET_MB'] = '1'
                        loops = '200' if mode == 'fixed' else '30'
                        row = subprocess.check_output([binary, str(count), str(held), loops, mode],
                                                      env=env, text=True).strip()
                        print(binary.name, row, flush=True)
                        if mode == 'fixed' and held == 0:
                            costs[binary.name].append(float(row.split()[4]))
    # Don't gate on scheduler noise or changes to the live process population.
    if statistics.median(costs['after']) >= statistics.median(costs['before']):
        sys.exit("No CPU improvement on the fixed running crowd")
