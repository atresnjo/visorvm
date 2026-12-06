#!/bin/bash
# Build a Windows 11 Arm64 ISO from Windows Update. Same as `visorvm windows-iso`.
exec /bin/bash "$(dirname "$0")/../Sources/VisorVMKit/Resources/windows-iso.sh" "$@"
