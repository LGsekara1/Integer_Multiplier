import argparse
import csv
import json
import re
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal, InvalidOperation
from pathlib import Path


CHECKS = ('setup', 'hold', 'recovery', 'removal', 'minimum pulse width', 'fmax')
SUMMARY = re.compile(r'((?:Fast|Slow) .+? Model) (' + '|'.join(CHECKS) + r') Summary', re.I)
PERIOD = re.compile(r'(^[ \t]*create_clock\b[^\r\n]*?-period[ \t]+)\d+(?:\.\d+)?', re.M)
FIELDS = ('period_ns', 'architecture', 'corner_report', 'check', 'clock', 'slack_ns',
          'fmax_mhz', 'restricted_fmax_mhz')


def run(bin_dir, tool, args, cwd, log):
    with log.open('w') as file:
        result = subprocess.run([str(bin_dir / (tool + '.exe')), *args], cwd=cwd,
                                stdout=file, stderr=subprocess.STDOUT)
    if result.returncode:
        raise RuntimeError(f'{tool} exited with status {result.returncode}. See {log}')


def parse_report(path):
    section = ''
    headers = None
    for line in path.read_text(errors='replace').splitlines():
        if not line.lstrip().startswith(';'):
            continue
        cells = [cell.strip() for cell in line.strip().strip(';').split(';')]
        if len(cells) == 1:
            section = cells[0]
            headers = None
        elif 'Slack' in cells or 'Fmax' in cells or (section == 'Clocks' and 'Period' in cells):
            headers = cells
        elif headers and len(cells) == len(headers):
            yield section, dict(zip(headers, cells))


def number(value):
    match = re.fullmatch(r'([+-]?\d+(?:\.\d+)?)\s*(?:MHz|ns)?', value.strip(), re.I)
    return float(match[1]) if match else None


def prepare_project(arch, config_dir, out, sta_only):
    qpf = (config_dir / arch['qpf']).resolve()
    revision = arch.get('revision', qpf.stem)
    sdc = qpf.parent / arch['sdc']
    report = qpf.parent / arch['sta_report']
    if 'arch_parameter' not in arch:
        return qpf, revision, sdc, report

    build = out / 'projects' / arch['name']
    build.mkdir(parents=True, exist_ok=True)
    if sta_only:
        fit = build / arch['sta_report']
        fit = fit.with_name(f'{revision}.fit.summary')
        if not fit.is_file() or not fit.read_text(errors='replace').startswith('Fitter Status : Successful'):
            raise RuntimeError(f'{arch["name"]} requires a fitted project in {build}. Run a compile sweep first.')
    else:
        shutil.copyfile(qpf, build / qpf.name)
        for source in arch['source_dirs']:
            shutil.copytree(qpf.parent / source, build / source, dirs_exist_ok=True)
        qsf = (qpf.parent / f'{revision}.qsf').read_text(encoding='utf-8')
        qsf = re.sub(r'^[ \t]*set_parameter[ \t]+-name[ \t]+ARCH\b[^\r\n]*$', '', qsf, flags=re.M)
        qsf += f'\nset_parameter -name ARCH {int(arch["arch_parameter"])}\n'
        qsf = re.sub(r'^[ \t]*set_global_assignment[ \t]+-name[ \t]+SDC_FILE\b[^\r\n]*$', '', qsf, flags=re.M)
        qsf += f'set_global_assignment -name SDC_FILE "{arch["sdc"]}"\n'
        (build / f'{revision}.qsf').write_text(qsf, encoding='utf-8')
        shutil.copyfile(sdc, build / arch['sdc'])
    return build / qpf.name, revision, build / arch['sdc'], build / arch['sta_report']


