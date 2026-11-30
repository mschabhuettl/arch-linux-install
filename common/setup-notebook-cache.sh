#!/bin/bash
# Compatibility with the original notebook-only setup command.
exec bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/setup-home-cache.sh" nb "$@"
