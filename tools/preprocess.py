#!/usr/bin/env python3
"""BeebAsm -> 64tass source preprocessor for the C64 Elite source.

Reads files from temp_c64_elite/1-source-files/main-sources/ and writes
converted versions into src/generated/.

Conversion strategy (incremental; extended as new files are tackled):

* Identifiers ending in '%' (BBC-BASIC integer vars) -> '%' stripped.
* MACRO/ENDMACRO -> .macro/.endm, IF/ELIF/ELSE/ENDIF -> dotted forms,
  EQUB/EQUW/EQUD/EQUS -> .byte/.word/.dword/.text, INCBIN -> .binary,
  INCLUDE -> .include, ORG -> '* = ', SKIP -> '* = * + '.
* Word operators OR/AND/EOR/NOT/MOD/DIV -> bitwise/arith equivalents.
* TRUE/FALSE constants supplied as -1/0 in a prelude file.
* Single '=' inside .if / .elsif conditionals -> '==' (BBC equality).
* '.label' lines -> 'label:'.
* PRINT / SAVE / ASSERT / CLEAR / GUARD / MAPCHAR -> commented out
  (they are BeebAsm build-time directives without 64tass equivalents).
* SPRITE2 / SPRITE4 macro definitions are dropped; their invocations
  are expanded inline into precomputed .byte sequences. Pure-source
  fidelity is preserved -- the pixel-art string is still the editable
  representation in src/generated/.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# ---------------------------------------------------------------------------
# Sprite-macro expansion
# ---------------------------------------------------------------------------

def expand_sprite2(pixel_row: str) -> list[int]:
    """Expand a SPRITE2 macro call to 3 bytes (8 pixels per byte, 1 bit/pixel)."""
    out: list[int] = []
    for byte_idx in range(3):
        byte_val = 0
        for bit in range(8):
            ch_idx = byte_idx * 8 + bit
            if ch_idx < len(pixel_row) and pixel_row[ch_idx] == 'X':
                byte_val |= 1 << (7 - bit)
        out.append(byte_val)
    return out


def expand_sprite4(pixel_row: str) -> list[int]:
    """Expand a SPRITE4 macro call to 3 bytes (4 pixels per byte, 2 bits/pixel)."""
    out: list[int] = []
    for byte_idx in range(3):
        byte_val = 0
        for px in range(4):
            ch_idx = byte_idx * 4 + px
            if ch_idx < len(pixel_row):
                ch = pixel_row[ch_idx]
                bits = {'/': 0b01, '*': 0b10, '@': 0b11}.get(ch, 0b00)
                byte_val |= bits << ((3 - px) * 2)
        out.append(byte_val)
    return out


# ---------------------------------------------------------------------------
# Token-level rewrites (run on each line, in order)
# ---------------------------------------------------------------------------

# An identifier that BBC BASIC marks integer with a trailing '%'.
# We strip the '%'. The lookahead avoids touching binary literals like '%01010101'
# or modulo expressions: those have a digit (or operator) immediately before '%',
# not an identifier character.
PCT_IDENT_RE = re.compile(r'\b([A-Za-z_][A-Za-z_0-9]*)%')

# 64tass treats identifiers that start with a single underscore as
# "cheap local" labels: they are scoped to the nearest enclosing global
# label. The Elite source uses leading underscores for build-config flags
# (_VARIANT, _GMA_RELEASE, etc.) which need to remain visible across the
# whole translation unit. We rewrite each occurrence by dropping the
# leading '_' so 64tass treats them as ordinary global symbols.
LEADING_USCORE_IDENT_RE = re.compile(r'(?<![A-Za-z_0-9])_([A-Z][A-Z_0-9]+)\b')

# Word-operators that need rewriting. Boundary-anchored so identifiers like
# 'WORD' or 'AND_FLAG' are not damaged.
#
# We map BBC's bitwise OR/AND/EOR to 64tass's logical-or-friendly forms.
# Critically, BBC and 64tass disagree on operator precedence: 64tass binds '&'
# tighter than '<='/'>='/'==' (C precedence), so 'a >= 0 & a <= 95' would
# parse as 'a >= (0 & a) <= 95' and silently mis-evaluate. Using '&&' / '||'
# gives the lower precedence we need for these boolean expressions, and the
# truthy/falsy result is still usable in '.if'.
#
# AND and EOR also happen to be 6502 instruction mnemonics, so we only apply
# those rewrites in expression contexts -- i.e. only when they are NOT the
# first non-whitespace token on the line. The mnemonic case (`AND #$F8`,
# `EOR ZP`) appears at line-start.
WORD_OPS_ANYWHERE = [
    (re.compile(r'\bOR\b'),  '|'),
    (re.compile(r'\bMOD\b'), '%'),
    (re.compile(r'\bDIV\b'), '/'),
    (re.compile(r'\bNOT\b'), '~'),
]
WORD_OPS_EXPR_ONLY = [
    (re.compile(r'\bAND\b'), '&'),
    (re.compile(r'\bEOR\b'), '^'),
]
# Distinguishes mnemonic-at-line-start from operator-in-expression.
LINE_STARTS_WITH_MNEMONIC_RE = re.compile(r'^\s*(AND|EOR)\b')

# 6502 / 65C02 / 45GS02 instruction mnemonics. With 64tass's --case-sensitive
# option (which we need so Elite's case-distinct labels like 'M' / 'm' don't
# collide), keywords -- including mnemonics -- must be lowercase.
MNEMONICS = {
    # 6502 standard
    'ADC', 'AND', 'ASL', 'BCC', 'BCS', 'BEQ', 'BIT', 'BMI', 'BNE', 'BPL',
    'BRK', 'BVC', 'BVS', 'CLC', 'CLD', 'CLI', 'CLV', 'CMP', 'CPX', 'CPY',
    'DEC', 'DEX', 'DEY', 'EOR', 'INC', 'INX', 'INY', 'JMP', 'JSR', 'LDA',
    'LDX', 'LDY', 'LSR', 'NOP', 'ORA', 'PHA', 'PHP', 'PLA', 'PLP', 'ROL',
    'ROR', 'RTI', 'RTS', 'SBC', 'SEC', 'SED', 'SEI', 'STA', 'STX', 'STY',
    'TAX', 'TAY', 'TSX', 'TXA', 'TXS', 'TYA',
    # 65C02 / 65CE02 / 45GS02 additions used by the MEGA65
    'BRA', 'PHX', 'PHY', 'PLX', 'PLY', 'STZ', 'TRB', 'TSB', 'BBR0', 'BBR1',
    'BBR2', 'BBR3', 'BBR4', 'BBR5', 'BBR6', 'BBR7', 'BBS0', 'BBS1', 'BBS2',
    'BBS3', 'BBS4', 'BBS5', 'BBS6', 'BBS7', 'RMB0', 'RMB1', 'RMB2', 'RMB3',
    'RMB4', 'RMB5', 'RMB6', 'RMB7', 'SMB0', 'SMB1', 'SMB2', 'SMB3', 'SMB4',
    'SMB5', 'SMB6', 'SMB7', 'STP', 'WAI', 'INW', 'DEW', 'ASW', 'ROW', 'CPZ',
    'INZ', 'DEZ', 'TAZ', 'TZA', 'TYS', 'TSY', 'PHZ', 'PLZ', 'TAB', 'TBA',
    'NEG', 'MAP', 'EOM', 'AUG', 'JSL', 'RTL', 'RTN',
}
MNEMONIC_AT_LINE_START_RE = re.compile(
    r'^(\s+)(' + '|'.join(sorted(MNEMONICS, key=len, reverse=True)) + r')\b')

# BBC-BASIC built-in functions used in expressions.
LO_RE = re.compile(r'\bLO\s*\(')
HI_RE = re.compile(r'\bHI\s*\(')

# BeebAsm provides P% as the current program counter and O% as the current
# output pointer. 64tass uses '*' for both. Apply BEFORE the generic %-suffix
# stripping so that 'P%+4' becomes '*+4', not 'P+4' (P is a 64tass register).
PCT_PC_RE = re.compile(r'\bP%')
PCT_OUT_RE = re.compile(r'\bO%')

# Directive replacements that anchor at the start of the line (after optional
# leading whitespace). BeebAsm directives are case-sensitive uppercase here.
DIRECTIVE_RES = [
    (re.compile(r'^(\s*)INCLUDE\b'),  r'\1.include'),
    (re.compile(r'^(\s*)INCBIN\b'),   r'\1.binary'),
    (re.compile(r'^(\s*)EQUB\b'),     r'\1.byte'),
    (re.compile(r'^(\s*)EQUW\b'),     r'\1.word'),
    (re.compile(r'^(\s*)EQUD\b'),     r'\1.dword'),
    (re.compile(r'^(\s*)EQUS\b'),     r'\1.text'),
    (re.compile(r'^(\s*)ORG\s+'),     r'\1* = '),
    (re.compile(r'^(\s*)SKIP\s+'),    r'\1* = * + '),
    (re.compile(r'^(\s*)IF\b'),       r'\1.if'),
    (re.compile(r'^(\s*)ELIF\b'),     r'\1.elsif'),
    (re.compile(r'^(\s*)ELSE\b'),     r'\1.else'),
    (re.compile(r'^(\s*)ENDIF\b'),    r'\1.endif'),
]

# Build-time-only directives that have no clean 64tass equivalent.
# We comment them out rather than drop them, so the converted source
# still matches the upstream line numbers fairly closely.
COMMENT_OUT_RES = [
    re.compile(r'^(\s*)(PRINT|SAVE|ASSERT|CLEAR|GUARD|MAPCHAR|PUTFILE|PUTTEXT|PUTBASIC)\b'),
]

# Match an MACRO header like 'MACRO NAME a, b, c'.
MACRO_RE = re.compile(r'^(\s*)MACRO\s+([A-Za-z_][A-Za-z_0-9]*)(\s*.*)$')

# Match an ENDMACRO header.
ENDMACRO_RE = re.compile(r'^(\s*)ENDMACRO\b')

# A BeebAsm '.label' definition (line begins with '.identifier').
DOT_LABEL_RE = re.compile(r'^(\s*)\.([A-Za-z_][A-Za-z_0-9]*%?)\s*(;.*)?$')

# A SPRITE2 / SPRITE4 macro invocation with a quoted pixel-art string.
SPRITE2_INVOKE_RE = re.compile(r'^(\s*)SPRITE2\s+"([^"]*)"\s*(;.*)?$')
SPRITE4_INVOKE_RE = re.compile(r'^(\s*)SPRITE4\s+"([^"]*)"\s*(;.*)?$')

# When we hit a MACRO definition we need to drop everything up to the matching
# ENDMACRO. The SPRITE2 / SPRITE4 macro families are the only ones the current
# files use, and we expand their invocations inline above; for any other macro
# we'd carry the body through with .macro / .endm.
DROPPED_MACROS = {'SPRITE2', 'SPRITE2_BYTE', 'SPRITE4', 'SPRITE4_BYTE'}


def rewrite_identifiers(line: str) -> str:
    # P% (BeebAsm program counter) and O% (output pointer) -> * before the
    # generic %-suffix stripping turns them into 'P' / 'O' (P is a 64tass
    # register name and would be misparsed).
    line = PCT_PC_RE.sub('*', line)
    line = PCT_OUT_RE.sub('*', line)
    line = PCT_IDENT_RE.sub(r'\1_pct', line)
    line = LEADING_USCORE_IDENT_RE.sub(r'\1', line)
    return line


def rewrite_word_ops(line: str) -> str:
    for pat, repl in WORD_OPS_ANYWHERE:
        line = pat.sub(repl, line)
    if not LINE_STARTS_WITH_MNEMONIC_RE.match(line):
        for pat, repl in WORD_OPS_EXPR_ONLY:
            line = pat.sub(repl, line)
    line = LO_RE.sub('<(', line)
    line = HI_RE.sub('>(', line)
    return line


_OPERAND_REGISTER_RE = re.compile(r',\s*([XYZAS])\b')
_ACCUMULATOR_OPCODE_RE = re.compile(
    r'^(\s+)(asl|lsr|rol|ror|inc|dec|neg)(\s+)(A)(\s*)(;.*)?$', re.IGNORECASE)


def rewrite_mnemonic_lowercase(line: str) -> str:
    """Lowercase 6502/45GS02 instruction mnemonics at line-start. Required
    when 64tass is run with --case-sensitive, since keywords (mnemonics and
    directives) must be lowercase in that mode.

    On instruction lines we also lowercase register references in operands:
    ',X' / ',Y' / ',Z' / ',A' / ',S' for indexed/stack-relative addressing
    modes, and the standalone 'A' for accumulator-target opcodes like
    'ASL A', 'LSR A', etc."""
    m = MNEMONIC_AT_LINE_START_RE.match(line)
    if not m:
        return line
    indent, mnem = m.group(1), m.group(2).lower()
    rest = line[m.end():]
    # Lowercase register names in indexed/stack-relative operands.
    rest = _OPERAND_REGISTER_RE.sub(lambda mr: ',' + mr.group(1).lower(), rest)
    new_line = f'{indent}{mnem}{rest}'
    # Accumulator-implied opcodes (ASL A, LSR A, ROL A, ROR A).
    am = _ACCUMULATOR_OPCODE_RE.match(new_line)
    if am:
        i, mn, sp1, _a, sp2, comment = am.groups()
        comment = comment or ''
        new_line = f'{i}{mn}{sp1}a{sp2}{comment}'
    return new_line


def rewrite_directives(line: str) -> str:
    for pat, repl in DIRECTIVE_RES:
        new = pat.sub(repl, line)
        if new is not line:
            return new
    return line


def rewrite_comment_out(line: str) -> str | None:
    for pat in COMMENT_OUT_RES:
        if pat.match(line):
            return ';' + line
    return None


def rewrite_dot_label(line: str) -> str | None:
    m = DOT_LABEL_RE.match(line)
    if not m:
        return None
    indent, name, comment = m.groups()
    # Match the rename rule applied to identifier references (`%` -> `_pct`)
    # so that label definitions and uses stay consistent across files.
    if name.endswith('%'):
        name = name[:-1] + '_pct'
    suffix = (' ' + comment) if comment else ''
    return f'{name}:{suffix}'


def rewrite_include_path(line: str) -> str:
    """Rewrite '.include "<dir>/<file>"' to '.include "<file>"' so converted
    files reference siblings rather than the original BeebAsm tree."""
    m = re.match(r'^(\s*\.include\s+)"([^"]+)"(.*)$', line)
    if not m:
        return line
    prefix, path, tail = m.groups()
    return f'{prefix}"{Path(path).name}"{tail}'


# Binary files that we re-assemble ourselves from converted source. References
# in elite-loader.asm (etc.) to these names get remapped to our build output
# instead of the upstream pre-assembled copy.
LOCALLY_BUILT_BINARIES = {
    'SPRITE.bin': '../../target/sprite.bin',
}


def rewrite_binary_path(line: str) -> str:
    """Rewrite '.binary "<bbcasm-path>"' to point at the upstream tree at
    temp_c64_elite/ (or, for files we generate ourselves, at target/).
    The original paths assume cwd is the BeebAsm project root; from
    src/generated/ we need '../../...' prefixes."""
    m = re.match(r'^(\s*\.binary\s+)"([^"]+)"(.*)$', line)
    if not m:
        return line
    prefix, path, tail = m.groups()
    name = Path(path).name
    if name in LOCALLY_BUILT_BINARIES:
        new_path = LOCALLY_BUILT_BINARIES[name]
    elif path.startswith('1-source-files/') or path.startswith('3-assembled-output/'):
        new_path = '../../temp_c64_elite/' + path
    else:
        new_path = path
    return f'{prefix}"{new_path}"{tail}'


_ASSIGNMENT_HEAD_RE = re.compile(r'^\s*([A-Za-z_][A-Za-z_0-9]*%?|\*)\s*=(?!=)')


_OPERAND = (r"(?:\\?\b[A-Za-z_][A-Za-z_0-9]*\b"   # identifier (with optional macro-arg backslash)
            r"|\$[0-9A-Fa-f]+"                     # hex literal
            r"|\b\d+\b"                            # decimal literal
            r"|'[^']'"                             # single-char literal
            r"|\"[^\"]*\")"                        # string literal
            )
_COMPARISON_RE = re.compile(rf'({_OPERAND})\s*(==|!=|<=|>=|<(?!<)|>(?!>))\s*({_OPERAND})')


def parenthesize_comparisons_in_if(line: str) -> str:
    """In '.if' / '.elsif' lines, wrap each comparison sub-expression in
    explicit parens. BBC's `AND` / `OR` had lower precedence than `==`/`<`/
    `>`, so `IF a >= 0 AND a <= 95` worked correctly. After we rewrite to
    64tass syntax `(.if a >= 0 & a <= 95)`, the C-style precedence makes
    `&` bind tighter than `>=`, silently mis-parsing the expression as
    `a >= (0 & a) <= 95`. Adding parens around each comparison restores
    BBC behaviour without changing any operand semantics.
    """
    m = re.match(r'^(\s*)(\.if|\.elsif)\b(.*)$', line)
    if not m:
        return line
    indent, kw, expr = m.groups()
    new_expr = _COMPARISON_RE.sub(lambda mm: f'({mm.group(0)})', expr)
    return f'{indent}{kw}{new_expr}'


def rewrite_equality(line: str) -> str:
    """BeebAsm uses bare '=' for both assignment and equality. 64tass uses '='
    for assignment and '==' for equality.

    Rule:
      * Lines that start with 'LABEL =' have one assignment '=' (the first
        one). Any subsequent '=' on the line is an equality test and gets
        rewritten to '=='.
      * All other lines (including '.if expr', '.elsif expr', and bodies of
        macros) treat every bare '=' as equality and rewrite all of them.

    We never touch '==', '<=', '>=', '!=' because those already mean what
    they mean in both BeebAsm and 64tass.
    """
    # Strip a trailing comment so we don't accidentally rewrite '=' inside
    # comment text. We add the comment back at the end.
    code, sep, comment = line.partition(';')
    has_assignment = bool(_ASSIGNMENT_HEAD_RE.match(code))

    out: list[str] = []
    seen_first_eq = False
    in_string: str | None = None        # the quote character we're inside, or None
    i = 0
    while i < len(code):
        ch = code[i]
        prev = code[i - 1] if i > 0 else ''
        nxt = code[i + 1] if i + 1 < len(code) else ''
        # Track entering / leaving string and char literals so we don't rewrite
        # the '=' inside e.g. EQUS "=" or '\\='.
        if in_string is None:
            if ch in ('"', "'"):
                in_string = ch
                out.append(ch)
                i += 1
                continue
        else:
            out.append(ch)
            if ch == in_string and prev != '\\':
                in_string = None
            i += 1
            continue
        if ch == '=' and nxt != '=' and prev not in '=<>!:':
            if has_assignment and not seen_first_eq:
                out.append('=')  # the assignment, leave alone
                seen_first_eq = True
            else:
                out.append('==')
        else:
            out.append(ch)
        i += 1
    return ''.join(out) + (sep + comment if sep else '')


# ---------------------------------------------------------------------------
# Main converter
# ---------------------------------------------------------------------------

def convert(text: str) -> str:
    """Run BeebAsm -> 64tass conversion over a whole file."""
    lines = text.splitlines()
    out: list[str] = []
    i = 0
    for_depth = 0  # nested '.for' depth in the OUTPUT (post-conversion)
    while i < len(lines):
        line = lines[i]
        rstripped = line.rstrip()

        # SPRITE2 / SPRITE4 invocations -> inline .byte data.
        m = SPRITE2_INVOKE_RE.match(rstripped)
        if m:
            indent, pixels, comment = m.group(1), m.group(2), m.group(3) or ''
            comment = (' ' + comment) if comment else ''
            bytes_ = expand_sprite2(pixels)
            byte_str = ', '.join(f'${b:02X}' for b in bytes_)
            out.append(f'{indent}.byte {byte_str}{comment}')
            i += 1
            continue

        m = SPRITE4_INVOKE_RE.match(rstripped)
        if m:
            indent, pixels, comment = m.group(1), m.group(2), m.group(3) or ''
            comment = (' ' + comment) if comment else ''
            bytes_ = expand_sprite4(pixels)
            byte_str = ', '.join(f'${b:02X}' for b in bytes_)
            out.append(f'{indent}.byte {byte_str}{comment}')
            i += 1
            continue

        # MACRO blocks: drop entirely if in DROPPED_MACROS, else carry through
        # using 64tass .macro / .endm syntax.
        m = MACRO_RE.match(rstripped)
        if m:
            indent, name, rest = m.group(1), m.group(2), m.group(3)
            # Find the matching ENDMACRO.
            j = i + 1
            depth = 1
            while j < len(lines) and depth > 0:
                if MACRO_RE.match(lines[j].rstrip()):
                    depth += 1
                elif ENDMACRO_RE.match(lines[j].rstrip()):
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            if name in DROPPED_MACROS:
                out.append(f';{indent}MACRO {name}{rest}  -- expanded inline by tools/preprocess.py')
                for k in range(i + 1, j + 1):
                    out.append(';' + lines[k])
            else:
                # Parse the macro parameter list so we can rewrite references
                # to it inside the body as 64tass-style '\name' captures.
                params = _parse_macro_params(rest)
                out.append(f'{indent}{name} .macro{rest}')
                for k in range(i + 1, j):
                    out.append(_rewrite_line(lines[k], macro_params=params))
                out.append(f'{indent}.endm')
            i = j + 1
            continue

        rewritten = _rewrite_line(line, rebind_assignments=for_depth > 0)
        out.append(rewritten)
        # Adjust loop depth based on the rewritten line so it matches the
        # output we're producing.
        stripped = rewritten.strip()
        if stripped.startswith('.for '):
            for_depth += 1
        elif stripped == '.next' or stripped.startswith('.next '):
            if for_depth > 0:
                for_depth -= 1
        i += 1
    return '\n'.join(out) + '\n'


_LABEL_ASSIGN_INDENT_RE = re.compile(r'^(\s+)([A-Za-z_][A-Za-z_0-9]*%?)(\s*=(?!=))')


def rewrite_label_assignment_indent(line: str) -> str:
    """64tass treats indented 'LABEL = expr' lines inconsistently -- some
    versions accept them, others silently skip the symbol definition. Pull
    the label flush-left (preserving any column padding before the '=' so
    the source still reads neatly)."""
    m = _LABEL_ASSIGN_INDENT_RE.match(line)
    if not m:
        return line
    leading, name, tail_rest = m.group(1), m.group(2), m.group(3)
    # Reflow: drop leading indent, keep label, recover any padding after the
    # original indent so the '=' sits in roughly the same column.
    pad = ' ' * max(0, len(leading) - 1)
    return f'{name}{pad}{tail_rest}{line[m.end():]}'


def _parse_macro_params(rest: str) -> list[str]:
    """Pull parameter names out of the trailing portion of a 'MACRO NAME ...'
    header. Comments and trailing whitespace are stripped. Empty list if the
    macro takes no parameters."""
    rest = rest.split(';', 1)[0].strip()
    if not rest:
        return []
    return [p.strip() for p in rest.split(',') if p.strip()]


def rewrite_macro_param_refs(line: str, params: list[str]) -> str:
    """Inside a 64tass macro body, references to the parameters need a '\\'
    prefix. We do a word-boundary substitution per parameter."""
    for p in params:
        line = re.sub(rf'\b{re.escape(p)}\b', r'\\' + p, line)
    return line


# BBC BASIC predefined constants. We rewrite TRUE/FALSE to the numeric
# values -1/0 (BBC convention) rather than 64tass's boolean keywords
# 'true'/'false' -- the latter are a distinct type, so '~true' is treated
# specially and does NOT give us 0 (the BBC-bitwise-NOT-of-TRUE result we
# need for 'NOT(USA%)' to fold correctly). With TRUE=-1, '~TRUE = 0'
# matches BBC behaviour. PI does still map to 64tass's 'pi'.
BBC_KEYWORD_MAP = {
    'TRUE':  '-1',
    'FALSE': '0',
    'PI':    'pi',
}
BBC_KEYWORD_RES = [(re.compile(rf'\b{name}\b'), repl)
                   for name, repl in BBC_KEYWORD_MAP.items()]


def rewrite_bbc_keywords(line: str) -> str:
    for pat, repl in BBC_KEYWORD_RES:
        line = pat.sub(repl, line)
    return line


# BBC BASIC built-in math functions and their 64tass equivalents. Most just
# differ in case; a few are spelled differently (ATN -> atan, ASN -> asin,
# ACS -> acos, SQR -> sqrt, LN -> log, LOG -> log10).
BBC_FN_MAP = {
    'ABS': 'abs',
    'INT': 'int',
    'SGN': 'sign',
    'SQR': 'sqrt',
    'SIN': 'sin',
    'COS': 'cos',
    'TAN': 'tan',
    'ASN': 'asin',
    'ACS': 'acos',
    'ATN': 'atan',
    'EXP': 'exp',
    'LN':  'log',
    'LOG': 'log10',
}
BBC_FN_RES = [(re.compile(rf'\b{name}\s*\('), repl + '(')
              for name, repl in BBC_FN_MAP.items()]


_TRIG_FN_RE = re.compile(r'\b(sin|cos|tan|atan|asin|acos|sqrt|exp|log|log10)\(')
_INT_DIVISOR_RE = re.compile(r'(/\s*)(\d+)\b(?!\.)')


def rewrite_bbc_functions(line: str) -> str:
    for pat, repl in BBC_FN_RES:
        line = pat.sub(repl, line)
    # BBC BASIC's '/' is floating-point division. After the preprocessor
    # rewrites BBC trig calls to 64tass form, any integer-literal divisor
    # left in the same line silently turns the expression into integer
    # division, since 64tass has no float-context inference. The trig
    # tables in elite-data.asm rely on FP math (e.g. 'I% / 64' for an angle
    # in [0,1)), so we float-promote integer divisors on lines that call
    # a trig/exp/log function.
    if _TRIG_FN_RE.search(line):
        line = _INT_DIVISOR_RE.sub(r'\g<1>\g<2>.0', line)
    return line


# BeebAsm FOR/NEXT compile-time loops. BBC uses 'FOR var, start, end' with
# end inclusive, optionally followed by ', step'. 64tass uses C-style
# '.for var = start, var <= end, var += step' ... '.next'.
FOR_RE = re.compile(r'^(\s*)FOR\s+([A-Za-z_][A-Za-z_0-9]*%?)\s*,\s*([^,;]+),\s*([^,;]+?)(?:\s*,\s*([^;]+?))?\s*(;.*)?$')
NEXT_RE = re.compile(r'^(\s*)NEXT\b\s*(;.*)?$')


def rewrite_for(line: str) -> str | None:
    m = FOR_RE.match(line)
    if not m:
        return None
    indent, var, start, end, step, comment = m.groups()
    # Apply the same '%' -> '_pct' rename used for identifier references so
    # that the loop variable name matches references inside the loop body.
    if var.endswith('%'):
        var = var[:-1] + '_pct'
    step = (step or '1').strip()
    # Pre-rewrite the bounds expressions: any '%'-suffixed identifier or BBC
    # operator inside the bounds gets translated the same way the rest of the
    # file does. We use the inner pipeline for consistency.
    start = _rewrite_expr(start.strip())
    end = _rewrite_expr(end.strip())
    step = _rewrite_expr(step)
    suffix = (' ' + comment) if comment else ''
    return f'{indent}.for {var} = {start}, {var} <= {end}, {var} += {step}{suffix}'


def _rewrite_expr(expr: str) -> str:
    """Apply expression-level conversions (operator words, BBC functions,
    identifier-suffix stripping) to a sub-expression."""
    expr = rewrite_word_ops(expr)
    expr = rewrite_bbc_functions(expr)
    expr = PCT_PC_RE.sub('*', expr)
    expr = PCT_OUT_RE.sub('*', expr)
    expr = PCT_IDENT_RE.sub(r'\1', expr)
    expr = LEADING_USCORE_IDENT_RE.sub(r'\1', expr)
    return expr


def rewrite_next(line: str) -> str | None:
    m = NEXT_RE.match(line)
    if not m:
        return None
    indent, comment = m.groups()
    suffix = (' ' + comment) if comment else ''
    return f'{indent}.next{suffix}'


def _rewrite_line(line: str, macro_params: list[str] | None = None,
                  rebind_assignments: bool = False) -> str:
    # Comment-out directive?
    co = rewrite_comment_out(line)
    if co is not None:
        return co
    # FOR / NEXT compile-time loops.
    fr = rewrite_for(line)
    if fr is not None:
        return fr
    nr = rewrite_next(line)
    if nr is not None:
        return nr
    # BeebAsm '.label' line.
    dl = rewrite_dot_label(line)
    if dl is not None:
        return dl
    # Generic rewrites.
    line = rewrite_directives(line)
    line = rewrite_include_path(line)
    line = rewrite_binary_path(line)
    line = rewrite_equality(line)
    line = parenthesize_comparisons_in_if(line)
    line = rewrite_word_ops(line)
    line = rewrite_bbc_functions(line)
    line = rewrite_bbc_keywords(line)
    line = rewrite_identifiers(line)
    line = rewrite_label_assignment_indent(line)
    line = rewrite_mnemonic_lowercase(line)
    if rebind_assignments:
        line = _rebind_assignment(line)
    if macro_params:
        line = rewrite_macro_param_refs(line, macro_params)
    return line


_REBIND_RE = re.compile(r'^(\s*)([A-Za-z_][A-Za-z_0-9]*)(\s*)=(?!=)')


def _rebind_assignment(line: str) -> str:
    """Inside a '.for' loop, '=' silently re-defining a symbol on every
    iteration is an error in 64tass. Use ':=' (rebind) instead so each
    iteration replaces the previous binding.

    We only rewrite first-on-line single '=' assignments where the lvalue
    is a plain identifier; PC moves (* = ...) and equality tests are
    untouched."""
    return _REBIND_RE.sub(lambda m: f'{m.group(1)}{m.group(2)}{m.group(3)}:=', line, count=1)


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser()
    p.add_argument('--src-root', default='temp_c64_elite/1-source-files/main-sources')
    p.add_argument('--out-root', default='src/generated')
    p.add_argument('files', nargs='*',
                   help='Bare names of files to convert (e.g. elite-sprites.asm).')
    args = p.parse_args(argv)

    repo_root = Path(__file__).resolve().parent.parent
    src_root = repo_root / args.src_root
    out_root = repo_root / args.out_root
    out_root.mkdir(parents=True, exist_ok=True)

    files = args.files or [
        'elite-build-options.asm',
        'elite-sprites.asm',
        'elite-loader.asm',
        'elite-data.asm',
        'elite-source.asm',
    ]

    for name in files:
        src = src_root / name
        dst = out_root / name
        text = src.read_text(encoding='utf-8')
        converted = convert(text)
        header = (
            f'; AUTO-GENERATED by tools/preprocess.py from {args.src_root}/{name}\n'
            f'; Do not edit by hand. Edit the upstream BeebAsm source instead.\n\n'
        )
        dst.write_text(header + converted, encoding='utf-8')
        print(f'  {name}: {len(text.splitlines())} lines -> {dst}')

    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
