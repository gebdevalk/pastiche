#!/bin/sh
# Write an .html beside every .md of the project, all sharing docs/docs.css. Needs pandoc.
cd "$(dirname "$0")/.." || exit 1

# The bar at the top of every page, from the introduction to the internals. $1 leads from
# the page to the project's folder, $2 is the page itself.
nav() {
    printf '<nav class="docs">'
    sep=""
    for entry in README:pastiche docs/tutorial:tutorial docs/reference:reference docs/projects:projects docs/threads:threads \
        docs/words:words editor/vscode-pastiche/README:editor docs/zig-vs-pstc:internals; do
        page=${entry%:*}
        here=""
        [ "$page.md" = "$2" ] && here=' aria-current="page"'
        printf '%s<a href="%s%s.html"%s>%s</a>' "$sep" "$1" "$page" "$here" "${entry#*:}"
        sep=' · '
    done
    printf '</nav>\n'
}

head=$(mktemp) || exit 1
trap 'rm -f "$head"' EXIT

for f in $(git ls-files --cached --others --exclude-standard '*.md'); do
    title=$(sed -n 's/^# //p' "$f" | head -1 | tr -d '`')
    # "docs" gives "../", "editor/vscode-pastiche" gives "../../"
    up=$(dirname "$f" | sed 's|^\.$||; s|[^/]\{1,\}|..|g; s|.$|&/|')
    {
        nav "$up" "$f"
        printf '<p class="stamp">%s &middot; rendered %s</p>\n' \
            "$(printf '%s' "$title" | sed 's/&/\&amp;/g; s/</\&lt;/g')" "$(date '+%Y-%m-%d %H:%M')"
    } >"$head"
    pandoc -f gfm -t html5 -s --metadata pagetitle="$title" --css "${up}docs/docs.css" \
        --include-before-body "$head" --lua-filter=docs/links.lua -o "${f%.md}.html" "$f" || exit 1
    echo "${f%.md}.html"
done
