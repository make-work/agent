"""Offline joins for the window lab. Stdin is never copied to the report."""
import argparse
import json
import re
import statistics
import sys
from collections import defaultdict
from pathlib import Path

CELL = re.compile(r'(?:bare|park)-reveal|preflight-(?:eager|fresh)|(?:floor|(?:eager|fresh)(?:-visited|-reveal)?)(?:-toolbar|-accessory|-both|-probes-off)?')
SIGNPOSTS = {
    ('com.apple.coreanimation', 'Transaction.Stalls', 'Commit'): 'commit',
    ('com.apple.AppKit', 'UpdateCycle.Stalls', 'UpdateSequence'): 'update',
}
TIMES = ('tk', 'td', 'tw', 'dispatch', 'accepted', 'visible', 'glyph')
ARMS = ('floor', 'eager', 'fresh')
REVEALS = ('bare-reveal', 'eager-reveal', 'fresh-reveal', 'park-reveal')
POST_EXPOSE = ('visible_after_expose_ms', 'glyph_after_expose_ms')


def intervals(lines, pid, clock):
    """log show's Mach timestamps use continuous ticks. Map to the display uptime axis."""
    numer, denom, _, absolute, continuous, *_ = clock
    offset = (continuous - absolute) * numer // denom
    pending, pairs = defaultdict(list), defaultdict(list)
    for line in lines:
        if not line.lstrip().startswith('{'):
            continue
        event = json.loads(line)
        if event.get('processID', event.get('processIdentifier')) != pid:
            continue
        metric = SIGNPOSTS.get(tuple(event.get(k) for k in ('subsystem', 'category', 'signpostName')))
        ident = event.get('signpostIdentifier')
        ticks = event.get('machContinuousTimestamp', event.get('machTimestamp'))
        if not metric or ident is None or type(ticks) is not int:
            continue
        time = ticks * numer // denom - offset
        thread = event.get('threadID') if str(event.get('signpostScope')).lower() == 'thread' else None
        stack = pending[metric, ident, thread]
        kind = str(event.get('signpostType')).lower()
        if kind == 'begin':
            stack.append(time)
        elif kind == 'end' and stack:
            start = stack.pop()
            if time > start:
                pairs[metric].append((start, time))
    return pairs


def overlap(pairs, start, end):
    # Count all passes but charge intersecting time only once, including nested commits.
    if start is None or end is None:
        return None, None
    last, elapsed, count = start, 0, 0
    for begin, finish in sorted(pairs):
        if begin < end and finish > start:
            elapsed += max(0, min(end, finish) - max(last, begin))
            last = max(last, finish)
            count += 1
    return (elapsed / 1e6, count) if count else (None, None)


