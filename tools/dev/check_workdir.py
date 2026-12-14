#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Read-only diagnostics for silent losses in a metal360 build work directory.

Usage: check_workdir.py WORK_DIR [WORK_DIR...]; exits 1 if it finds an inactive
derived barrier, an unrouted derived setjmp, or dropped flat metal_* defaults.
"""
import json
import re
import sys
import tomllib
from pathlib import Path

MARK = 'REX_GUEST_BARRIER_ACTIVE();'


# The generated C++ uses standalone labels and barrier calls. Mask comments
# and literals first so a commented-out function or an example in a literal
# cannot contribute either a label or a call.
CPP_NON_CODE = re.compile(
    r'(?P<comment>//[^\n]*|/\*.*?\*/)'
    r'|R"(?P<delimiter>[^\s()\\]{0,16})\(.*?\)(?P=delimiter)"'
    r"""|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'""",
    re.S,
)


def active_sites(directory: Path) -> set[tuple[str, str]]:
    sites = set()
    for path in directory.glob('*_recomp.*.cpp'):
        function = label = None
        source = path.read_text(errors='replace').replace('\\\n', '')
        source = CPP_NON_CODE.sub(
            lambda match: ('' if match.group('comment') else '<literal>')
            + '\n' * match[0].count('\n') + ' ',
            source,
        )
        for line in source.splitlines():
            line = line.strip()
            if not line:
                continue
            if function and label and line == MARK:
                sites.add((function, label))
            match = re.match(r'DEFINE_REX_FUNC\(sub_([0-9a-fA-F]+)\)', line)
            if match:
                function = '0x' + match[1].lower()
            match = re.fullmatch(r'(loc_[0-9a-fA-F]+):', line)
            label = match[1].lower() if match else None
    return sites


def check(work: Path) -> list[str]:
    findings = []
    lines = []
    analysis = work / 'analysis'
    generated = work / 'codegen' / 'out' / 'default'
    barriers = json.loads((analysis / 'barriers.json').read_text())['data']
    sites = barriers['sites']
    expected = {(str(site['function']).lower(), str(site['label']).lower()) for site in sites
                if int(site['function'], 16) != 0}
    found = active_sites(generated)
    lines.append(f'barriers derived {len(expected)} active {len(found)}')
    for missing in sorted(expected - found):
        findings.append(f'derived barrier {missing[0]} {missing[1]} not active')
    for module in sorted(path for path in generated.iterdir()
                         if path.is_dir() and any(path.glob('*_recomp.*.cpp'))):
        module_analysis = analysis / 'modules' / module.name / 'barriers.json'
        expected_module = set()
        if module_analysis.is_file():
            data = json.loads(module_analysis.read_text()).get('data') or {}
            expected_module = {(str(site['function']).lower(), str(site['label']).lower())
                               for site in data.get('sites', []) if int(site['function'], 16) != 0}
        else:
            findings.append(f'module {module.name} was never analysed')
        found_module = active_sites(module)
        lines.append(f'module {module.name}: barriers derived {len(expected_module)} active {len(found_module)}')
        for missing in sorted(expected_module - found_module):
            findings.append(f'module {module.name} derived barrier {missing[0]} {missing[1]} not active')

    jump_files = [(analysis / 'setjmp.json', work / 'codegen' / 'setjmp.toml', 'executable')]
    jump_files.extend((analysis / 'modules' / module.name / 'setjmp.json',
                       work / 'codegen' / f'{module.name}-setjmp.toml', f'module {module.name}')
                      for module in sorted(path for path in generated.iterdir() if path.is_dir()))
    for setjmp_path, config, name in jump_files:
        if not setjmp_path.is_file():
            continue
        setjmp = json.loads(setjmp_path.read_text())
        data = setjmp.get('data') or {}
        if setjmp.get('status') == 'derived' and data.get('setjmp'):
            addresses = [data.get('setjmp'), data.get('longjmp')]
            mapping = {}
            if config.is_file():
                try:
                    with config.open('rb') as stream:
                        mapping = tomllib.load(stream)
                except (tomllib.TOMLDecodeError, UnicodeDecodeError) as error:
                    findings.append(f'{name} invalid jump configuration: {error}')
            routed = all(value and type(mapping.get(key)) is int and mapping[key] == int(value, 16)
                         for key, value in zip(('setjmp_address', 'longjmp_address'), addresses))
            lines.append(f"{name} setjmp {addresses} routed {routed}")
            if not routed:
                findings.append(f'{name} derived setjmp/longjmp mapping not routed')

    manifest = work / 'codegen' / 'src' / 'main.cpp'
    if manifest.is_file():
        section = re.search(r'^\[defaults\]\n(.*?)(?=^\[|^\)|\Z)',
                            manifest.read_text(errors='replace'), re.M | re.S)
        flat = re.findall(r'^(metal_\w+)\s*=', section.group(1), re.M) if section else []
        if flat:
            findings.append('flat metal_* [defaults] keys are dropped by the engine: ' + ', '.join(flat))
    return lines + [f'FINDING {finding}' for finding in findings]


def main(argv=None) -> int:
    failed = False
    for arg in (argv if argv is not None else sys.argv[1:]):
        lines = check(Path(arg))
        failed |= any(line.startswith('FINDING') for line in lines)
        print(f'== {arg}\n  ' + '\n  '.join(lines))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