def measure(bin_dir, out, arch, project, period, sta_only):
    qpf, revision, sdc, report = project
    dest = out / period / arch
    dest.mkdir(parents=True, exist_ok=True)
    original = sdc.read_bytes()
    changed, count = PERIOD.subn(lambda match: match[1] + period, original.decode('utf-8'))
    if count != 1:
        raise RuntimeError(f'{sdc}: expected exactly one numeric create_clock period, got {count}')

    try:
        sdc.write_bytes(changed.encode('utf-8'))
        report.unlink(missing_ok=True)
        args = [qpf.stem, '-c', revision]
        if not sta_only:
            run(bin_dir, 'quartus_sh', ['--flow', 'compile', *args], qpf.parent, dest / 'compile.log')
        run(bin_dir, 'quartus_sta', [*args, '--multicorner=on'], qpf.parent, dest / 'sta.log')
        if not report.is_file():
            raise RuntimeError(f'Missing report: {report}')
        saved_report = dest / 'timing.sta.rpt'
        shutil.copyfile(report, saved_report)
    finally:
        sdc.write_bytes(original)

    rows = []
    slacks = []
    fmax = []
    seen = {check: set() for check in CHECKS}
    clock_period_found = False
    for section, data in parse_report(saved_report):
        if section == 'Clocks':
            reported_period = data.get('Period', '')
            if number(reported_period) is not None:
                # TimeQuest rounds the reported period to the displayed precision.
                displayed = Decimal(reported_period.removesuffix(' ns'))
                clock_period_found |= displayed == Decimal(period).quantize(displayed)
        match = SUMMARY.fullmatch(section)
        if not match:
            continue
        model, check = match[1], match[2].lower()
        clock = data.get('Clock', data.get('Clock Name', ''))
        slack = number(data.get('Slack', ''))
        frequency = number(data.get('Fmax', ''))
        if slack is None and frequency is None:
            continue
        seen[check].add(model)
        if frequency is not None:
            fmax.append(frequency)
        if slack is not None:
            slacks.append(slack)
        rows.append(dict(period_ns=period, architecture=arch, corner_report=section, check=check,
                         clock=clock, slack_ns=slack, fmax_mhz=frequency,
                         restricted_fmax_mhz=number(data.get('Restricted Fmax', ''))))

    if not clock_period_found:
        raise RuntimeError(f'Clock period {period} ns was absent from {saved_report}')
    # This Quartus device reports Fmax at the Slow timing models only.
    models = seen['setup']
    model_types = {model.split()[0].lower() for model in models}
    slow_models = {model for model in models if model.lower().startswith('slow ')}
    if model_types != {'fast', 'slow'} or models != seen['hold'] or not slow_models <= seen['fmax']:
        raise RuntimeError(f'Missing multicorner timing summaries in {saved_report}')
    worst = min(slacks)
    status = 'PASS' if worst >= 0 else 'FAIL'
    print(f'{period} ns {arch} {status} ({worst:+.3f} ns)', flush=True)
    return rows, [period, arch, status, worst, min(fmax)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', type=Path, default=Path(__file__).with_name('config.json'))
    parser.add_argument('--start', default='35')
    parser.add_argument('--stop', default='45')
    parser.add_argument('--step', default='0.5')
    parser.add_argument('--sta-only', action='store_true')
    parser.add_argument('--all', action='store_true', help='Continue after first common passing period')
    parser.add_argument('--jobs', type=int, default=1, help='Number of independent projects to run concurrently')
    args = parser.parse_args()
    try:
        start, stop, step = map(Decimal, (args.start, args.stop, args.step))
    except InvalidOperation:
        parser.error('Invalid sweep range')
    if not all(value.is_finite() for value in (start, stop, step)) or step <= 0 or start <= 0 or stop < start:
        parser.error('Invalid sweep range')
    if args.jobs < 1:
        parser.error('--jobs must be at least 1')

    config = args.config.resolve()
    cfg = json.loads(config.read_text(encoding='utf-8-sig'))
    bin_dir = (config.parent / cfg['quartus_bin']).resolve()
    out = Path('sweep_results').resolve()
    out.mkdir(exist_ok=True)
    architectures = cfg['architectures']
    names = [arch['name'] for arch in architectures]
    if not names or len(set(names)) != len(names):
        parser.error('Configure at least one architecture with a unique name')
    projects = [prepare_project(arch, config.parent, out, args.sta_only) for arch in architectures]
    revisions = {(qpf.parent, revision) for qpf, revision, _, _ in projects}
    if len(revisions) != len(projects):
        parser.error('Architecture entries must use distinct Quartus revisions or an arch_parameter')
    if args.jobs > 1 and len({project[0].parent for project in projects}) != len(projects):
        parser.error('--jobs above 1 requires separate project directories')

    best_file = out / 'best_period.txt'
    best_file.unlink(missing_ok=True)
    with (out / 'timing.csv').open('w', newline='') as timing, \
         (out / 'summary.csv').open('w', newline='') as summary, \
         ThreadPoolExecutor(max_workers=args.jobs) as executor:
        writer = csv.DictWriter(timing, fieldnames=FIELDS)
        writer.writeheader()
        summary_writer = csv.writer(summary)
        summary_writer.writerow(['period_ns', 'architecture', 'status', 'worst_slack_ns',
                                 'minimum_reported_fmax_mhz'])
        best = None
        period = start
        while period <= stop:
            label = format(period, 'f')
            print(f'Running {label} ns', flush=True)
            futures = [executor.submit(measure, bin_dir, out, name, project, label, args.sta_only)
                       for name, project in zip(names, projects)]
            common = True
            for future in futures:
                rows, result = future.result()
                writer.writerows(rows)
                summary_writer.writerow(result)
                common &= result[2] == 'PASS'
                timing.flush()
                summary.flush()
            if common and best is None:
                best = label
                best_file.write_text(f'{best} ns\n', encoding='utf-8')
                if not args.all:
                    break
            period += step
    print('First common passing sampled period:', best)


if __name__ == '__main__':
    main()