def sample(row, pairs, cell):
    start = row['t0']
    times = {key: row[key] for key in TIMES}
    if '-reveal' in cell:
        times['expose'] = row.get('expose')
    for value in [start, *times.values()]:
        if value is not None and (type(value) is not int or value <= 0):
            raise ValueError('invalid observation')
    layouts = row['layouts']
    if layouts is not None and (len(layouts) != (1 if cell.startswith('floor') else 57) or
                                any(type(n) is not int or n < 0 for n in layouts)):
        raise ValueError('invalid layout counters')
    result = {'trial': row['trial'], 'failure': row['failure'], 'clock': row['clock'], 'layouts': layouts,
              'layout_count': sum(layouts) if layouts is not None else None}
    for key, value in times.items():
        result[key + '_ms'] = (value - start) / 1e6 if start and value and value >= start else None
    if 'expose' in times:
        # Pair within each switch. Keep all four t0-relative observations above intact.
        exposure = times['expose']
        for key in ('visible', 'glyph'):
            value = times[key]
            result[key + '_after_expose_ms'] = (value - exposure) / 1e6 if start and exposure and value and start <= exposure <= value else None
        if cell == 'bare-reveal' and not result['failure']:
            n, d, b, ab, cb, e, ae, ce = row['clock']
            if not (start and all(times.values()) and b <= start <= times['td'] <= times['tw'] <= e and
                    start <= times['tk'] <= times['dispatch'] <= times['accepted'] <= times['glyph'] <= e and
                    start <= exposure <= times['visible'] <= times['glyph'] and
                    max(abs(ab*n//d-b), abs(ae*n//d-e), abs((ce-cb)*n//d-(e-b))) < 2000000):
                result['failure'] = 6
    for key in SIGNPOSTS.values():
        result[key + '_ms'], result[key + '_count'] = overlap(pairs.get(key, []), start, times['glyph'])
    # Missing instrument samples are distinct from an observed zero, including probes-off.
    result['missing'] = {k: ('no_pair' if k.startswith(('update_', 'commit_')) else
                             'probes_off' if k.startswith('layout') and cell.endswith('-probes-off') else 'unobserved')
                         for k, v in result.items() if v is None}
    return result


def quantiles(values):
    ordered = sorted(v for v in values if v is not None)
    n = len(ordered)
    return {'p50': statistics.median(ordered) if n else None,
            'p95': ordered[(95 * n - 1) // 100] if n else None,
            'max': ordered[-1] if n else None, 'missing': len(values) - n}


def stats(samples):
    metrics = [key + '_ms' for key in TIMES] + ['commit_ms', 'update_ms', 'layout_count']
    if samples and 'expose_ms' in samples[0]:
        metrics.extend(('expose_ms', *POST_EXPOSE))
    return {'switches': len(samples), 'failures': sum(bool(s['failure']) for s in samples),
            **{key: quantiles([s.get(key) for s in samples]) for key in metrics}}


def decision(eager, proposed, floor, valid):
    if not valid or None in (eager, proposed, floor) or eager <= floor or eager <= 0:
        return {'decision': 'inconclusive', 'closure': None, 'raw': None}
    closure = (eager - proposed) / (eager - floor)
    return {'decision': 'open_a2' if closure >= .75 else 'stop' if closure < .25 else 'chrome',
            'closure': closure, 'raw': (eager - proposed) / eager}


def normal_scene(cell, evidence):
    """Only an isolated normal SwiftUI scene can qualify. A hosted control never can."""
    live, details = {'floor': (1, 1), 'eager': (57, 57), 'fresh': (57, 1),
                     'eager-reveal': (57, 57), 'fresh-reveal': (57, 2), 'park-reveal': (57, 2)}[cell]
    if not evidence or evidence.get('scene') != 'normal' or evidence.get('isolated') is not True or evidence.get('failure') != 0:
        return False
    if any(evidence.get(k) is not False for k in ('toolbar_substitute', 'accessory_substitute', 'sparkle_substitute')):
        return False
    if [evidence.get(k) for k in ('live', 'sidebars', 'details')] != [live, live, details]:
        return False
    windows = evidence.get('windows') or []
    if len(windows) != live:
        return False
    for window in windows:
        items = window.get('items') or []
        if not window.get('identifier') or not window.get('class') or window.get('visible') is not True:
            return False
        if len(items) != window.get('count') or not all(item.get('id') and item.get('class') for item in items):
            return False
        if not any(i.get('placement') == 'principal' and i.get('title') is True and i.get('view') for i in items):
            return False
        if sum(i.get('placement') == 'automatic' for i in items) < 2:
            return False
        if not any(a.get('class') == 'AgentModeTitlebarAccessoryViewController' for a in (window.get('accessories') or [])):
            return False
    return True


def dock_session(settings):
    if (isinstance(settings, dict) and settings.get('effect') == 'scale' and settings.get('reduce_motion') is False and
            settings.get('separate_tiles') is True and type(settings.get('started_ms')) is int and settings['started_ms'] > 0):
        return settings['started_ms']
    return None


def reveal_gates(launches, pooled):
    # The bare arm controls for Dock latency. Never subtract its p95 from another arm.
    results = {}
    session = next((run['dock_started_ms'] for run in launches if run['cell'] == 'bare-reveal'), None)
    first_withheld = next((i for i, r in enumerate(launches) if r['cell'] in REVEALS[2:]), len(launches))
    prior_retained = sum(r['switches'] for r in launches[:first_withheld] if r['cell'] == 'eager-reveal')
    for cell in REVEALS:
        runs = [run for run in launches if run['cell'] == cell]
        summary = pooled.get(cell, {})
        complete = (session is not None and summary.get('switches', 0) >= 30 and not summary['failures'] and
                    all(r['qualified'] and r['dock_started_ms'] == session for r in runs) and
                    all(k in summary and not summary[k]['missing'] for k in ('expose_ms', 'tk_ms', 'visible_ms', 'glyph_ms', *POST_EXPOSE)))
        status = 'inconclusive'
        if cell == 'bare-reveal':
            if complete:
                status = 'control'
        elif results['bare-reveal']['status'] != 'control':
            status = 'blocked_control'
        elif cell != 'eager-reveal' and (prior_retained < 30 or results['eager-reveal']['status'] != 'pass'):
            status = 'blocked_retained'
        elif complete:
            status = 'pass' if all(summary[k]['p95'] < 200 for k in POST_EXPOSE) else 'fail'
        # Report end-to-end misses even for diagnostic-only scenes and blocked arms.
        endpoints = ('visible_ms', 'glyph_ms')
        measured = runs and all(not summary[k]['missing'] for k in endpoints)
        results[cell] = {'status': status, 'end_to_end_miss': (
            any(summary[k]['p95'] >= 200 for k in endpoints) if measured else None)}
    return results


def report(launches):
    pooled, order, summaries = defaultdict(list), [], []
    valid = True
    for run in launches:
        cell, samples = run['cell'], run['samples']
        if not CELL.fullmatch(cell):
            raise ValueError('unknown cell')
        summary = stats(samples)
        evidence = run.get('evidence') or {}
        qualified = (evidence.get('scene') == 'bare' and evidence.get('isolated') is True if cell == 'bare-reveal'
                     else cell in (*ARMS, *REVEALS) and normal_scene(cell, evidence))
        summaries.append({'cell': cell, 'qualified': qualified, 'dock_started_ms': dock_session(run.get('dock')), **summary})
        pooled[cell].extend(samples)
        if cell in ARMS:
            order.append(cell)
            valid &= qualified and len(samples) >= 10 and not summary['failures'] and not summary['glyph_ms']['missing']
    # Three complete blocks, rotating the starting arm to balance launch order.
    blocks = [order[i:i + 3] for i in range(0, len(order), 3)]
    valid &= len(blocks) >= 3 and all(set(b) == set(ARMS) for b in blocks)
    valid &= all(b == a[1:] + a[:1] for a, b in zip(blocks, blocks[1:]))
    summaries_by_cell = {cell: stats(rows) for cell, rows in pooled.items()}
    def p95(cell):
        return summaries_by_cell.get(cell, {}).get('glyph_ms', {}).get('p95')
    warm = reveal_gates(summaries, summaries_by_cell)
    gate = decision(p95('eager'), p95('fresh'), p95('floor'), valid)
    fresh = [s for s in summaries if s['cell'] == 'fresh-reveal']
    return {'launches': summaries, 'pooled': summaries_by_cell, 'warm_reveal': warm, **gate,
            'rollout_target_met': valid and p95('fresh') < 200 and len(fresh) >= 3 and all(s['switches'] >= 10 for s in fresh)
            and warm['fresh-reveal']['status'] == 'pass' and not warm['fresh-reveal']['end_to_end_miss']}


def census(path):
    # This separate setup record contains only structural toolbar data, never titles or draft text.
    prefix = 'RPCE_WINDOW57_CENSUS '
    with Path(path).open() as source:
        evidence, = [json.loads(line.partition(prefix)[2]) for line in source if prefix in line]
    if evidence.get('scene') != 'hosted':
        raise ValueError('unexpected scene source')

    def select(obj, fields):
        return {key: obj[key] for key in fields.split()}

    result = select(evidence, 'scene isolated live eligible sidebars details sparkle_substitute '
                              'toolbar_substitute accessory_substitute failure predicate')
    result['windows'] = [dict(select(w, 'identifier class visible count'),
                              items=[select(i, 'id class view placement title') for i in w['items']],
                              accessories=[select(a, 'class layout') for a in w['accessories']]) for w in evidence['windows']]
    return result


def preflight(cell, evidence):
    if cell not in ('preflight-eager', 'preflight-fresh'):
        raise ValueError('invalid preflight')
    drawn = 1 if cell == 'preflight-fresh' else 3
    expected = [3, drawn, drawn, 2]
    if not evidence['failure'] and [evidence[k] for k in ('live', 'sidebars', 'details', 'eligible')] != expected:
        raise ValueError('invalid realization')
    return {'cell': cell, 'evidence': evidence}


def rows(path):
    prefix = 'RPCE_WINDOW57 '
    with Path(path).open() as source:
        records = [json.loads(line.partition(prefix)[2]) for line in source if prefix in line]
    if not records or len({r['pid'] for r in records}) != 1 or [r['trial'] for r in records] != list(range(len(records))):
        raise ValueError('missing or mixed trial records')
    for row in records:
        if (len(row['clock']) != 8 or any(type(x) is not int or x <= 0 for x in row['clock']) or
                type(row['pid']) is not int or row['pid'] <= 1 or type(row['failure']) is not int):
            raise ValueError('invalid metadata')
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=['pid', 'join', 'report', 'preflight'])
    parser.add_argument('log', nargs='?')
    parser.add_argument('cell', nargs='?')
    args = parser.parse_args()
    if args.operation == 'report':
        output = report([json.loads(line) for line in sys.stdin if line.strip()])
    elif args.operation == 'preflight':
        output = preflight(args.cell, census(args.log))
    else:
        records = rows(args.log)
        pid = records[0]['pid']
        if args.operation == 'pid':
            print(pid)
            return
        if not CELL.fullmatch(args.cell):
            raise ValueError('invalid cell')
        pairs = intervals(sys.stdin, pid, records[0]['clock'])
        samples = [sample(row, pairs, args.cell) for row in records]
        evidence = {'scene': 'bare', 'isolated': True} if args.cell == 'bare-reveal' else census(args.log)
        output = {'cell': args.cell, 'evidence': evidence, 'samples': samples, 'summary': stats(samples)}
        if '-reveal' in args.cell:
            prefix = 'RPCE_WINDOW57_DOCK '
            with Path(args.log).open() as source:
                dock, = [json.loads(line.partition(prefix)[2]) for line in source if prefix in line]
            if not dock_session(dock):
                raise ValueError('uncontrolled Dock settings')
            output['dock'] = {k: dock[k] for k in ('effect', 'started_ms', 'reduce_motion', 'separate_tiles')}
    print(json.dumps(output, allow_nan=False, separators=(',', ':')))
    if args.operation == 'preflight' and output['evidence']['failure']:
        sys.exit(1)


if __name__ == '__main__':
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError, ZeroDivisionError):
        sys.exit('Invalid or missing window activation evidence')
