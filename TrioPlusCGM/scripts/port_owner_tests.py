#!/usr/bin/env python3
"""Reproducibly port the owner's xDrip+ XCTest files into TrioPlusCGM test targets.

Transformations are mechanical and listed per file below; everything else stays byte-for-byte.
Usage: python3 -I scripts/port_owner_tests.py --source <xdrip-plus be10b6a checkout> [--check]
"""
import argparse, hashlib, json, re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

# file -> (destination target, declarations to drop because they need code Trio++ excludes)
PORTS = {
    'OttaiServerActivationTests.swift': ('LifetimeExperimentTests', {
        'reason': 'OttaiNFCWake (CoreNFC) and the Dexcom transmitter type are not part of Trio++',
        'drop_if_body_contains': ['OttaiNFCWake', 'CGMTransmitterType.dexcom'],
        'experiment': True,
    }),
    'OttaiStartupBackfillTests.swift': ('LifetimeExperimentTests', {
        'reason': 'RootApplicationCoordinator is xDrip application code; Trio++ has SourceController instead',
        'drop_if_body_contains': ['RootApplicationCoordinator'],
        'experiment': True,
    }),
}

EXPERIMENT = ('    override func invokeTest() {\n'
              '        let experiment = LifetimeExperiment.open(transport: .simulated)\n'
              '        defer { experiment.close() }\n'
              '        super.invokeTest()\n'
              '    }\n\n')

HEADER = ('// Ported by scripts/port_owner_tests.py from d3xr/xdrip-plus be10b6a "xDrip Tests/{name}" (GPL-3.0).\n'
          '// Dropped declarations: {dropped}.\n')


def declarations(lines):
    """Yield (start, end) line ranges of top-level-in-class func/class/struct declarations."""
    i = 0
    pat = re.compile(r'^(    |)((@MainActor |private |fileprivate |final |override )*)(func|class|struct|enum|extension) ')
    while i < len(lines):
        m = pat.match(lines[i])
        if m and '{' in lines[i] or (m and i + 1 < len(lines)):
            if not m:
                i += 1; continue
            # include preceding attribute/comment lines
            start = i
            while start > 0 and lines[start - 1].strip().startswith(('///', '@')) and not lines[start - 1].strip().startswith('@testable'):
                start -= 1
            depth, j, opened = 0, i, False
            while j < len(lines):
                code = re.sub(r'"(\\.|[^"\\])*"', '""', lines[j].split('//')[0] if '"' not in lines[j] else lines[j])
                depth += code.count('{') - code.count('}')
                opened = opened or '{' in code
                if opened and depth <= 0:
                    break
                j += 1
            yield start, j, m.group(4)
            i = j + 1
        else:
            i += 1


def port(source: Path, name: str, config: dict) -> str:
    text = (source / 'xDrip Tests' / name).read_text()
    lines = text.split('\n')
    drop = []
    removed = []
    for start, end, kind in declarations(lines):
        body = '\n'.join(lines[start:end + 1])
        if kind == 'class' and lines[start].startswith('final class') and 'XCTestCase' in lines[start]:
            # Inspect members of the test case individually.
            inner = lines[start + 1:end]
            for s, e, k in declarations(inner):
                member = '\n'.join(inner[s:e + 1])
                if any(token in member for token in config['drop_if_body_contains']):
                    drop.append((start + 1 + s, start + 1 + e))
                    removed.append(re.search(r'(func|class|struct|enum|extension) ([A-Za-z0-9_]+)', member).group(2))
            continue
        if any(token in body for token in config['drop_if_body_contains']):
            drop.append((start, end))
            removed.append(re.search(r'(func|class|struct|enum|extension) ([A-Za-z0-9_]+)', body).group(2))
    keep = [True] * len(lines)
    for s, e in drop:
        for k in range(s, e + 1):
            keep[k] = False
    out = '\n'.join(l for l, k in zip(lines, keep) if k)
    out = out.replace('@testable import xdrip\n', '@testable import XDripDrivers\n', 1)
    # swift-corelibs-xctest cannot call @MainActor test methods; XCTest runs synchronous tests on the
    # main thread on every platform, so a nonisolated wrapper asserts that isolation and calls the original.
    def wrap(m):
        name, throws = m.group(1), bool(m.group(2))
        call = f'try MainActor.assumeIsolated {{ try mainActor_{name}() }}' if throws else f'MainActor.assumeIsolated {{ mainActor_{name}() }}'
        return (f'    func {name}(){" throws" if throws else ""} {{ {call} }}\n\n'
                f'    @MainActor func mainActor_{name}(){" throws" if throws else ""}{m.group(3)}')
    out = re.sub(r'^    @MainActor func (test[A-Za-z0-9_]*)\(\)( throws)?(\s*\{)', wrap, out, flags=re.M)
    if config.get('experiment'):
        # Each test runs with the simulation-only lifetime experiment open (see LifetimeExperiment).
        out = re.sub(r'^(final class [A-Za-z0-9_]+: XCTestCase \{\n)', r'\1' + EXPERIMENT, out, flags=re.M)
    out = out.replace('import UIKit\n', '#if canImport(UIKit)\nimport UIKit\n#endif\n', 1)
    header = HEADER.format(name=name, dropped=', '.join(removed) if removed else 'none') + f'// Reason: {config["reason"]}.\n'
    return header + out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--source', required=True, type=Path)
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    status = 0
    for name, (target, config) in PORTS.items():
        dest = ROOT / 'Tests' / target / 'Vendor' / name
        result = port(args.source, name, config)
        if args.check:
            if not dest.exists() or dest.read_text() != result:
                print(f'differs: {dest}'); status = 1
        else:
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(result)
            print(f'{dest.relative_to(ROOT)}: {result.splitlines()[1]}')
    sys.exit(status)


if __name__ == '__main__':
    main()
