#!/usr/bin/env python3
"""The black row buffer in hpcups holds every byte Job::unpackBits writes (#530).

unpackBits rounds printable_width up to a multiple of 8, so setBlackRaster must
allocate that many bytes. The two functions below are copied from the pinned
HPLIP source; patch 0008 is applied to them, then they run under
AddressSanitizer. A C++ compiler is required when CI is set.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCH = ROOT / "patches/oci-hplip/0008-hpcups-size-black-raster-for-whole-bytes.patch"

# git apply needs the blank line before setBlackRaster as patch context.
JOB_CPP = """\
void Job::unpackBits(BYTE *BlackImageData)
{
// Convert K from 1-bit raster to 8-bit raster.
    unsigned char  bitflag[] = {0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01};
    int    width = (m_job_attributes.media_attributes.printable_width + 7) / 8;
    for (int i = 0; i < width; i++)
    {
        for (int j = 0; j < 8; j++)
        {
            if (BlackImageData[i] & bitflag[j])
                m_pBlackRaster[i*8+j] = 1;
        }
    }
}

DRIVER_ERROR Job::setBlackRaster()
{
    if (!m_pBlackRaster) {
        m_pBlackRaster = new BYTE[m_job_attributes.media_attributes.printable_width];
        NEWCHECK(m_pBlackRaster);
    }
    memset(m_pBlackRaster, 0, m_job_attributes.media_attributes.printable_width);

    return NO_ERROR;
} //setBlackRaster
"""

PROLOGUE = """\
#include <cstdlib>
#include <cstring>
#include <vector>
typedef unsigned char BYTE;
enum DRIVER_ERROR { NO_ERROR, ALLOCMEM_ERROR };
#define NEWCHECK(x) if (!(x)) return ALLOCMEM_ERROR
struct Job {
    struct { struct { int printable_width; } media_attributes; } m_job_attributes;
    BYTE *m_pBlackRaster = nullptr;
    ~Job() { delete [] m_pBlackRaster; }
    void unpackBits(BYTE *);
    DRIVER_ERROR setBlackRaster();
};
"""

# Two rows with every bit set, then a blank row that must come out clear.
MAIN = """\
int main(int, char **argv)
{
    Job job;
    const int width = std::atoi(argv[1]);
    const int bytes = (width + 7) / 8;
    job.m_job_attributes.media_attributes.printable_width = width;
    std::vector<BYTE> black(bytes, 0xFF), blank(bytes, 0);
    for (int row = 0; row < 3; row++) {
        if (job.setBlackRaster() != NO_ERROR) return 2;
        job.unpackBits(row < 2 ? black.data() : blank.data());
    }
    for (int i = 0; i < bytes * 8; i++)
        if (job.m_pBlackRaster[i] != 0) return 3;
    return 0;
}
"""


class BlackRaster(unittest.TestCase):
    def setUp(self):
        self.cxx = os.environ.get("CXX") or shutil.which("g++") or shutil.which("clang++")
        if not self.cxx:
            if os.environ.get("CI"):
                self.fail("CI needs a C++ compiler")
            self.skipTest("no C++ compiler")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def build(self, patched):
        source = self.dir / "prnt/hpcups/Job.cpp"
        source.parent.mkdir(parents=True)
        source.write_text(JOB_CPP)
        if patched:
            subprocess.run(["git", "apply", str(PATCH)], cwd=self.dir, check=True)
        program = self.dir / "harness.cpp"
        program.write_text(PROLOGUE + source.read_text() + MAIN)
        binary = self.dir / "harness"
        subprocess.run(
            [self.cxx, "-g", "-fsanitize=address,undefined",
             "-fno-sanitize-recover=all", str(program), "-o", str(binary)],
            check=True)
        return binary

    def run_width(self, binary, width):
        return subprocess.run([str(binary), str(width)], capture_output=True, text=True)

    def test_patched_buffer_holds_every_write(self):
        binary = self.build(patched=True)
        for width in (1, 7, 8, 9, 4961, 5100):
            with self.subTest(width=width):
                result = self.run_width(binary, width)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_unpatched_buffer_overflows(self):
        result = self.run_width(self.build(patched=False), 9)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("heap-buffer-overflow", result.stderr)


if __name__ == "__main__":
    unittest.main()
