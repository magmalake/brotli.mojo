#!/usr/bin/env bash
# The decoder against the `brotli` command-line tool (the reference
# implementation, conda-forge's brotli-bin in the pixi environment):
#
#   1. the tool's streams decode to the bytes they were made from, at every
#      quality, and up to 9 at several window sizes;
#   2. a stream with all 121 transforms of the static dictionary decodes as
#      with the tool;
#   3. truncated streams raise, and damaged ones never write outside the
#      output.
set -euo pipefail
cd "$(dirname "$0")/.."

w=build/cli-test
rm -rf "$w"
mkdir -p "$w/raw" "$w/br"
# shellcheck disable=SC2086
mojo build ${CLI_CHECK_FLAGS:-} test/cli_check.mojo -I src -o build/cli-check

./build/cli-check gen "$w/raw"
# Prose and code, for the static dictionary and the context models.
cp README.md "$w/raw/prose.raw"
cat src/brotli/*.mojo test/*.mojo > "$w/raw/code.raw"
head -c 700000 build/cli-check > "$w/raw/binary.raw"

list="$w/list.txt"
: > "$list"
for raw in "$w"/raw/*.raw; do
    name=$(basename "$raw" .raw)
    for q in 0 1 2 3 4 5 6 7 8 9 10 11; do
        for lgwin in 10 18 24; do
            # The tool takes most of this test's time at 10 and 11.
            if [ "$q" -gt 9 ] && { [ "$lgwin" != 18 ] || [ "$name" = zeros ]; }; then
                continue
            fi
            out="$w/br/$name.$q.$lgwin.br"
            brotli -q "$q" -w "$lgwin" -c "$raw" > "$out"
            echo "$out $raw" >> "$list"
        done
    done
done

python3 test/dictionary_stream.py src/brotli/_tables.mojo "$w/br/dictionary.br"
brotli -d -c "$w/br/dictionary.br" > "$w/dictionary.raw"
echo "$w/br/dictionary.br $w/dictionary.raw" >> "$list"
./build/cli-check check "$list"

head -c 6000 README.md > "$w/raw/short.raw"
for q in 1 5 11; do
    brotli -q "$q" -c "$w/raw/short.raw" > "$w/br/short.$q.br"
done
./build/cli-check corrupt "$w"/br/short.*.br "$w/br/dictionary.br"
