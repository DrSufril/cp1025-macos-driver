#!/bin/bash
# Removes the CP1025 foo2zjs driver, its print queues and the Printer Status app.
#   sudo /Library/Printers/foo2zjs/uninstall.sh
set -u
if [ "$(id -u)" -ne 0 ]; then echo "Please run with sudo: sudo $0"; exit 1; fi

# Remove print queues that use this driver.
while read -r _ _ name _; do
    name="${name%:}"
    if grep -q foo2zjs "/etc/cups/ppd/$name.ppd" 2>/dev/null; then
        lpadmin -x "$name" && echo "Removed printer $name"
    fi
done < <(lpstat -v 2>/dev/null)

pkill -x PrinterStatus 2>/dev/null || true
rm -rf "/Applications/Printer Status.app"
rm -f  /Library/Printers/PPDs/Contents/Resources/HP-LaserJet-CP1025-foo2zjs.ppd
rm -rf /Library/Printers/foo2zjs
pkgutil --forget io.github.cp1025-macos-driver.driver >/dev/null 2>&1 || true
pkgutil --forget io.github.cp1025-macos-driver.app    >/dev/null 2>&1 || true
echo "CP1025 driver and Printer Status removed."
