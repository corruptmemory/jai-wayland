#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Jim Powers
set -euo pipefail
cd "$(dirname "$0")"
# NOTE: `~/jai/jai/bin/jai-linux` is just where I unpacked the Jai compiler
# (beta 0.2.032, built 26 November 2026). Change this path to match the location
# of `jai-linux` on your machine.
~/jai/jai/bin/jai-linux first.jai "$@"
