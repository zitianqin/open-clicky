#!/bin/bash
# Copies the browser extension into the app's Resources/BrowserExtension, for Settings ›
# Browser to copy out for Load unpacked. Run by the app target's "Copy browser extension"
# build phase. Only the files listed in copy-browser-extension.xcfilelist go in (an allow
# list: the extension's tests, package.json and README.md aren't in it); Xcode hands the
# phase that list as its input file list, which is also what lets the sandboxed script read
# them. A listed file that is missing, a link or not a regular file stops the build.
# `BrowserExtensionFileListTests` holds the list to the folder.
set -euo pipefail

destination_folder="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/BrowserExtension"

if [[ "${SCRIPT_INPUT_FILE_LIST_COUNT:-0}" != "1" ]]; then
    echo "error: the Copy browser extension phase needs exactly one input file list" >&2
    exit 1
fi

rm -rf "${destination_folder}"
mkdir -p "${destination_folder}"
while IFS= read -r source_file || [[ -n "${source_file}" ]]; do
    [[ -z "${source_file}" ]] && continue
    if [[ -L "${source_file}" || ! -f "${source_file}" ]]; then
        echo "error: ${source_file} isn't a regular file" >&2
        exit 1
    fi
    cp "${source_file}" "${destination_folder}/$(basename "${source_file}")"
done < "${SCRIPT_INPUT_FILE_LIST_0}"

if [[ ! -f "${destination_folder}/manifest.json" ]]; then
    echo "error: the copied browser extension has no manifest.json" >&2
    exit 1
fi
