#!/bin/sh
# Builds the overlay helper. Requires the Xcode Command Line Tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
mkdir -p bin
swiftc -O -o bin/chase-the-caret-helper main.swift -framework AppKit -framework QuartzCore
echo "Built: $(pwd)/bin/chase-the-caret-helper"
