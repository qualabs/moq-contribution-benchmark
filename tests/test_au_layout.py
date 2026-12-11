"""The receivers' access unit completeness check (subscribers/shared/decoder/
au_layout.c), compiled with the host's C compiler and fed synthetic access
units. Skipped when no compiler is found: set CC, or install one of cc, gcc
or clang, or the ziglang Python package."""
import importlib.util
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
DECODER_DIR = ROOT / "subscribers" / "shared" / "decoder"
DRIVER = ROOT / "tests" / "c" / "au_layout_driver.c"

NAL_SLICE = 0x41       # nal_ref_idc 2, type 1 (non-IDR slice)
NAL_SLICE_IDR = 0x65   # nal_ref_idc 3, type 5
NAL_SEI = 0x06
NAL_SPS = 0x67
NAL_AUD = bytes([0x09, 0xF0])
SLICE_TYPE_P = 5
STREAM_LAYOUT = (0, 1632, 3264, 4896, 6528)  # five sliced-thread slices of 1080p


def _c_compiler() -> list[str] | None:
    if os.environ.get("CC"):
        return os.environ["CC"].split()
    for name in ("cc", "gcc", "clang"):
        if shutil.which(name):
            return [name]
    if importlib.util.find_spec("ziglang"):
        return [sys.executable, "-m", "ziglang", "cc"]
    return None


def _ue(value: int) -> str:
    code = bin(value + 1)[2:]
    return "0" * (len(code) - 1) + code


def _escape(rbsp: bytes) -> bytes:
    out, zeros = bytearray(), 0
    for byte in rbsp:
        if zeros >= 2 and byte <= 3:
            out.append(3)
            zeros = 0
        out.append(byte)
        zeros = zeros + 1 if byte == 0 else 0
    return bytes(out)


