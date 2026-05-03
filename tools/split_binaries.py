#!/usr/bin/env python3
"""Split the combined ``source.bin`` / ``data.bin`` produced by 64tass into
the per-section binaries that the upstream BeebAsm SAVE directives produce
(ELTA.bin..ELTK.bin, WORDS.bin, IANTOK.bin, LODATA.bin, SHIPS.bin).

64tass with ``--nostart`` emits a flat binary starting at the lowest
address that has actually-emitted bytes. We re-create each upstream
binary by slicing that flat blob on address ranges read from the 64tass
``.lbl`` file, padding with zeros at the front if the section starts below
the binary's base address (e.g. ELTA's first 20 bytes are reserved
zero-page workspace inside the section but live before the first emit).

Each produced file is byte-compared against the upstream reference in
``temp_c64_elite/3-assembled-output/`` and the result is reported.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path


LBL_LINE_RE = re.compile(r'^([A-Za-z_][A-Za-z_0-9]*)\s*=\s*\$([0-9a-fA-F]+)\b')


def read_labels(path: Path) -> dict[str, int]:
    """Parse a 64tass ``.lbl`` file. Return label -> integer address."""
    out: dict[str, int] = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        m = LBL_LINE_RE.match(line.strip())
        if m:
            out[m.group(1)] = int(m.group(2), 16)
    return out


# A 64tass listing emit line looks like one of:
#   '.1d14\ta9 80\t\t...'   (instruction emit -- '.' prefix)
#   '>0700\t4c\t\t...'      (data emit -- '>' prefix)
# i.e. either prefix, hex address, tab, then at least one pair of hex
# digits (the emitted bytes). Lines that just declare a label have only
# the prefix-and-address (no hex bytes after), so this regex skips them.
_LST_EMIT_LINE_RE = re.compile(r'^[.>]([0-9a-fA-F]+)\t[0-9a-fA-F]{2}\b')


def detect_base_address_from_lst(lst_path: Path) -> int:
    """Scan a 64tass listing (-L) for the first line that emits at least
    one byte. That is the lowest address actually emitted into the output
    binary, which is the address corresponding to file-offset 0 in the
    --nostart blob."""
    for line in lst_path.read_text(encoding='utf-8', errors='replace').splitlines():
        m = _LST_EMIT_LINE_RE.match(line)
        if m:
            return int(m.group(1), 16)
    raise RuntimeError(f'no emit-address line found in {lst_path}')


def slice_section(blob: bytes, base: int, start: int, length: int) -> bytes:
    """Return the bytes for [start, start+length). Pad with zeros at the
    front if start < base, since BeebAsm's SAVE includes the un-emitted
    leading region of the section as zero-fill."""
    if start < base:
        leading_zeros = base - start
        if length <= leading_zeros:
            return b'\x00' * length
        return b'\x00' * leading_zeros + blob[: length - leading_zeros]
    offset = start - base
    return blob[offset : offset + length]


# Section spec: (output_filename, label_for_start, expected_size_or_None,
# label_for_end_or_None). Either expected_size or end_label must be set.
# 'size_from_upstream' means we look the size up from the reference file
# (used when the BeebAsm P% boundary doesn't survive into our .lbl).
# BeebAsm's SAVE specifies an explicit END address (P% at the time of the
# SAVE), so each upstream binary stops at that address. In our 64tass
# build we sometimes have zero-fill GAP bytes between one section's end
# and the next section's start (e.g. after an ORG that jumps a few bytes
# forward); those gap bytes belong to neither section. Using the
# upstream size as the boundary avoids capturing them.
SOURCE_SECTIONS = [
    ('ELTA.bin', 'CODE_pct',   'upstream', None),
    ('ELTB.bin', 'CODE_B_pct', 'upstream', None),
    ('ELTC.bin', 'CODE_C_pct', 'upstream', None),
    ('ELTD.bin', 'CODE_D_pct', 'upstream', None),
    ('ELTE.bin', 'CODE_E_pct', 'upstream', None),
    ('ELTF.bin', 'CODE_F_pct', 'upstream', None),
    ('ELTG.bin', 'CODE_G_pct', 'upstream', None),
    ('ELTH.bin', 'CODE_H_pct', 'upstream', None),
    ('ELTI.bin', 'CODE_I_pct', 'upstream', None),
    ('ELTJ.bin', 'CODE_J_pct', 'upstream', None),
    ('ELTK.bin', 'CODE_K_pct', 'upstream', None),
]

DATA_SECTIONS = [
    # WORDS sits at the start of the assembled blob.
    ('WORDS.bin',  'WORDS',          'upstream', None),
    # IANTOK ends at the 'endian' label that the upstream uses for that
    # SAVE's P%.
    ('IANTOK.bin', 'IANTOK',         None,       'endian'),
    # LODATA starts at CODE% and the upstream binary's size tells us
    # where it ends.
    ('LODATA.bin', 'CODE_pct',       'upstream', None),
    ('SHIPS.bin',  'CODE_SHIPS_pct', 'upstream', None),
]


def split_one(blob: bytes, lbl: dict[str, int], sections, ref_dir: Path,
              out_dir: Path, label: str, base: int) -> tuple[int, int]:
    """Return (matched_count, total_count)."""

    matched = 0
    total = 0
    for name, start_label, size_or_marker, end_label in sections:
        start = lbl[start_label]
        if size_or_marker == 'upstream':
            ref_path = ref_dir / name
            length = ref_path.stat().st_size
        else:
            length = lbl[end_label] - start
        section = slice_section(blob, base, start, length)
        out_path = out_dir / name
        out_path.write_bytes(section)

        ref = (ref_dir / name).read_bytes() if (ref_dir / name).exists() else None
        total += 1
        if ref is None:
            note = '(no upstream reference)'
        elif ref == section:
            matched += 1
            note = 'OK (byte-for-byte match)'
        else:
            diff_at = next((i for i, (a, b) in enumerate(zip(ref, section))
                            if a != b), min(len(ref), len(section)))
            note = (f'DIFFERS at offset {diff_at} '
                    f'(ours {len(section)}B, upstream {len(ref)}B)')
        print(f'  [{label}] {name:<12} '
              f'@${start:04x}+{length:5d}B  {note}')
    return matched, total


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser()
    p.add_argument('--repo-root', default=str(Path(__file__).resolve().parent.parent))
    args = p.parse_args(argv)

    repo = Path(args.repo_root)
    target = repo / 'target'
    ref_dir = repo / 'temp_c64_elite' / '3-assembled-output'

    src_blob = (target / 'source.bin').read_bytes()
    src_lbl = read_labels(target / 'source.lbl')
    src_base = detect_base_address_from_lst(target / 'source.lst')

    data_blob = (target / 'data.bin').read_bytes()
    data_lbl = read_labels(target / 'data.lbl')
    data_base = detect_base_address_from_lst(target / 'data.lst')

    print(f'  source.bin base = ${src_base:04x}')
    print(f'  data.bin   base = ${data_base:04x}')

    m1, t1 = split_one(src_blob, src_lbl, SOURCE_SECTIONS, ref_dir, target,
                       'source', src_base)
    m2, t2 = split_one(data_blob, data_lbl, DATA_SECTIONS, ref_dir, target,
                       'data', data_base)

    matched = m1 + m2
    total = t1 + t2
    print(f'\n  split: {matched}/{total} sections match upstream byte-for-byte')
    return 0 if matched == total else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
