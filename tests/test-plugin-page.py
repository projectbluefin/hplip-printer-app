#!/usr/bin/env python3
"""Check the production plugin page without PAPPL or a printer."""
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PluginPage(unittest.TestCase):
    def test_install_controls(self):
        source = (ROOT / "hplip-printer-app.c").read_text()
        policy = re.search(r"^#define HPLIP_CAN_INSTALL_PLUGIN .*", source,
                           re.MULTILINE).group()
        # Compile the actual status panel with output-only PAPPL substitutes.
        panel = source.split("// Show plugin status and buttons", 1)[1]
        panel = panel[panel.index("papplClientHTMLPuts"):]
        panel = panel.split("if (plugin_status != HPLIP_PLUGIN_NOT_INSTALLED && licensetext)", 1)[0]
        harness = r'''
#include <stdio.h>
#include <stdlib.h>
static unsigned int test_uid;
#define getuid() test_uid
#define HPLIP_PLUGIN_NOT_INSTALLED 0
#define HPLIP_PLUGIN_INSTALLED 1
#define HPLIP_PLUGIN_OUTDATED 2
#define papplClientHTMLPuts(client, text) fputs(text, stdout)
#define papplClientHTMLPrintf(client, ...) printf(__VA_ARGS__)
#define papplClientGetURI(client) "/plugin"
#define papplClientHTMLStartForm(client, uri, secure) puts("<form>")
'''
        harness += policy + r'''
int main(int argc, char **argv) {
  (void)argc;
  test_uid = (unsigned int)atoi(argv[1]);
  int plugin_status = atoi(argv[2]);
  const char *uri;
'''
        harness += panel + '\n(void)uri;\nreturn 0;\n}\n'
        with tempfile.TemporaryDirectory(prefix="hp-plugin-page-") as temp:
            path = Path(temp)
            (path / "page.c").write_text(harness)
            for oci in (0, 1):
                subprocess.run(shlex.split(os.environ.get("CC", "cc")) + [
                    "-std=c99", "-Wall", "-Wextra", "-Werror",
                    f"-DHPLIP_OCI={oci}", str(path / "page.c"),
                    "-o", str(path / "page"),
                ], check=True)
                for uid in (0, 65532):
                    for status, label in enumerate(("Install Plugin",
                                                    "Re-install Plugin",
                                                    "Update Plugin",
                                                    "Install/Update Plugin")):
                        with self.subTest(oci=oci, uid=uid, status=status):
                            html = subprocess.check_output([
                                str(path / "page"), str(uid), str(status),
                            ], text=True)
                            allowed = bool(oci or uid == 0)
                            self.assertEqual('value="install-plugin"' in html, allowed)
                            self.assertEqual("which can be installed here." in html, allowed)
                            self.assertEqual("hp-plugin</font>" in html,
                                             not allowed and status != 1)
                            if allowed:
                                self.assertIn(f">{label}</button>", html)
                                self.assertEqual('value="remove-plugin"' in html,
                                                 bool(oci and status != 0))

    def test_failed_download_keeps_its_reason(self):
        source = (ROOT / "hplip-printer-app.c").read_text()
        # Compile the actual install action with substitutes for the download
        # and the installation.
        action = source.split('!strcmp(action, "license-accepted"))\n    {\n', 1)[1]
        action = action.split('#if defined(SNAP) || HPLIP_OCI\n    else if (!strcmp(action, "remove-plugin"))', 1)[0]
        action = action.rstrip()
        self.assertTrue(action.endswith("}"))
        action = action[:-1]
        harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define HPLIP_PLUGIN_NOT_INSTALLED 0
#define HPLIP_PLUGIN_INSTALLED 1
#define HPLIP_PLUGIN_OUTDATED 2
#define HPLIP_CAN_INSTALL_PLUGIN 1
#define papplLog(...) ((void)0)
#define pthread_mutex_trylock(mutex) 0
static int download_ok, installs;
static char dir[] = "/plugin-dir";
static char *hplip_download_plugin(void *system, char *error, size_t size) {
  (void)system;
  snprintf(error, size, "%s", download_ok ? "" : "no connection");
  return download_ok ? dir : NULL;
}
static char *hplip_get_uncompress_dir(void *system, int create) {
  (void)system; (void)create;
  return dir;
}
static int hplip_install_plugin(void *system, const char *plugin_dir) {
  (void)system; (void)plugin_dir;
  installs ++;
  return download_ok;
}
int main(int argc, char **argv) {
  (void)argc;
  const char *action = argv[1], *status = NULL;
  int plugin_status = atoi(argv[2]), plugin_locked = 0;
  char *plugin_dir = NULL, errmsg[512] = "", download_status[1024] = "";
  void *system = NULL;
  download_ok = atoi(argv[3]);
'''
        harness += action + r'''
  (void)system;
  printf("%d %s", installs, status);
  return 0;
}
'''
        failed = "0 Plugin download failed: no connection."
        cases = (
            # action, plugin status, download works, installs and status line
            ("install-plugin", 0, 0, failed),
            ("install-plugin", 2, 0, failed),
            ("install-plugin-yes", 1, 0, failed),
            ("install-plugin", 0, 1, "0 Plugin downloaded."),
            ("install-plugin", 1, 1, "0 Installing plugin"),
            ("install-plugin", 2, 1, "1 Plugin installed."),
            ("install-plugin-yes", 1, 1, "1 Plugin installed."),
            ("license-accepted", 0, 1, "1 Plugin installed."),
        )
        with tempfile.TemporaryDirectory(prefix="hp-plugin-install-") as temp:
            path = Path(temp)
            (path / "install.c").write_text(harness)
            subprocess.run(shlex.split(os.environ.get("CC", "cc")) + [
                "-std=c99", "-Wall", "-Wextra", "-Werror",
                str(path / "install.c"), "-o", str(path / "install"),
            ], check=True)
            for action, status, download, expected in cases:
                with self.subTest(action=action, status=status, download=download):
                    self.assertEqual(subprocess.check_output([
                        str(path / "install"), action, str(status), str(download),
                    ], text=True), expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