def slice_nal(first_mb: int, header: int = NAL_SLICE) -> bytes:
    bits = _ue(first_mb) + _ue(SLICE_TYPE_P) + "1"
    bits += "0" * (-len(bits) % 8)
    rbsp = int(bits, 2).to_bytes(len(bits) // 8, "big") + b"\x9a" * 40
    return bytes([header]) + _escape(rbsp)


def annexb(*nals: bytes) -> bytes:
    return b"".join(b"\x00\x00\x00\x01" + nal for nal in nals)


def length_prefixed(*nals: bytes) -> bytes:
    return b"".join(len(nal).to_bytes(4, "big") + nal for nal in nals)


def latency_sei(seq: int = 0) -> bytes:
    return bytes([NAL_SEI, 5, 42]) + b"benchmark-sei-ts" + b"0" * 16 + f"{seq:08x}".encode() + b"00" + b"\x80"


def access_unit(layout=STREAM_LAYOUT, header: int = NAL_SLICE, seq: int = 0) -> list[bytes]:
    return [latency_sei(seq)] + [slice_nal(mb, header) for mb in layout]


def kind_is_split(units) -> bool:
    return all(kind in ("A", "L") for kind, _ in units)


@unittest.skipIf(_c_compiler() is None, "no C compiler")
class AccessUnitLayoutTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.binary = pathlib.Path(cls.build.name) / "au_layout_driver"
        subprocess.run(_c_compiler() + ["-O1", "-Wall", "-Werror", f"-I{DECODER_DIR}", "-o", str(cls.binary),
                                        str(DRIVER), str(DECODER_DIR / "au_layout.c")], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def judge(self, *units: tuple[str, bytes]) -> list[tuple[bool, tuple[int, ...]]]:
        stdin = "".join(f"{kind} {data.hex()}\n" for kind, data in units)
        stdout = subprocess.run([str(self.binary)], input=stdin, capture_output=True, text=True, check=True).stdout
        verdicts = []
        for line in stdout.splitlines():
            complete, *first_mbs = line.split()
            verdicts.append((complete == "1", tuple(int(mb) for mb in first_mbs)))
        return verdicts

    def split(self, *units: tuple[str, bytes]) -> list[tuple[int, int, bool, tuple[int, ...]]]:
        stdin = "".join(f"{kind} {data.hex()}\n" for kind, data in units)
        stdout = subprocess.run([str(self.binary)], input=stdin, capture_output=True, text=True, check=True).stdout
        spans = []
        for line in stdout.splitlines():
            fields = line.split()
            if len(fields) >= 3 and kind_is_split(units):
                offset, size, complete, *first_mbs = fields
                spans.append((int(offset), int(size), complete == "1", tuple(int(mb) for mb in first_mbs)))
        return spans

    def whole(self, count: int) -> list[tuple[str, bytes]]:
        return [("a", annexb(*access_unit()))] * count

    def test_every_slice_of_the_stream_layout_reads_as_complete(self):
        verdicts = self.judge(*self.whole(3), ("a", annexb(*access_unit(header=NAL_SLICE_IDR))))
        self.assertEqual(verdicts, [(True, STREAM_LAYOUT)] * 4)

    def test_an_access_unit_cut_short_lacks_its_last_slices(self):
        cut = access_unit(STREAM_LAYOUT[:3])
        verdicts = self.judge(*self.whole(3), ("a", annexb(*cut)), *self.whole(1))
        self.assertEqual(verdicts[3], (False, STREAM_LAYOUT[:3]))
        self.assertEqual(verdicts[4], (True, STREAM_LAYOUT))

    def test_a_slice_lost_in_the_middle_makes_it_incomplete(self):
        holed = access_unit(STREAM_LAYOUT[:2] + STREAM_LAYOUT[3:])
        self.assertEqual(self.judge(*self.whole(3), ("a", annexb(*holed)))[3][0], False)

    def test_an_access_unit_without_slices_is_incomplete(self):
        sei_only = access_unit(())
        self.assertEqual(self.judge(*self.whole(2), ("a", annexb(*sei_only)))[2], (False, ()))

    def test_length_prefixed_access_units_read_the_same(self):
        verdicts = self.judge(*[("l", length_prefixed(*access_unit()))] * 2,
                              ("l", length_prefixed(*access_unit(STREAM_LAYOUT[:4]))))
        self.assertEqual(verdicts, [(True, STREAM_LAYOUT), (True, STREAM_LAYOUT), (False, STREAM_LAYOUT[:4])])

    def test_non_slice_nals_are_not_counted(self):
        sps = bytes([NAL_SPS, 66, 0, 40]) + b"\xab" * 8
        verdicts = self.judge(*self.whole(2), ("a", annexb(sps, *access_unit(header=NAL_SLICE_IDR))))
        self.assertEqual(verdicts[2], (True, STREAM_LAYOUT))

    def test_the_slice_header_is_read_through_emulation_prevention(self):
        # 23 leading zeros: the escaped header reads 00 00 03 01.
        first_mb = (1 << 23) - 1
        self.assertIn(b"\x00\x00\x03\x01", slice_nal(first_mb))
        self.assertEqual(self.judge(("a", annexb(slice_nal(0), slice_nal(first_mb))))[0][1], (0, first_mb))

    def test_the_stream_layout_is_the_most_frequent_one(self):
        three = access_unit(STREAM_LAYOUT[:3])
        verdicts = self.judge(("a", annexb(*three)), *self.whole(3), ("a", annexb(*three)))
        # Alone at first, the three-slice layout is the modal one, and on a tie
        # the earlier layout stays modal; once the five-slice one is more
        # frequent, the three-slice one is no longer complete.
        self.assertEqual([complete for complete, _ in verdicts], [True, False, True, True, False])


    def test_a_buffer_of_one_access_unit_is_one_span_over_all_of_it(self):
        keyframe = annexb(NAL_AUD, bytes([NAL_SPS, 66, 0, 40]) + b"\xab" * 8, *access_unit(header=NAL_SLICE_IDR))
        self.assertEqual(self.split(("A", keyframe)), [(0, len(keyframe), True, STREAM_LAYOUT)])

    def test_two_access_units_in_one_buffer_are_judged_apart(self):
        # The depayloader missed the marker bit of k: k's AUD and SEI arrive
        # glued to k+1, whose slices are all there.
        unit_k = annexb(NAL_AUD, latency_sei(41))
        unit_next = annexb(NAL_AUD, *access_unit(seq=42))
        spans = self.split(*[("A", annexb(NAL_AUD, *access_unit()))] * 3, ("A", unit_k + unit_next))
        self.assertEqual(spans[3], (0, len(unit_k), False, ()))
        self.assertEqual(spans[4], (len(unit_k), len(unit_next), True, STREAM_LAYOUT))

    def test_a_latency_sei_opens_a_unit_when_there_is_no_delimiter(self):
        unit_k = annexb(*access_unit(STREAM_LAYOUT[:2], seq=41))
        unit_next = annexb(*access_unit(seq=42))
        spans = self.split(*[("A", annexb(*access_unit()))] * 3, ("A", unit_k + unit_next))
        self.assertEqual([span[2:] for span in spans[3:]], [(False, STREAM_LAYOUT[:2]), (True, STREAM_LAYOUT)])

    def test_length_prefixed_buffers_split_the_same(self):
        unit_k = length_prefixed(NAL_AUD, latency_sei(41))
        unit_next = length_prefixed(NAL_AUD, *access_unit(seq=42))
        spans = self.split(*[("L", length_prefixed(NAL_AUD, *access_unit()))] * 3, ("L", unit_k + unit_next))
        self.assertEqual(spans[3], (0, len(unit_k), False, ()))
        self.assertEqual(spans[4], (len(unit_k), len(unit_next), True, STREAM_LAYOUT))


if __name__ == "__main__":
    unittest.main()
