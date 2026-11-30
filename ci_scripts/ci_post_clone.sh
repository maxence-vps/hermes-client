#!/bin/sh

# Xcode Cloud runs this script right after cloning the repository. The Xcode
# project is not committed: install Tuist (version pinned in mise.toml) and
# generate it before Xcode Cloud resolves dependencies and builds.

set -eu

cd "${CI_PRIMARY_REPOSITORY_PATH:-$(dirname "$0")/..}"

# Version of mise to install, read by its install script.
export MISE_VERSION="v2026.11.8"
export MISE_INSTALL_PATH="$HOME/.local/bin/mise"

# Download first rather than piping into sh, so that a failed download fails the build.
installer="$(mktemp)"
curl --fail --silent --show-error --location --retry 3 https://mise.run --output "$installer"
sh "$installer"
rm -f "$installer"

mise="$MISE_INSTALL_PATH"
"$mise" trust --yes mise.toml
"$mise" install
"$mise" run generate
