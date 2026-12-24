#!/bin/sh
# Write an .html beside every .md of the project. Needs pandoc.
cd "$(dirname "$0")/.." || exit 1
# The bar at the top of every page, from the introduction to the internals. $1 leads from
# the page to the project's folder, $2 is the page itself.
nav() {
    printf '<nav class="pages">'
    for entry in README:Intro docs/tutorial:Tutorial docs/reference:Reference \
        docs/words:Words editor/vscode-pastiche/README:Editor docs/zig-vs-pstc:Internals; do
        page=${entry%:*}
        here=""
        [ "$page.md" = "$2" ] && here=' aria-current="page"'
        printf '<a href="%s%s.html"%s>%s</a>' "$1" "$page" "$here" "${entry#*:}"
    done
    printf '</nav>\n'
}

bar=$(mktemp) || exit 1
trap 'rm -f "$bar"' EXIT

for f in $(git ls-files --cached --others --exclude-standard '*.md'); do
    title=$(sed -n 's/^# //p' "$f" | head -1 | tr -d '`')
    case "$f" in
        docs/tutorial.md|docs/reference.md) toc="--toc --toc-depth=2" ;;
        *) toc="" ;;
    esac
    nav "$(dirname "$f" | sed 's|^\.$||; s|[^/]\{1,\}|..|g; s|.$|&/|')" "$f" >"$bar"
    pandoc -f gfm -t html5 -s $toc --metadata pagetitle="$title" \
        -H docs/style.html -B "$bar" --lua-filter=docs/links.lua -o "${f%.md}.html" "$f" || exit 1
    echo "${f%.md}.html"
done
