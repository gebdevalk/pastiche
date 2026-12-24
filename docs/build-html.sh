#!/bin/sh
# Write an .html beside every .md of the project. Needs pandoc.
cd "$(dirname "$0")/.." || exit 1
for f in $(git ls-files --cached --others --exclude-standard '*.md'); do
    title=$(sed -n 's/^# //p' "$f" | head -1 | tr -d '`')
    case "$f" in
        docs/tutorial.md|docs/reference.md) toc="--toc --toc-depth=2" ;;
        *) toc="" ;;
    esac
    pandoc -f gfm -t html5 -s $toc --metadata pagetitle="$title" \
        -H docs/style.html --lua-filter=docs/links.lua -o "${f%.md}.html" "$f" || exit 1
    echo "${f%.md}.html"
done
