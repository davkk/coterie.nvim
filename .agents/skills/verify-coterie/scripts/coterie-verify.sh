#!/bin/sh
exec nvim --clean -l "$(dirname "$0")/verify.lua" "$@"
