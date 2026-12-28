#!/usr/bin/env python3
"""Add the TrioPlusCGM package and adapter sources to Trio.xcodeproj (idempotent).

Mirrors exactly how Walnut is integrated: a local Swift package referenced from
the Trio target plus a source group compiled into the Trio target. Anchors are
Walnut's own entries, so a changed project fails loudly instead of guessing.
Run from the Trio+ checkout root: python3 TrioPlusCGM/scripts/integrate_xcodeproj.py
"""
import re
import sys
from pathlib import Path

PROJECT = Path('Trio.xcodeproj/project.pbxproj')
PKG = 'A7C9000000000000000000A1'
GROUP = 'A7C9000000000000000000A2'
PRODUCTS = {'TrioPlusCGMCore': ('A7C9000000000000000000B1', 'A7C9000000000000000000B2'),
            'XDripDrivers': ('A7C9000000000000000000B3', 'A7C9000000000000000000B4')}
SOURCES = {'TrioPlusCGMManager.swift': ('A7C9000000000000000000C1', 'A7C9000000000000000000C2'),
           'TrioPlusCGMManager+UI.swift': ('A7C9000000000000000000C3', 'A7C9000000000000000000C4')}


def insert_after(text, anchor, addition):
    if text.count(anchor) != 1:
        sys.exit(f'Anchor not found exactly once: {anchor[:90]}')
    return text.replace(anchor, anchor + addition, 1)


def main():
    text = PROJECT.read_text()
    if PKG in text:
        print('TrioPlusCGM already integrated'); return
    build_files = ''.join(
        f'\t\t{bf} /* {name} in Frameworks */ = {{isa = PBXBuildFile; productRef = {dep} /* {name} */; }};\n'
        for name, (bf, dep) in PRODUCTS.items())
    build_files += ''.join(
        f'\t\t{bf} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref} /* {name} */; }};\n'
        for name, (bf, ref) in SOURCES.items())
    text = insert_after(text, '/* Begin PBXBuildFile section */\n', build_files)
    refs = ''.join(
        f'\t\t{ref} /* {name} */ = {{isa = PBXFileReference; includeInIndex = 1; lastKnownFileType = sourcecode.swift; path = "{name}"; sourceTree = "<group>"; }};\n'
        for name, (_, ref) in SOURCES.items())
    text = insert_after(text, '/* Begin PBXFileReference section */\n', refs)
    # Group next to WalnutIntegration.
    match = re.search(r'\n\t\t(\w{24}) /\* WalnutIntegration \*/ = \{', text)
    if not match:
        sys.exit('WalnutIntegration group not found')
    walnut_group = match.group(1)
    children = ''.join(f'\t\t\t\t{ref} /* {name} */,\n' for name, (_, ref) in SOURCES.items())
    group = (f'\t\t{GROUP} /* TrioPlusCGMAdapter */ = {{\n\t\t\tisa = PBXGroup;\n\t\t\tchildren = (\n{children}\t\t\t);\n'
             f'\t\t\tname = TrioPlusCGMAdapter;\n\t\t\tpath = TrioPlusCGM/Adapter;\n\t\t\tsourceTree = "<group>";\n\t\t}};\n')
    text = insert_after(text, '/* Begin PBXGroup section */\n', group)
    text = insert_after(text, f'\t\t\t\t{walnut_group} /* WalnutIntegration */,\n', f'\t\t\t\t{GROUP} /* TrioPlusCGMAdapter */,\n')
    # Trio target: frameworks, sources, package products.
    text = insert_after(text, '\t\t\t\tAF6C511D7F38D698E67CE6A5 /* WalnutProtocol in Frameworks */,\n',
                        ''.join(f'\t\t\t\t{bf} /* {name} in Frameworks */,\n' for name, (bf, _) in PRODUCTS.items()))
    text = insert_after(text, '\t\t\t\t5DD11725D69A4856D2B41A2E /* WalnutPumpManager.swift in Sources */,\n',
                        ''.join(f'\t\t\t\t{bf} /* {name} in Sources */,\n' for name, (bf, _) in SOURCES.items()))
    text = insert_after(text, '\t\t\t\tA39E4FDA4662ECAAACD1CF5B /* WalnutProtocol */,\n',
                        ''.join(f'\t\t\t\t{dep} /* {name} */,\n' for name, (_, dep) in PRODUCTS.items()))
    text = insert_after(text, '\t\t\t\t60D20EBBFB9ABAF63584ACD9 /* XCLocalSwiftPackageReference "Walnut" */,\n',
                        f'\t\t\t\t{PKG} /* XCLocalSwiftPackageReference "TrioPlusCGM" */,\n')
    text = insert_after(text, '/* Begin XCLocalSwiftPackageReference section */\n',
                        f'\t\t{PKG} /* XCLocalSwiftPackageReference "TrioPlusCGM" */ = {{\n\t\t\tisa = XCLocalSwiftPackageReference;\n\t\t\trelativePath = TrioPlusCGM;\n\t\t}};\n')
    deps = ''.join(
        f'\t\t{dep} /* {name} */ = {{\n\t\t\tisa = XCSwiftPackageProductDependency;\n\t\t\tpackage = {PKG} /* XCLocalSwiftPackageReference "TrioPlusCGM" */;\n\t\t\tproductName = {name};\n\t\t}};\n'
        for name, (_, dep) in PRODUCTS.items())
    text = insert_after(text, '/* Begin XCSwiftPackageProductDependency section */\n', deps)
    PROJECT.write_text(text)
    print('TrioPlusCGM integrated into Trio.xcodeproj')


if __name__ == '__main__':
    main()
