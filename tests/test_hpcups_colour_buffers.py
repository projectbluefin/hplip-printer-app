#!/usr/bin/env python3
"""Verify the hpcups colour-buffer sizing and width validation patches (#496, #524, #521).

HPLIP's HPCupsFilter::startPage sets printable_width from page 1 only, while
Job::SendRasters reads printable_width * 3 bytes from rgbRaster (and up to
printable_width bytes from kRaster) on every page. After patch 0005 (#496), a
wide RGB or K first page followed by a narrower RGBW second page sized the
newly allocated RGBW buffers from page 2's cupsWidth instead of
max(cupsWidth, printable_width), causing Job::SendRasters to read past the end
of the heap buffers.

This test applies the real patches/oci-hplip/0005..0007 hunks (zero fuzz) to a
minimal HPCupsFilter harness matching the post-0004 upstream context and:
  1. Verifies the patch queue applies cleanly in sequence and elements/printer-app/hplip.bst
     documents when each local patch can be dropped.
  2. When a C++ compiler is available (always required when CI is set), compiles
     the patched harness with AddressSanitizer and UndefinedBehaviorSanitizer
     and exercises mixed-width and mixed-colour-format multi-page jobs,
     invalid-width rejection, HBPL1 width checks, and a negative control
     confirming that omitting patch 0007 triggers a heap-buffer-overflow read.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PATCH_DIR = ROOT / "patches" / "oci-hplip"
HPLIP_BST = ROOT / "elements" / "printer-app" / "hplip.bst"

PATCH_0005 = PATCH_DIR / "0005-hpcups-size-colour-buffers-per-page.patch"
PATCH_0006 = PATCH_DIR / "0006-hpcups-validate-hbpl1-row-width.patch"
PATCH_0007 = PATCH_DIR / "0007-hpcups-size-colour-buffers-for-printable-width.patch"

HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def find_cxx() -> str | None:
    for candidate in (os.environ.get("CXX"), "g++", "c++", "clang++"):
        if candidate and shutil.which(candidate):
            return candidate
    return None


def extract_file_hunks(patch_text: str, target_path: str) -> list[list[str]]:
    """Return unified-diff hunk line lists for ``target_path``."""
    hunks: list[list[str]] = []
    in_target = False
    current: list[str] | None = None

    for line in patch_text.splitlines():
        if line.startswith("diff --git "):
            if current is not None:
                hunks.append(current)
                current = None
            parts = line.split()
            in_target = len(parts) >= 4 and parts[3] == f"b/{target_path}"
            continue
        if not in_target:
            continue
        if line.startswith("--- ") or line.startswith("+++ ") or line.startswith("index "):
            continue
        if HUNK_RE.match(line):
            if current is not None:
                hunks.append(current)
            current = []
            continue
        if current is not None:
            if line.startswith("\\ No newline"):
                continue
            current.append(line)

    if current is not None:
        hunks.append(current)
    return hunks


def apply_hunks_strict(source: str, patch_path: Path, target_path: str) -> str:
    """Apply every hunk for ``target_path`` with zero fuzz (unique exact match)."""
    lines = source.splitlines()
    hunks = extract_file_hunks(patch_path.read_text(), target_path)
    if not hunks:
        raise AssertionError(f"{patch_path.name} has no hunks for {target_path}")

    for idx, hunk in enumerate(hunks, 1):
        old_lines = [entry[1:] for entry in hunk if entry.startswith((" ", "-"))]
        new_lines = [entry[1:] for entry in hunk if entry.startswith((" ", "+"))]
        matches = [
            pos
            for pos in range(len(lines) - len(old_lines) + 1)
            if lines[pos : pos + len(old_lines)] == old_lines
        ]
        if len(matches) != 1:
            raise AssertionError(
                f"{patch_path.name} hunk {idx} matched {len(matches)} times "
                f"(expected 1):\n" + "\n".join(old_lines[:8])
            )
        pos = matches[0]
        lines[pos : pos + len(old_lines)] = new_lines

    return "\n".join(lines) + "\n"


# Minimal post-0004 HPCupsFilter.cpp skeleton containing the exact upstream
# context touched by patches 0005, 0006 and 0007, wired to a self-contained
# stub cups_raster_t and Job::SendRasters (mirroring Job.cpp:151,195,205).
HARNESS_PRE_0005 = r'''#define DISABLE_IMAGEPROCESSOR 1
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <vector>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <time.h>
#include <ctype.h>
#include "utils.h"

#define HP_FILE_VERSION_STR    "03.09.08.0"
#define MAX_SANE_RASTER_WIDTH  100000u
#define MAX_FILE_PATH_LEN      256
#define CUPS_TMP_DIR           "/tmp"

#define BASIC_LOG              1
#define SAVE_INPUT_RASTERS     4

#define CUPS_CSPACE_RGB        1
#define CUPS_CSPACE_K          3
#define CUPS_CSPACE_RGBW       17

#define BLACK_RASTER           0
#define COLOR_RASTER           1

#define dbglog(...) do { (void)0; } while (0)

typedef unsigned char BYTE;

enum DRIVER_ERROR {
    NO_ERROR = 0,
    JOB_CANCELED = 1,
    SYSTEM_ERROR = 2,
    ALLOCMEM_ERROR = 3
};

struct cups_page_header2_t {
    unsigned PageSize[2];
    unsigned ImagingBoundingBox[4];
    unsigned HWResolution[2];
    unsigned cupsWidth;
    unsigned cupsHeight;
    unsigned cupsBytesPerLine;
    unsigned cupsColorSpace;
    unsigned cupsRowStep;
    char MediaType[64];
    char OutputType[64];
    char cupsString[16][64];
    char cupsPageSizeName[64];
};

struct MediaAttributes {
    int physical_width;
    int physical_height;
    int printable_width;
    int printable_height;
    char PageSizeName[64];
    char MediaTypeName[64];
};

struct QualityAttributes {
    char hbpl1_print_quality[32];
};

struct JobAttributes {
    char printer_language[32];
    char printer_platform[32];
    char user_name[32];
    int color_mode;
    int pre_process_raster;
    MediaAttributes media_attributes;
    QualityAttributes quality_attributes;
};

struct FakePage {
    cups_page_header2_t header;
    std::vector<BYTE> row;
};

struct cups_raster_t {
    std::vector<FakePage> pages;
    size_t next_page = 0;
    size_t current_page = 0;
};

static unsigned cupsRasterReadHeader2(cups_raster_t *r, cups_page_header2_t *hdr)
{
    if (r->next_page >= r->pages.size()) {
        return 0;
    }
    r->current_page = r->next_page++;
    *hdr = r->pages[r->current_page].header;
    return 1;
}

static unsigned cupsRasterReadPixels(cups_raster_t *r, BYTE *buf, unsigned len)
{
    const std::vector<BYTE> &row = r->pages[r->current_page].row;
    unsigned n = len;
    if (row.size() < n) {
        n = static_cast<unsigned>(row.size());
    }
    if (n > 0) {
        memcpy(buf, row.data(), n);
    }
    return n;
}

static int createTempFile(char *, FILE **fp)
{
    if (fp) {
        *fp = NULL;
    }
    return -1;
}

struct SentRow {
    int page_index;
    std::vector<BYTE> color;
    std::vector<BYTE> black;
};

class Job {
public:
    JobAttributes m_job_attributes;
    bool unpack_bits = true;
    int pages_started = 0;
    std::vector<SentRow> sent;

    Job()
    {
        memset(&m_job_attributes, 0, sizeof(m_job_attributes));
    }

    DRIVER_ERROR StartPage(JobAttributes *ja)
    {
        if (ja) {
            memcpy(&m_job_attributes, ja, sizeof(m_job_attributes));
        }
        pages_started++;
        return NO_ERROR;
    }

    DRIVER_ERROR preProcessRasterData(cups_raster_t **, cups_page_header2_t *, char *)
    {
        return NO_ERROR;
    }

    // Mirrors Job::SendRasters (Job.cpp:151,195,205): every page reads
    // printable_width * 3 bytes from ColorImageData and either
    // (printable_width + 7) / 8 bytes (UnpackBits) or printable_width bytes
    // (!UnpackBits) from BlackImageData.
    DRIVER_ERROR SendRasters(BYTE *BlackImageData, BYTE *ColorImageData)
    {
        SentRow rec;
        rec.page_index = pages_started;
        const int pw = m_job_attributes.media_attributes.printable_width;
        if (pw < 0) {
            return SYSTEM_ERROR;
        }
        if (BlackImageData != NULL) {
            size_t kbytes = unpack_bits
                ? (static_cast<size_t>(pw) + 7) / 8
                : static_cast<size_t>(pw);
            rec.black.assign(BlackImageData, BlackImageData + kbytes);
        }
        if (ColorImageData != NULL) {
            size_t cbytes = static_cast<size_t>(pw) * 3;
            rec.color.assign(ColorImageData, ColorImageData + cbytes);
        }
        sent.push_back(rec);
        return NO_ERROR;
    }

    DRIVER_ERROR NewPage() { return NO_ERROR; }
};

class HPCupsFilter {
public:
    BYTE *m_pPrinterBuffer = NULL;
    size_t m_uPrinterBufferSize = 0;
    Job m_Job;
    JobAttributes m_JA;
    int m_iLogLevel = 0;
    const char *m_argv[6] = {"hpcups", "1", "user", "title", "1", ""};
    bool force_bad_printable_width = false;
    int forced_printable_width = 0;

    HPCupsFilter()
    {
        memset(&m_JA, 0, sizeof(m_JA));
        strcpy(m_JA.printer_language, "ljcolor");
        strcpy(m_JA.user_name, "user");
    }

    ~HPCupsFilter()
    {
        delete [] m_pPrinterBuffer;
        m_pPrinterBuffer = NULL;
    }

    void WriteBMPHeader(FILE *, int, int, int) {}
    void WriteBMPRaster(FILE *, BYTE *, int, int) {}

    void allocPrinterBuffer(cups_page_header2_t *cups_header);
    DRIVER_ERROR startPage(cups_page_header2_t *cups_header);
    bool isBlankRaster(BYTE *input_raster, cups_page_header2_t *header);
    int processRasterData(cups_raster_t *cups_raster);
    void extractBlackPixels(cups_page_header2_t *cups_header, BYTE *kRaster, BYTE *rgbRaster);
};

void HPCupsFilter::allocPrinterBuffer(cups_page_header2_t *cups_header)
{
    size_t needed = (size_t)cups_header->cupsWidth * 4 + 32;
    if ((size_t)cups_header->cupsBytesPerLine > needed)
        needed = (size_t)cups_header->cupsBytesPerLine;
    if (m_pPrinterBuffer != NULL && needed <= m_uPrinterBufferSize)
        return;
    delete [] m_pPrinterBuffer;
    m_pPrinterBuffer = new BYTE[needed];
    m_uPrinterBufferSize = needed;
}

DRIVER_ERROR HPCupsFilter::startPage (cups_page_header2_t *cups_header)
{
    int horz_res = static_cast<int>(cups_header->HWResolution[0]);
    int vert_res = static_cast<int>(cups_header->HWResolution[1]);

    if (strcmp(m_JA.printer_language, "hbpl1") == 0) {
        m_JA.media_attributes.physical_width = cups_header->PageSize[0];
        m_JA.media_attributes.physical_height = cups_header->PageSize[1];
        m_JA.media_attributes.printable_width = ((cups_header->ImagingBoundingBox[2]-cups_header->ImagingBoundingBox[0]) * horz_res) / 72;
        m_JA.media_attributes.printable_height = ((cups_header->ImagingBoundingBox[3]-cups_header->ImagingBoundingBox[1]) * vert_res) / 72;
        strncpy(m_JA.media_attributes.PageSizeName, &cups_header->cupsString[0][0], sizeof(m_JA.media_attributes.PageSizeName)-1);
        strncpy(m_JA.media_attributes.MediaTypeName, cups_header->MediaType, sizeof(m_JA.media_attributes.MediaTypeName)-1);
        strncpy(m_JA.quality_attributes.hbpl1_print_quality, cups_header->OutputType, sizeof(m_JA.quality_attributes.hbpl1_print_quality)-1);
        m_JA.color_mode = cups_header->cupsRowStep;

        if (m_JA.media_attributes.PageSizeName[0] == '\0') {
            // Copy the value of cups_header->cupsPageSizeName if it isnot null
            if (cups_header->cupsPageSizeName != nullptr) {
                strncpy(m_JA.media_attributes.PageSizeName, cups_header->cupsPageSizeName, sizeof(m_JA.media_attributes.PageSizeName));
            }
        }__TRAIL3__
    }
    else {
        m_JA.media_attributes.physical_width   = (cups_header->PageSize[0] * horz_res) / 72;
        m_JA.media_attributes.physical_height  = (cups_header->PageSize[1] * vert_res) / 72;
        m_JA.media_attributes.printable_width  = cups_header->cupsWidth;
        m_JA.media_attributes.printable_height = cups_header->cupsHeight;
    }

    if (force_bad_printable_width) {
        m_JA.media_attributes.printable_width = forced_printable_width;
    }

    return NO_ERROR;
}

bool HPCupsFilter::isBlankRaster(BYTE *input_raster, cups_page_header2_t *header)
{
    int length_in_bytes = (int)header->cupsBytesPerLine;
    if (input_raster == NULL) {
        return true;
    }

    if(header->cupsColorSpace == CUPS_CSPACE_K){
	if (*input_raster == 0x00 &&
            !(memcmp(input_raster + 1, input_raster, length_in_bytes - 1))) {
            return true;
        }
    }
    else if (*input_raster == 0xFF &&
             !(memcmp(input_raster + 1, input_raster, length_in_bytes - 1))) {
            return true;
    }

    return false;
}

int HPCupsFilter::processRasterData(cups_raster_t *cups_raster)
{
    FILE                   *kfp = NULL;
    FILE                   *cfp = NULL;
    BYTE                   *kRaster = NULL;
    BYTE                   *rgbRaster = NULL;
    int                    current_page_number = 0;
    cups_page_header2_t    cups_header;
    DRIVER_ERROR           err;
    int                    ret_status = 0;

    char hpPreProcessedRasterFile[MAX_FILE_PATH_LEN];

    snprintf(hpPreProcessedRasterFile, sizeof(hpPreProcessedRasterFile), "%s/hp_%s_cups_SwapedPagesXXXXXX",CUPS_TMP_DIR, m_JA.user_name);
    while (cupsRasterReadHeader2(cups_raster, &cups_header))
    {
       #ifndef DISABLE_IMAGEPROCESSOR
       #endif
        current_page_number++;

        allocPrinterBuffer(&cups_header);

        if (current_page_number == 1) {

            if (startPage(&cups_header) != NO_ERROR) {
                return JOB_CANCELED;
            }

            if (m_JA.pre_process_raster) {
                err = m_Job.preProcessRasterData(&cups_raster, &cups_header, hpPreProcessedRasterFile);
                if (err != NO_ERROR) {
                    ret_status = JOB_CANCELED;
                    break;
                }
            }

            if (cups_header.cupsColorSpace == CUPS_CSPACE_RGBW) {
                // Reject crafted widths before sizing allocations (CWE-122 / CWE-190)
                if (cups_header.cupsWidth == 0 || cups_header.cupsWidth > MAX_SANE_RASTER_WIDTH) {
                    dbglog("DEBUG: rejecting job, invalid cupsWidth=%u\n", cups_header.cupsWidth);
                    return JOB_CANCELED;
                }
                size_t width = (size_t) cups_header.cupsWidth;
                rgbRaster = new BYTE[width * 3];
                if (rgbRaster == NULL) {
                    return ALLOCMEM_ERROR;
                }
                kRaster = new BYTE[width];
                if (kRaster == NULL) {
                    delete [] rgbRaster;
                    return ALLOCMEM_ERROR;
                }
                memset (kRaster, 0, width);
                memset (rgbRaster, 0xFF, width * 3);
            }
        } // end of if(current_page_number == 1)

        if (cups_header.cupsColorSpace == CUPS_CSPACE_K) {
            kRaster = m_pPrinterBuffer;
            rgbRaster = NULL;
        }
        else if (cups_header.cupsColorSpace != CUPS_CSPACE_RGBW) {
            rgbRaster = m_pPrinterBuffer;
            kRaster = NULL;
        }

        BYTE    *color_raster = NULL;
        BYTE    *black_raster = NULL;

        err = m_Job.StartPage(&m_JA);
        if (err != NO_ERROR) {
            ret_status = JOB_CANCELED;
            break;
        }

        if (m_iLogLevel & SAVE_INPUT_RASTERS)
        {
            char    szFileName[MAX_FILE_PATH_LEN];
            memset(szFileName, 0, sizeof(szFileName));
            createTempFile(szFileName, &cfp);
            createTempFile(szFileName, &kfp);
            WriteBMPHeader (cfp, cups_header.cupsWidth, cups_header.cupsHeight, COLOR_RASTER);
            WriteBMPHeader (kfp, cups_header.cupsWidth, cups_header.cupsHeight, BLACK_RASTER);
        }

        for (int y = 0; y < (int) cups_header.cupsHeight; y++) {
            cupsRasterReadPixels (cups_raster, m_pPrinterBuffer, cups_header.cupsBytesPerLine);
            color_raster = rgbRaster;
            black_raster = kRaster;

            if (this->isBlankRaster((BYTE *) m_pPrinterBuffer, &cups_header)) {
                color_raster = NULL;
                black_raster = NULL;
            }

            extractBlackPixels(&cups_header, black_raster, color_raster);

            err = m_Job.SendRasters (black_raster, color_raster);
            if (err != NO_ERROR) {
                break;
            }

            if (m_iLogLevel & SAVE_INPUT_RASTERS)
            {
                WriteBMPRaster (cfp, color_raster, cups_header.cupsWidth, COLOR_RASTER);
                WriteBMPRaster (kfp, black_raster, cups_header.cupsWidth/8, BLACK_RASTER);
            }
        }
        m_Job.NewPage();
        if (err != NO_ERROR) {
            break;
        }
    }  // while() loop end

    //! Remove the old processing band data...
    if (cups_header.cupsColorSpace == CUPS_CSPACE_RGBW) {
        delete [] kRaster;
        delete [] rgbRaster;
        kRaster = NULL;
        rgbRaster = NULL;
    }

   #ifndef DISABLE_IMAGEPROCESSOR
	   if(strncmp(m_JA.printer_platform, "ljzjstream",10) == 0)
	   {
	   }
   #endif

    unlink(hpPreProcessedRasterFile);
    return ret_status;
}

void HPCupsFilter::extractBlackPixels(cups_page_header2_t *cups_header, BYTE *kRaster, BYTE *rgbRaster)
{
    static BYTE pixel_value[8] = {
            0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01
    };

    if (rgbRaster == NULL) {
        return;
    }

    if (cups_header->cupsColorSpace == CUPS_CSPACE_RGBW) {
        int    k = 0;
        BYTE   *pIn = m_pPrinterBuffer;
        BYTE   kVal = 0;
        BYTE   white = 0;
        BYTE   *rgb = rgbRaster;
        BYTE   *black = kRaster;
        memset (kRaster, 0, cups_header->cupsWidth);

        for (unsigned int i = 0; i < cups_header->cupsWidth; i++) {
            rgb[0] = *pIn++;
            rgb[1] = *pIn++;
            rgb[2] = *pIn++;
            white = *pIn++;

            if (white == 0) {
                kVal |= pixel_value[k];
                rgb[0] = 0xFF;
                rgb[1] = 0xFF;
                rgb[2] = 0xFF;
            }
            else if (white == 0xFF) {
                kVal |= 0;
            }
            else {
                int cr = rgb[0] - (int)(255 - white);
                rgb[0] = cr >= 0 ? cr : 0;
                int cg = rgb[1] - (int)(255 - white);
                rgb[1] = cg >= 0 ? cg : 0;
                int cb = rgb[2] - (int)(255 - white);
                rgb[2] = cb >= 0 ? cb : 0;
            }

            rgb += 3;
            if (k == 7) {
                *black++ = kVal;
                kVal = 0;
                k = 0;
            }
            else {
                k++;
            }
        }
        *black = kVal;
    }
}

static FakePage make_page(unsigned width, unsigned cspace, BYTE fill,
                          unsigned res = 600, unsigned bytes_per_line = 0)
{
    FakePage p;
    memset(&p.header, 0, sizeof(p.header));
    p.header.PageSize[0] = 612;
    p.header.PageSize[1] = 792;
    p.header.ImagingBoundingBox[0] = 18;
    p.header.ImagingBoundingBox[1] = 18;
    p.header.ImagingBoundingBox[2] = 594;
    p.header.ImagingBoundingBox[3] = 774;
    p.header.HWResolution[0] = res;
    p.header.HWResolution[1] = res;
    p.header.cupsWidth = width;
    p.header.cupsHeight = 2;
    p.header.cupsColorSpace = cspace;
    if (bytes_per_line != 0) {
        p.header.cupsBytesPerLine = bytes_per_line;
    }
    else if (cspace == CUPS_CSPACE_RGBW) {
        p.header.cupsBytesPerLine = width * 4;
    }
    else if (cspace == CUPS_CSPACE_K) {
        p.header.cupsBytesPerLine = (width + 7) / 8;
    }
    else {
        p.header.cupsBytesPerLine = width * 3;
    }
    p.row.assign(p.header.cupsBytesPerLine, fill);
    return p;
}

static int fail(const char *msg)
{
    fprintf(stderr, "FAIL: %s\n", msg);
    return 1;
}

static bool all_bytes_equal(const std::vector<BYTE> &buf, size_t start, BYTE val)
{
    for (size_t i = start; i < buf.size(); i++) {
        if (buf[i] != val) {
            return false;
        }
    }
    return true;
}

int main(int argc, char **argv)
{
    const char *mode = (argc > 1) ? argv[1] : "all";

    if (strcmp(mode, "wide-rgb-then-narrow-rgbw") == 0) {
        // Core #521 reproducer: wide RGB page 1, narrower RGBW page 2.
        HPCupsFilter f;
        cups_raster_t r;
        r.pages.push_back(make_page(1000, CUPS_CSPACE_RGB, 0x11));
        r.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x22));
        if (f.processRasterData(&r) != NO_ERROR) {
            return fail("wide-rgb-then-narrow-rgbw returned error");
        }
        if (f.m_Job.sent.size() != 4) {
            return fail("wide-rgb-then-narrow-rgbw sent wrong row count");
        }
        const SentRow &p2 = f.m_Job.sent[2];
        if (p2.color.size() != 1000 * 3) {
            return fail("wide-rgb-then-narrow-rgbw wrong colour row size");
        }
        if (!all_bytes_equal(p2.color, 100 * 3, 0xFF)) {
            return fail("wide-rgb-then-narrow-rgbw tail not white-padded");
        }
        if (!all_bytes_equal(p2.black, (100 + 7) / 8, 0x00)) {
            return fail("wide-rgb-then-narrow-rgbw k tail not zero-padded");
        }
        return 0;
    }

    if (strcmp(mode, "wide-k-then-narrow-rgbw") == 0) {
        // #521 K->RGBW variant with !UnpackBits (e.g. Pcl3Gui2) and wide enough
        // that even (printable_width + 7)/8 > page2.cupsWidth for UnpackBits.
        for (int u = 0; u < 2; u++) {
            HPCupsFilter f;
            f.m_Job.unpack_bits = (u == 0);
            cups_raster_t r;
            r.pages.push_back(make_page(5000, CUPS_CSPACE_K, 0xAA));
            r.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x00));
            if (f.processRasterData(&r) != NO_ERROR) {
                return fail("wide-k-then-narrow-rgbw returned error");
            }
            const SentRow &p2 = f.m_Job.sent[2];
            if (p2.color.size() != 5000 * 3 || !all_bytes_equal(p2.color, 100 * 3, 0xFF)) {
                return fail("wide-k-then-narrow-rgbw colour tail mismatch");
            }
            if (!all_bytes_equal(p2.black, (100 + 7) / 8, 0x00)) {
                return fail("wide-k-then-narrow-rgbw k tail mismatch");
            }
        }
        return 0;
    }

    if (strcmp(mode, "all") != 0) {
        return fail("unknown mode");
    }

    // 1. Wide RGB -> narrow RGBW -> wider RGBW (mixed formats + growth).
    {
        HPCupsFilter f;
        f.m_Job.unpack_bits = false;
        cups_raster_t r;
        r.pages.push_back(make_page(1000, CUPS_CSPACE_RGB, 0x11));
        r.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x22));
        r.pages.push_back(make_page(2000, CUPS_CSPACE_RGBW, 0x33));
        if (f.processRasterData(&r) != NO_ERROR) {
            return fail("wide-rgb -> narrow-rgbw -> wider-rgbw failed");
        }
        if (f.m_Job.sent.size() != 6) {
            return fail("3-page mixed job sent wrong row count");
        }
        if (!all_bytes_equal(f.m_Job.sent[2].color, 100 * 3, 0xFF)) {
            return fail("page 2 rgb tail not white");
        }
        if (!all_bytes_equal(f.m_Job.sent[2].black, (100 + 7) / 8, 0x00)) {
            return fail("page 2 black tail not zero");
        }
    }

    // 2. Wide K -> narrow RGBW (both UnpackBits modes).
    {
        for (int u = 0; u < 2; u++) {
            HPCupsFilter f;
            f.m_Job.unpack_bits = (u == 0);
            cups_raster_t r;
            r.pages.push_back(make_page(5000, CUPS_CSPACE_K, 0xAA));
            r.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x00));
            if (f.processRasterData(&r) != NO_ERROR) {
                return fail("wide-k -> narrow-rgbw failed");
            }
            if (!all_bytes_equal(f.m_Job.sent[2].color, 100 * 3, 0xFF)) {
                return fail("wide-k -> narrow-rgbw colour tail not white");
            }
        }
    }

    // 3. Narrow RGBW -> wide RGBW (#496 per-page growth must stay).
    {
        HPCupsFilter f;
        cups_raster_t r;
        r.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x44));
        r.pages.push_back(make_page(1200, CUPS_CSPACE_RGBW, 0x55));
        if (f.processRasterData(&r) != NO_ERROR) {
            return fail("narrow-rgbw -> wide-rgbw (#496) failed");
        }
        if (f.m_Job.sent.size() != 4) {
            return fail("narrow-rgbw -> wide-rgbw sent wrong row count");
        }
    }

    // 4. Normal mixed page sizes: wide RGBW -> narrow RGBW (no stale tail).
    {
        HPCupsFilter f;
        cups_raster_t r;
        r.pages.push_back(make_page(800, CUPS_CSPACE_RGBW, 0x10));
        r.pages.push_back(make_page(200, CUPS_CSPACE_RGBW, 0x20));
        if (f.processRasterData(&r) != NO_ERROR) {
            return fail("wide-rgbw -> narrow-rgbw failed");
        }
        if (!all_bytes_equal(f.m_Job.sent[2].color, 200 * 3, 0xFF)) {
            return fail("wide-rgbw -> narrow-rgbw left stale colour tail");
        }
        if (!all_bytes_equal(f.m_Job.sent[2].black, (200 + 7) / 8, 0x00)) {
            return fail("wide-rgbw -> narrow-rgbw left stale black tail");
        }
    }

    // 5. Mixed sizes without RGBW: wide RGB -> narrow RGB, wide K -> narrow RGB,
    //    and wide RGB -> narrow K (m_pPrinterBuffer cleared per page).
    {
        HPCupsFilter f1;
        cups_raster_t r1;
        r1.pages.push_back(make_page(800, CUPS_CSPACE_RGB, 0x12));
        r1.pages.push_back(make_page(200, CUPS_CSPACE_RGB, 0x34));
        if (f1.processRasterData(&r1) != NO_ERROR) {
            return fail("wide-rgb -> narrow-rgb failed");
        }
        if (!all_bytes_equal(f1.m_Job.sent[2].color, 200 * 3, 0xFF)) {
            return fail("wide-rgb -> narrow-rgb exposed stale page 1 pixels");
        }

        HPCupsFilter f2;
        cups_raster_t r2;
        r2.pages.push_back(make_page(800, CUPS_CSPACE_K, 0xAA));
        r2.pages.push_back(make_page(200, CUPS_CSPACE_RGB, 0x34));
        if (f2.processRasterData(&r2) != NO_ERROR) {
            return fail("wide-k -> narrow-rgb failed");
        }
        if (!all_bytes_equal(f2.m_Job.sent[2].color, 200 * 3, 0xFF)) {
            return fail("wide-k -> narrow-rgb exposed uninitialised row bytes");
        }

        HPCupsFilter f3;
        cups_raster_t r3;
        r3.pages.push_back(make_page(800, CUPS_CSPACE_RGB, 0x77));
        r3.pages.push_back(make_page(200, CUPS_CSPACE_K, 0x55));
        if (f3.processRasterData(&r3) != NO_ERROR) {
            return fail("wide-rgb -> narrow-k failed");
        }
        if (!all_bytes_equal(f3.m_Job.sent[2].black, (200 + 7) / 8, 0x00)) {
            return fail("wide-rgb -> narrow-k exposed stale page 1 RGB bytes");
        }
    }

    // 6. Invalid widths are rejected cleanly on page 1 and later pages, in any
    //    colour space, and for invalid printable_width.
    {
        struct BadCase {
            unsigned p1_w, p1_cs, p2_w, p2_cs;
            bool has_p2;
        } cases[] = {
            {0, CUPS_CSPACE_RGB, 0, 0, false},
            {MAX_SANE_RASTER_WIDTH + 1, CUPS_CSPACE_RGB, 0, 0, false},
            {0, CUPS_CSPACE_K, 0, 0, false},
            {MAX_SANE_RASTER_WIDTH + 1, CUPS_CSPACE_K, 0, 0, false},
            {0, CUPS_CSPACE_RGBW, 0, 0, false},
            {MAX_SANE_RASTER_WIDTH + 1, CUPS_CSPACE_RGBW, 0, 0, false},
            {200, CUPS_CSPACE_RGB, 0, CUPS_CSPACE_RGBW, true},
            {200, CUPS_CSPACE_RGB, MAX_SANE_RASTER_WIDTH + 1, CUPS_CSPACE_RGBW, true},
            {200, CUPS_CSPACE_RGB, MAX_SANE_RASTER_WIDTH + 1, CUPS_CSPACE_RGB, true},
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            HPCupsFilter f;
            cups_raster_t r;
            unsigned p1_bpl = (cases[i].p1_w > 0 && cases[i].p1_w <= MAX_SANE_RASTER_WIDTH) ? 0 : 64;
            r.pages.push_back(make_page(cases[i].p1_w, cases[i].p1_cs, 0x11, 600, p1_bpl));
            if (cases[i].has_p2) {
                r.pages.push_back(make_page(cases[i].p2_w, cases[i].p2_cs, 0x22, 600, 64));
            }
            if (f.processRasterData(&r) != JOB_CANCELED) {
                return fail("invalid cupsWidth was not rejected with JOB_CANCELED");
            }
        }

        // Defense-in-depth printable_width check on an RGBW page.
        int bad_pw[] = {-1, 0, static_cast<int>(MAX_SANE_RASTER_WIDTH + 1)};
        for (size_t i = 0; i < sizeof(bad_pw) / sizeof(bad_pw[0]); i++) {
            HPCupsFilter f;
            f.force_bad_printable_width = true;
            f.forced_printable_width = bad_pw[i];
            cups_raster_t r;
            r.pages.push_back(make_page(200, CUPS_CSPACE_RGBW, 0x11));
            if (f.processRasterData(&r) != JOB_CANCELED) {
                return fail("invalid printable_width was not rejected with JOB_CANCELED");
            }
        }
    }

    // 7. isBlankRaster tolerates cupsBytesPerLine == 0 without UB.
    {
        HPCupsFilter f;
        BYTE dummy[4] = {0, 0, 0, 0};
        cups_page_header2_t hdr;
        memset(&hdr, 0, sizeof(hdr));
        hdr.cupsColorSpace = CUPS_CSPACE_K;
        hdr.cupsBytesPerLine = 0;
        if (!f.isBlankRaster(dummy, &hdr)) {
            return fail("isBlankRaster did not treat 0-byte row as blank");
        }
    }

    // 8. HBPL1 rounding allowance and row-width check from #524 still work.
    {
        HPCupsFilter f;
        strcpy(f.m_JA.printer_language, "hbpl1");
        cups_raster_t r;
        FakePage a5 = make_page(3296, CUPS_CSPACE_RGB, 0x11, 600);
        // 396 pt * 600 / 72 = 3300 vs cupsWidth 3296 (within 1-pt rounding = 9).
        a5.header.ImagingBoundingBox[0] = 12;
        a5.header.ImagingBoundingBox[2] = 408;
        r.pages.push_back(a5);
        if (f.processRasterData(&r) != NO_ERROR) {
            return fail("hbpl1 A5 rounding job was rejected");
        }

        HPCupsFilter f_bad;
        strcpy(f_bad.m_JA.printer_language, "hbpl1");
        cups_raster_t r_bad;
        r_bad.pages.push_back(a5);
        r_bad.pages.push_back(make_page(100, CUPS_CSPACE_RGBW, 0x22, 600));
        if (f_bad.processRasterData(&r_bad) != JOB_CANCELED) {
            return fail("hbpl1 narrower later page was not rejected");
        }
    }

    return 0;
}
'''


def build_patched_harness(patches: list[Path]) -> str:
    src = HARNESS_PRE_0005.replace("__TRAIL3__", "   ")
    for patch in patches:
        src = apply_hunks_strict(src, patch, "prnt/hpcups/HPCupsFilter.cpp")
    return src


def compile_and_run(cxx: str, cpp_source: str, mode: str) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory(prefix="hp-colour-buf-") as tmp:
        work = Path(tmp)
        (work / "utils.h").write_text("/* stub */\n")
        src_path = work / "harness.cpp"
        bin_path = work / "harness"
        src_path.write_text(cpp_source)

        compile_cmd = [
            cxx,
            "-std=c++11",
            "-Wall",
            "-Wextra",
            "-Wno-address",
            "-Wno-stringop-truncation",
            "-Wno-unused-parameter",
            "-fsanitize=address,undefined",
            "-fno-omit-frame-pointer",
            "-I",
            str(work),
            "-o",
            str(bin_path),
            str(src_path),
        ]
        comp = subprocess.run(compile_cmd, capture_output=True, text=True)
        if comp.returncode != 0:
            raise AssertionError(
                f"compiling patched hpcups harness failed:\n"
                f"cmd: {' '.join(compile_cmd)}\n"
                f"stdout:\n{comp.stdout}\nstderr:\n{comp.stderr}"
            )

        env = os.environ.copy()
        env["ASAN_OPTIONS"] = "detect_leaks=0:abort_on_error=0"
        return subprocess.run([str(bin_path), mode], env=env, capture_output=True, text=True)


class HpcupsColourBufferTests(unittest.TestCase):
    def test_patch_queue_applies_cleanly_in_order(self):
        unfixed = build_patched_harness([PATCH_0005, PATCH_0006])
        self.assertNotIn("int job_width = m_JA.media_attributes.printable_width;", unfixed)

        patched = build_patched_harness([PATCH_0005, PATCH_0006, PATCH_0007])
        # Verify #496's per-page resize and width check remain intact.
        self.assertIn("ownedRgb == NULL || width > rasterCapacity", patched)
        self.assertIn("cups_header.cupsWidth == 0 || cups_header.cupsWidth > MAX_SANE_RASTER_WIDTH", patched)
        # Verify #521 sizes RGBW buffers to at least printable_width and checks it.
        self.assertIn("int job_width = m_JA.media_attributes.printable_width;", patched)
        self.assertIn("if ((size_t) job_width > width)", patched)
        # Verify #521 validates non-hbpl1 startPage width and clears m_pPrinterBuffer.
        self.assertIn("static_cast<int>(cups_header->cupsWidth)", patched)
        self.assertIn("memset (m_pPrinterBuffer,", patched)

    def test_hplip_bst_documents_drop_conditions(self):
        bst = HPLIP_BST.read_text()
        for patch_num in ("0005", "0006", "0007"):
            self.assertRegex(
                bst,
                rf"(?m)^\s*#.*{patch_num}.*drop",
                f"{HPLIP_BST} must document when local patch {patch_num} can be dropped",
            )
        self.assertRegex(
            bst,
            r"(?m)^\s*# source-tag: .*\n\s*ref: ",
            f"{HPLIP_BST} must keep # source-tag immediately above ref",
        )

    def test_patched_hpcups_under_asan_and_negative_control(self):
        cxx = find_cxx()
        if cxx is None:
            if os.environ.get("CI"):
                self.fail("no C++ compiler found in CI to run ASan hpcups buffer test")
            self.skipTest("no C++ compiler found; set CXX or install g++ for ASan check")

        # Negative control: without patch 0007, wide RGB page 1 + narrow RGBW
        # page 2 must fail with an ASan heap-buffer-overflow read.
        unfixed_src = build_patched_harness([PATCH_0005, PATCH_0006])
        for mode in ("wide-rgb-then-narrow-rgbw", "wide-k-then-narrow-rgbw"):
            with self.subTest(control=mode):
                unfixed = compile_and_run(cxx, unfixed_src, mode)
                self.assertNotEqual(
                    unfixed.returncode,
                    0,
                    f"negative control {mode} unexpectedly passed without patch 0007",
                )
                self.assertIn(
                    "heap-buffer-overflow",
                    unfixed.stderr,
                    f"expected ASan heap-buffer-overflow without patch 0007, got:\n{unfixed.stderr}",
                )

        # With patch 0007 applied, every mixed-format, mixed-size, invalid-width,
        # and HBPL1 scenario must pass with zero ASan/UBSan/LSan errors.
        fixed_src = build_patched_harness([PATCH_0005, PATCH_0006, PATCH_0007])
        fixed = compile_and_run(cxx, fixed_src, "all")
        self.assertEqual(
            fixed.returncode,
            0,
            f"patched hpcups harness failed:\nstdout:\n{fixed.stdout}\nstderr:\n{fixed.stderr}",
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
