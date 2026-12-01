#!/usr/bin/env python3
"""Exercise EOF activity cleanup and the process pipe collector."""
import subprocess
subprocess.run(['python3', 'other/tests/plugin-output-smoke.py'], check=True)
subprocess.run(['python3', 'other/tests/buffer-indicator-state-smoke.py'], check=True)
