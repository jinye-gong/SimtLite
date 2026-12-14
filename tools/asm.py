#!/usr/bin/env python3
"""Assembler for the SimtLite SIMT ISA.

Instruction word layout, MSB to LSB:
    op[31:28] rd[27:24] rs1[23:20] rs2[19:16] imm[15:0]

`imm` is a signed 16-bit value. For LD/ST it is a word offset added to the
base register. For IFNZ/ELSE/JMP it is a PC-relative offset in instruction
words: target = PC + 1 + imm.

Integer constants for LD/ST offsets can be defined with -D NAME=VALUE.
"""

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

OP_TID = 0x0
OP_ADD = 0x1
OP_LD = 0x2
OP_ST = 0x3
OP_IFNZ = 0x4
OP_ELSE = 0x5
OP_JOIN = 0x6
OP_JMP = 0x7
OP_HALT = 0xF

MNEMONICS = {"tid", "add", "ld", "st", "ifnz", "else", "join", "jmp", "halt"}

LABEL_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
LABEL_DEF_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$")
REGISTER_RE = re.compile(r"^[rR](\d+)$")
MEMORY_RE = re.compile(r"^\[\s*[rR](\d+)\s*(?:([+-])\s*(.+?))?\s*\]$")
INTEGER_RE = re.compile(r"^[+-]?(?:0[xX][0-9a-fA-F]+|\d+)$")

REGISTER_COUNT = 16
IMM_MIN = -(1 << 15)
IMM_MAX = (1 << 15) - 1


class AsmError(Exception):
    """Assembly error with source location."""

    def __init__(self, filename, line_no, message):
        location = f"{filename}:{line_no}" if line_no else filename
        super().__init__(f"{location}: error: {message}")
        self.filename = filename
        self.line_no = line_no
        self.message = message


@dataclass
class ParsedLine:
    line_no: int
    label: str | None
    mnemonic: str
    operands: list[str]
    source: str
    address: int


@dataclass
class Assembly:
    words: list[int]
    listing: list[str]


def encode_word(op, rd=0, rs1=0, rs2=0, imm=0):
    """Pack one instruction word."""
    return (
        ((op & 0xF) << 28)
        | ((rd & 0xF) << 24)
        | ((rs1 & 0xF) << 20)
        | ((rs2 & 0xF) << 16)
        | (imm & 0xFFFF)
    )


def parse_integer(text):
    """Parse a decimal or 0x-prefixed integer literal."""
    sign = 1
    body = text
    if body.startswith("+"):
        body = body[1:]
    elif body.startswith("-"):
        sign = -1
        body = body[1:]
    if body[:2].lower() == "0x":
        value = int(body, 16)
    else:
        value = int(body, 10)
    return sign * value


def parse_defines(values):
    """Parse NAME=VALUE command-line constants."""
    defines = {}
    for value in values:
        name, separator, number = value.partition("=")
        name = name.strip()
        number = number.strip()
        if not separator or not LABEL_NAME_RE.match(name):
            raise ValueError(f"invalid define '{value}', expected NAME=VALUE")
        if not INTEGER_RE.match(number):
            raise ValueError(
                f"define '{name}' must be a decimal or 0x hex integer, "
                f"got '{number}'")
        defines[name] = parse_integer(number)
    return defines


def _fail(item, filename, message):
    raise AsmError(filename, item.line_no, message)


def _expect_operands(item, filename, count):
    if len(item.operands) != count:
        expected = "no operands" if count == 0 else f"{count} operand(s)"
        _fail(item, filename,
              f"'{item.mnemonic.upper()}' expects {expected}, "
              f"got {len(item.operands)}")


def _parse_register(text, item, filename):
    match = REGISTER_RE.match(text)
    if not match:
        _fail(item, filename, f"expected register r0..r15, got '{text}'")
    index = int(match.group(1))
    if index >= REGISTER_COUNT:
        _fail(item, filename, f"register r{index} out of range r0..r15")
    return index


def _parse_memory(text, item, filename, defines):
    match = MEMORY_RE.match(text)
    if not match:
        _fail(item, filename,
              "expected memory operand '[rN]', '[rN + imm]' or '[rN - imm]', "
              f"got '{text}'")
    base = int(match.group(1))
    if base >= REGISTER_COUNT:
        _fail(item, filename, f"register r{base} out of range r0..r15")

    sign, immediate_text = match.group(2), match.group(3)
    immediate = 0
    if immediate_text is not None:
        immediate_text = immediate_text.strip()
        if INTEGER_RE.match(immediate_text):
            immediate = parse_integer(immediate_text)
        elif immediate_text in defines:
            immediate = defines[immediate_text]
        else:
            _fail(item, filename,
                  "memory immediate must be an integer or a defined constant, "
                  f"got '{immediate_text}'")
        if sign == "-":
            immediate = -immediate
    if not IMM_MIN <= immediate <= IMM_MAX:
        _fail(item, filename,
              f"memory immediate {immediate} out of signed 16-bit range "
              f"({IMM_MIN}..{IMM_MAX})")
    return base, immediate


def _resolve_target(text, item, labels, program_words, filename):
    if text.startswith(("+", "-")):
        _fail(item, filename,
              f"relative branch offset '{text}' is not supported; "
              "use a label or an absolute word address")
    if INTEGER_RE.match(text):
        target = parse_integer(text)
    elif LABEL_NAME_RE.match(text):
        if text not in labels:
            _fail(item, filename, f"undefined label '{text}'")
        target = labels[text]
    else:
        _fail(item, filename, f"expected label or word address, got '{text}'")

    if target < 0 or target >= program_words:
        _fail(item, filename,
              f"branch target {target} outside program range "
              f"0..{program_words - 1}")
    offset = target - (item.address + 1)
    if not IMM_MIN <= offset <= IMM_MAX:
        _fail(item, filename,
              f"branch offset {offset} does not fit signed 16-bit immediate")
    return offset


