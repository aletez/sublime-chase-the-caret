#!/bin/sh
# Buduje helper nakładki. Wymaga Xcode Command Line Tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
mkdir -p bin
swiftc -O -o bin/cursor-overlay-helper main.swift -framework AppKit -framework QuartzCore
echo "Zbudowano: $(pwd)/bin/cursor-overlay-helper"
