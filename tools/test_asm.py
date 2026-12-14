#!/usr/bin/env python3
"""Tests for the ISA assembler. Run: python3 tools/test_asm.py"""

import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import asm


DIVERGE_SOURCE = """
; Diverge/join program, same as programs/diverge.asm.
        TID   r0
        LD    r1, [r0 + 0]
        IFNZ  r1, else_path
        ADD   r2, r0, r0
else_path:
        ELSE  join_point
        TID   r2
join_point:
        JOIN
        ST    r2, [r0 + C_BASE]
        HALT
"""

DIVERGE_WORDS = [
    0x00000000,  # TID r0
    0x21000000,  # LD r1, [r0 + 0]
    0x40100001,  # IFNZ r1, else_path (+1 -> PC 4)
    0x12000000,  # ADD r2, r0, r0
    0x50000001,  # ELSE join_point (+1 -> PC 6)
    0x02000000,  # TID r2
    0x60000000,  # JOIN
    0x30020004,  # ST r2, [r0 + 4]
    0xF0000000,  # HALT
]

JMP_SOURCE = """
        JMP   second
halt:
        HALT
second:
        JMP   halt
"""

JMP_WORDS = [
    0x70000001,  # JMP second (+1 -> PC 2)
    0xF0000000,  # HALT at PC 1
    0x7000FFFE,  # JMP halt (-2 -> PC 1)
]

PROGRAMS_DIR = Path(__file__).resolve().parent.parent / "programs"


class AssemblerTest(unittest.TestCase):
    def assemble(self, source, defines=None):
        return asm.assemble(source, "test.asm", defines=defines)

    def test_diverge_program_matches_testbench(self):
        result = self.assemble(DIVERGE_SOURCE, defines={"C_BASE": 4})
        self.assertEqual(result.words, DIVERGE_WORDS)

    def test_diverge_file_matches_testbench(self):
        source = (PROGRAMS_DIR / "diverge.asm").read_text(encoding="utf-8")
        result = self.assemble(source, defines={"C_BASE": 4})
        self.assertEqual(result.words, DIVERGE_WORDS)

    def test_diverge_file_c_base_define(self):
        source = (PROGRAMS_DIR / "diverge.asm").read_text(encoding="utf-8")
        result = self.assemble(source, defines={"C_BASE": 3})
        self.assertEqual(result.words[7],
                         asm.encode_word(asm.OP_ST, rs1=0, rs2=2, imm=3))

    def test_jmp_program_matches_testbench(self):
        self.assertEqual(self.assemble(JMP_SOURCE).words, JMP_WORDS)

    def test_jmp_file_matches_testbench(self):
        source = (PROGRAMS_DIR / "jmp.asm").read_text(encoding="utf-8")
        self.assertEqual(self.assemble(source).words, JMP_WORDS)

    def test_define_in_memory_immediate(self):
        result = self.assemble(
            "ST r2, [r0 + C_BASE]\n"
            "LD r1, [r3 - C_BASE]\n",
            defines={"C_BASE": 4},
        )
        self.assertEqual(
            result.words,
            [
                asm.encode_word(asm.OP_ST, rs1=0, rs2=2, imm=4),
                asm.encode_word(asm.OP_LD, rd=1, rs1=3, imm=-4),
            ],
        )

    def test_undefined_constant(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("ST r2, [r0 + C_BASE]\n")
        self.assertIn("defined constant", str(cm.exception))

    def test_parse_defines(self):
        self.assertEqual(
            asm.parse_defines(["C_BASE=4", "OFFSET=-0x10"]),
            {"C_BASE": 4, "OFFSET": -16},
        )
        for bad in ("BAD", "1BAD=4", "X=abc"):
            with self.assertRaises(ValueError):
                asm.parse_defines([bad])

    def test_memory_operand_forms(self):
        result = self.assemble(
            "LD r1, [r2]\n"
            "LD r1, [r2 + 0x10]\n"
            "LD r1, [r2 - 4]\n"
            "ST r3, [r4 - 32768]\n"
        )
        self.assertEqual(
            result.words,
            [
                asm.encode_word(asm.OP_LD, rd=1, rs1=2, imm=0),
                asm.encode_word(asm.OP_LD, rd=1, rs1=2, imm=16),
                asm.encode_word(asm.OP_LD, rd=1, rs1=2, imm=-4),
                asm.encode_word(asm.OP_ST, rs1=4, rs2=3, imm=-32768),
            ],
        )

    def test_label_on_instruction_line(self):
        result = self.assemble("start: TID r0\nJMP start\n")
        self.assertEqual(
            result.words,
            [asm.encode_word(asm.OP_TID), asm.encode_word(asm.OP_JMP, imm=-2)],
        )

    def test_mnemonics_and_registers_are_case_insensitive(self):
        result = self.assemble("tid R0\nADD r1, R2, r3\n")
        self.assertEqual(
            result.words,
            [
                asm.encode_word(asm.OP_TID, rd=0),
                asm.encode_word(asm.OP_ADD, rd=1, rs1=2, rs2=3),
            ],
        )

    def test_comments_and_blank_lines(self):
        result = self.assemble("\n; comment only\n   \nHALT ; trailing comment\n")
        self.assertEqual(result.words, [asm.encode_word(asm.OP_HALT)])

    def test_numeric_branch_target_is_absolute(self):
        result = self.assemble("JMP 0\nHALT\n")
        self.assertEqual(result.words[0], asm.encode_word(asm.OP_JMP, imm=-1))

    def test_listing_contains_address_and_word(self):
        listing = self.assemble("TID r0\nHALT\n").listing
        self.assertEqual(listing, [
            "0000  00000000  TID r0",
            "0001  f0000000  HALT",
        ])

    def test_undefined_label(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("JMP nowhere\n")
        self.assertIn("undefined label", str(cm.exception))

    def test_duplicate_label(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("here: TID r0\nhere: HALT\n")
        self.assertIn("duplicate label", str(cm.exception))

    def test_register_out_of_range(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("ADD r16, r0, r0\n")
        self.assertIn("out of range", str(cm.exception))

    def test_wrong_operand_count(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("TID r0, r1\n")
        self.assertIn("expects 1 operand", str(cm.exception))

    def test_empty_operand(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("TID r0,\n")
        self.assertIn("empty operand", str(cm.exception))

    def test_branch_target_outside_program(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("JMP 2\nHALT\n")
        self.assertIn("outside program range", str(cm.exception))

    def test_relative_branch_offset_rejected(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("JMP +1\nHALT\n")
        self.assertIn("not supported", str(cm.exception))

    def test_memory_immediate_out_of_range(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("LD r1, [r0 + 32768]\n")
        self.assertIn("out of signed 16-bit range", str(cm.exception))

    def test_unknown_mnemonic(self):
        with self.assertRaises(asm.AsmError) as cm:
            self.assemble("MUL r0, r0, r0\n")
        self.assertIn("unknown instruction", str(cm.exception))


if __name__ == "__main__":
    unittest.main()