def _encode_line(item, labels, program_words, filename, defines):
    mnemonic = item.mnemonic
    operands = item.operands

    if mnemonic == "tid":
        _expect_operands(item, filename, 1)
        return encode_word(OP_TID, rd=_parse_register(operands[0], item, filename))

    if mnemonic == "add":
        _expect_operands(item, filename, 3)
        return encode_word(
            OP_ADD,
            rd=_parse_register(operands[0], item, filename),
            rs1=_parse_register(operands[1], item, filename),
            rs2=_parse_register(operands[2], item, filename),
        )

    if mnemonic == "ld":
        _expect_operands(item, filename, 2)
        rd = _parse_register(operands[0], item, filename)
        base, immediate = _parse_memory(operands[1], item, filename, defines)
        return encode_word(OP_LD, rd=rd, rs1=base, imm=immediate)

    if mnemonic == "st":
        _expect_operands(item, filename, 2)
        value = _parse_register(operands[0], item, filename)
        base, immediate = _parse_memory(operands[1], item, filename, defines)
        return encode_word(OP_ST, rs1=base, rs2=value, imm=immediate)

    if mnemonic == "ifnz":
        _expect_operands(item, filename, 2)
        rs1 = _parse_register(operands[0], item, filename)
        offset = _resolve_target(operands[1], item, labels, program_words,
                                 filename)
        return encode_word(OP_IFNZ, rs1=rs1, imm=offset)

    if mnemonic == "else":
        _expect_operands(item, filename, 1)
        offset = _resolve_target(operands[0], item, labels, program_words,
                                 filename)
        return encode_word(OP_ELSE, imm=offset)

    if mnemonic == "join":
        _expect_operands(item, filename, 0)
        return encode_word(OP_JOIN)

    if mnemonic == "jmp":
        _expect_operands(item, filename, 1)
        offset = _resolve_target(operands[0], item, labels, program_words,
                                 filename)
        return encode_word(OP_JMP, imm=offset)

    if mnemonic == "halt":
        _expect_operands(item, filename, 0)
        return encode_word(OP_HALT)

    raise AssertionError(f"unhandled mnemonic: {mnemonic}")


def _parse_source(text, filename):
    items = []
    labels = {}
    address = 0

    for line_no, raw in enumerate(text.splitlines(), 1):
        code = raw.split(";", 1)[0].strip()
        if not code:
            continue

        label = None
        match = LABEL_DEF_RE.match(code)
        if match:
            label = match.group(1)
            if label in labels:
                raise AsmError(filename, line_no, f"duplicate label '{label}'")
            labels[label] = address
            code = match.group(2).strip()
            if not code:
                items.append(ParsedLine(line_no, label, "", [], raw.strip(),
                                        address))
                continue

        parts = code.split(None, 1)
        mnemonic = parts[0].lower()
        if mnemonic not in MNEMONICS:
            raise AsmError(filename, line_no,
                           f"unknown instruction '{parts[0]}'")
        rest = parts[1].strip() if len(parts) > 1 else ""
        if rest:
            operands = [operand.strip() for operand in rest.split(",")]
            if any(operand == "" for operand in operands):
                raise AsmError(filename, line_no, "empty operand")
        else:
            operands = []

        items.append(ParsedLine(line_no, label, mnemonic, operands,
                                raw.strip(), address))
        address += 1

    return items, labels, address


def assemble(text, filename="<input>", defines=None):
    """Assemble source text into machine words plus a listing."""
    if defines is None:
        defines = {}
    items, labels, program_words = _parse_source(text, filename)

    words = []
    listing = []
    for item in items:
        if not item.mnemonic:
            listing.append(f"{item.address:04x}  --------  {item.source}")
            continue
        word = _encode_line(item, labels, program_words, filename, defines)
        words.append(word)
        listing.append(f"{item.address:04x}  {word:08x}  {item.source}")

    return Assembly(words=words, listing=listing)


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Assemble programs for the minimal SIMT GPU ISA.")
    parser.add_argument("source", help="assembly source file")
    parser.add_argument("-o", "--output",
                        help="write hex words here (default: stdout)")
    parser.add_argument("-l", "--listing",
                        help="write address/encoding listing here")
    parser.add_argument("-D", "--define", action="append", default=[],
                        metavar="NAME=VALUE",
                        help="define an integer constant for memory offsets")
    args = parser.parse_args(argv)

    try:
        defines = parse_defines(args.define)
    except ValueError as exc:
        print(f"asm: error: {exc}", file=sys.stderr)
        return 1

    try:
        text = Path(args.source).read_text(encoding="utf-8")
    except OSError as exc:
        print(f"asm: error: cannot read '{args.source}': {exc}",
              file=sys.stderr)
        return 1

    try:
        result = assemble(text, args.source, defines=defines)
    except AsmError as exc:
        print(exc, file=sys.stderr)
        return 1

    hex_text = "".join(f"{word:08x}\n" for word in result.words)
    try:
        if args.output:
            Path(args.output).write_text(hex_text, encoding="utf-8")
        else:
            sys.stdout.write(hex_text)
        if args.listing:
            Path(args.listing).write_text("\n".join(result.listing) + "\n",
                                          encoding="utf-8")
    except OSError as exc:
        print(f"asm: error: cannot write output: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
