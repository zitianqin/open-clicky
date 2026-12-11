#!/bin/bash
# Copies the browser extension into the app's Resources/BrowserExtension, for Settings ›
# Browser to copy out for Load unpacked. Run by the app target's "Copy browser extension"
# build phase, which is why that target sets ENABLE_USER_SCRIPT_SANDBOXING = NO: a
# sandboxed script may read only the files it lists, not a folder's contents (measured:
# every cp was refused). Only the files the browser loads go in: not tests/,
# package.json or README.md. The extension is one flat folder (BrowserExtensionCopy copies
# its top-level files), so any other folder stops the build rather than being left out.
set -euo pipefail

source_folder="${SRCROOT}/BrowserExtension"
destination_folder="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/BrowserExtension"

unexpected_folders=$(find "${source_folder}" -mindepth 1 -maxdepth 1 -type d ! -name tests ! -name node_modules)
if [[ -n "${unexpected_folders}" ]]; then
    echo "error: BrowserExtension has folders the app copy can't hold: ${unexpected_folders}" >&2
    exit 1
fi

rm -rf "${destination_folder}"
mkdir -p "${destination_folder}"
for source_file in "${source_folder}"/*; do
    file_name=$(basename "${source_file}")
    if [[ ! -f "${source_file}" || "${file_name}" == "package.json" || "${file_name}" == "README.md" ]]; then
        continue
    fi
    cp -p "${source_file}" "${destination_folder}/${file_name}"
done

if [[ ! -f "${destination_folder}/manifest.json" ]]; then
    echo "error: the copied browser extension has no manifest.json" >&2
    exit 1
fi
