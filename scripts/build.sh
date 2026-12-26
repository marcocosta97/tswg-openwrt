#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
exec python3 -B "$(dirname "$0")/release.py" "$@"
